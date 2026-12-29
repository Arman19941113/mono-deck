import Foundation

extension WorkspaceService {
  public func updateBranches(
    at root: URL, command: BranchUpdateCommand, scope: BranchUpdateScope,
    expectedBranch: String? = nil, expectedSource: String? = nil,
    expectedRecord: WorkspaceRecord? = nil, expectedIdentity: ResourceDetailCacheIdentity? = nil,
    progress: ProgressHandler = { _ in }
  ) async -> OperationResult {
    var result = OperationResult(command: command.rawValue, workspace: root.path)
    do {
      // Group membership must stay fixed for the entire batch. Main checkouts instead
      // revalidate their registration and directory identity before writing.
      let lease: WorkspaceLock?
      switch scope {
      case .repositories, .single(.repository): lease = nil
      case .worktrees, .group, .single: lease = try await store.lock(root)
      }
      defer { lease?.unlock() }
      let record = try store.load(root)
      let targets = scope.targets(in: record)
      switch scope {
      case .group where targets.isEmpty:
        throw MonoDeckError("target-not-configured", .groupIsNotConfigured)
      case .single where targets.isEmpty:
        throw MonoDeckError("target-not-configured", .resourceIsNotConfigured)
      default: break
      }
      if let expectedRecord, expectedRecord != record {
        guard Set(scope.targets(in: expectedRecord)) == Set(targets),
          targets.allSatisfy({ expectedRecord.matchesRegistration(of: $0, in: record) })
        else { throw MonoDeckError("worktree-changed", .worktreeChangedDuringUpdate) }
      }
      result.items = await updateWorktrees(
        targets, in: record, command: command,
        expected: .init(identity: expectedIdentity, branch: expectedBranch, source: expectedSource),
        progress: progress)
      result.summarize(
        cancelled: Task.isCancelled || result.items.contains { $0.status == .cancelled })
    } catch {
      let failure = MonoDeckError.wrap(error)
      result = .init(
        command: result.command, workspace: root.path, status: .failed, error: failure)
      if case .single(let resource) = scope {
        result.items = [.init(resource, status: result.status, error: failure)]
      }
    }
    return result
  }

  private func updateWorktrees(
    _ targets: [Resource], in record: WorkspaceRecord, command: BranchUpdateCommand,
    expected: WorktreeUpdateExpectation, progress: ProgressHandler
  ) async -> [ItemResult] {
    var items: [ItemResult] = targets.map { ItemResult.notProcessed($0) }
    // Worktrees of one repository share refs and one fetch snapshot per operation.
    var queues = Dictionary(grouping: targets.indices, by: { targets[$0].repositoryID ?? "" })
      .values.sorted { $0[0] < $1[0] }.map { $0[...] }
    await withTaskGroup(of: (Int, Int, ItemResult, WorktreeFetchCache).self) { group in
      var active = Set<Resource>()
      func enqueue(_ queue: Int, cache: WorktreeFetchCache = [:]) {
        guard let index = queues[queue].popFirst() else { return }
        let started = group.addTaskUnlessCancelled {
          var nextCache = cache
          let item = await updateWorktree(
            targets[index], in: record, command: command, expected: expected, cache: &nextCache)
          return (queue, index, item, nextCache)
        }
        if started { active.insert(targets[index]) }
      }
      let initial = min(6, queues.count)
      for queue in 0..<initial { enqueue(queue) }
      progress(.init("", command.phase, total: targets.count, activeResources: active))
      var next = initial
      var completed = 0
      while let (queue, index, item, cache) = await group.next() {
        items[index] = item
        completed += 1
        active.remove(targets[index])
        if !Task.isCancelled {
          if !queues[queue].isEmpty {
            enqueue(queue, cache: cache)
          } else if next < queues.count {
            enqueue(next)
            next += 1
          }
        }
        progress(
          .init(
            targets[index].path, command.phase, completed: completed, total: targets.count,
            activeResources: active))
      }
    }
    return items
  }

  private func updateWorktree(
    _ resource: Resource, in record: WorkspaceRecord, command: BranchUpdateCommand,
    expected: WorktreeUpdateExpectation, cache: inout WorktreeFetchCache
  ) async -> ItemResult {
    var item = ItemResult(resource)
    item.data = [:]
    do {
      try checkCancellation()
      let repository = try await checkedRepository(for: resource, in: record, forBranchUpdate: true)
      let context = try await prepareResourceRead(
        resource, in: record, repository: repository.forLinkedWorktreeUpdate)
      if let identity = expected.identity,
        try ResourceDetailCacheIdentity(context: context) != identity
      {
        throw WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
      }
      let state = try await worktreeUpdateState(context)
      item.data?["branch"] = state.branch
      if let expectedBranch = expected.branch, state.branch != expectedBranch {
        throw WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
      }
      let (branch, head) = try state.checkedCheckout()
      let main = repository.mainWorktreeURL
      let origin = try await worktreeOrigin(in: repository)
      let base = try await worktreeUpdateBase(
        for: branch, command: command, expectedSource: expected.source, at: main, origin: origin,
        context: context, cache: &cache, item: &item)
      if try await isUpdateAncestor(base.oid, of: head, at: context.path) {
        guard context.isValid(in: record), try await worktreeUpdateState(context) == state else {
          throw WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
        }
        item.data?["disposition"] = "up-to-date"
        return item
      }
      if let group = resource.groupName, resource.kind == .group {
        try await git.checkRootCommit(
          base.oid, repositoryIDs: record.groups[group]?.repositoryIDs ?? [],
          at: repository.mainWorktreeURL)
      }
      let fastForward = try await isUpdateAncestor(head, of: base.oid, at: context.path)
      var pushCheck: WorktreePushCheck?
      if !fastForward {
        pushCheck = try await checkWorktreeRebase(
          from: head, branch: branch, to: base, command: command, at: main, origin: origin,
          context: context, cache: &cache, item: &item)
      }
      try await validateWorktreeUpdate(
        state, command: command, origin: origin, base: base, pushCheck: pushCheck,
        repository: repository, context: context, item: &item)
      try await applyWorktreeUpdate(
        to: base, branch: branch, fastForward: fastForward, context: context, item: &item)
    } catch let skip as WorktreeUpdateSkip {
      fail(&item, skip.error)
      item.status = .skipped
    } catch {
      fail(&item, error)
      if item.reasonCode == "remote-unavailable" || item.reasonCode == "resource-missing" {
        item.status = .skipped
      }
    }
    if resource.kind == .repository, item.status != .success,
      item.status == .cancelled || !item.effects.isEmpty, item.data?["working-tree"] == nil,
      let path = try? PathSafety.child(resource.path, of: record.rootURL, allowMissing: false),
      (try? PathSafety.directory(path.appending(path: ".git"))) != nil
    {
      await recordCheckoutState(at: path, item: &item)
    }
    return item
  }

  private func worktreeOrigin(in repository: RepositoryInspection) async throws -> String {
    let main = repository.mainWorktreeURL
    let missing = WorktreeUpdateSkip("remote-unavailable", .worktreeRemoteUnavailable("origin"))
    guard let origin = try await resolvedOriginURL(at: main) else { throw missing }
    if let registered = repository.origin {
      try await git.checkFetchOrigin(registered, at: main)
    } else if try await git.configuredFetchOriginURL(at: main) == nil {
      // Git accepts the remote name as an implicit transport URL when no URL was configured.
      throw missing
    }
    return origin
  }

  private func worktreeUpdateBase(
    for branch: String, command: BranchUpdateCommand, expectedSource: String?,
    at main: URL, origin: String, context: ResourceReadContext,
    cache: inout WorktreeFetchCache, item: inout ItemResult
  ) async throws -> FetchedBranch {
    func recordSource(_ source: OriginBranch) throws {
      let name = source.trackingName
      item.data?["base"] = name
      if let expectedSource, name != expectedSource {
        throw WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
      }
    }

    let target = OriginBranch(name: branch)
    let source: WorktreeFetchSource
    if command == .fromMatchingRemoteBranch {
      try recordSource(target)
      source = .named(target, origin: origin)
    } else {
      source = .remoteDefault(origin)
    }
    guard
      let base = try await worktreeFetch(
        source, at: main, context: context, cache: &cache, item: &item)
    else {
      throw WorktreeUpdateSkip("remote-branch-missing", .remoteBranchMissing(target.trackingName))
    }
    if command == .fromDefaultBranch { try recordSource(base.branch) }
    return base
  }

  private func worktreeFetch(
    _ source: WorktreeFetchSource, at path: URL, context: ResourceReadContext,
    cache: inout WorktreeFetchCache, item: inout ItemResult
  ) async throws -> FetchedBranch? {
    guard context.isValid(in: context.workspace) else {
      throw WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
    }
    if let cached = cache[source] { return try cached.get() }
    do {
      let snapshot: FetchedBranch?
      switch source {
      case .remoteDefault(let origin):
        let fetched = try await fetchDefaultBranch(at: path, origin: origin)
        cache[.named(fetched.branch, origin: origin)] = .success(fetched)
        snapshot = fetched
      case .named(let branch, let origin):
        snapshot = try await fetchOriginBranch(
          branch, at: path, origin: origin, effects: &item.effects)
      }
      snapshot?.recordEffects(in: &item, at: path)
      cache[source] = .success(snapshot)
      return snapshot
    } catch {
      let failure: MonoDeckError
      if let partial = error as? RemoteFetchFailure {
        item.effects += partial.effects
        failure = partial.error
      } else {
        failure = .wrap(error)
      }
      cache[source] = .failure(failure)
      throw failure
    }
  }

  private func checkWorktreeRebase(
    from head: String, branch: String, to base: FetchedBranch, command: BranchUpdateCommand,
    at main: URL, origin: String, context: ResourceReadContext,
    cache: inout WorktreeFetchCache,
    item: inout ItemResult
  ) async throws -> WorktreePushCheck? {
    let path = context.path
    let common = try await git.run(["merge-base", head, base.oid], at: path, allowFailure: true)
    if common.status == 1 {
      throw WorktreeUpdateSkip("unrelated-histories", .worktreeRebaseUnrelated)
    }
    guard common.status == 0 else { throw Git.failure("merge-base", common) }
    var pushCheck: WorktreePushCheck?
    if command == .fromDefaultBranch {
      pushCheck = try await checkWorktreePushTarget(
        for: branch, base: base, at: main, origin: origin, context: context, cache: &cache,
        item: &item)
    }
    let range = "\(base.oid)..\(head)"
    let merges = try await git.run(["rev-list", "--merges", "--max-count=1", range], at: path)
    guard merges.text.isEmpty else {
      throw WorktreeUpdateSkip("rebase-merges", .worktreeRebaseContainsMerges)
    }
    try await checkRebasePaths(range: range, head: head, base: base.oid, context: context)
    return pushCheck
  }

  private func checkWorktreePushTarget(
    for branch: String, base: FetchedBranch, at path: URL, origin: String,
    context: ResourceReadContext, cache: inout WorktreeFetchCache, item: inout ItemResult
  ) async throws -> WorktreePushCheck {
    let target = OriginBranch(name: branch)
    let published: FetchedBranch?
    do {
      published = try await worktreeFetch(
        .named(target, origin: origin), at: path, context: context, cache: &cache,
        item: &item)
    } catch let error as MonoDeckError where error.code != "cancelled" {
      throw WorktreeUpdateSkip(error.code, error.userMessage)
    }
    if let published {
      guard try await isUpdateAncestor(published.oid, of: base.oid, at: path) else {
        throw WorktreeUpdateSkip(
          "require-force-push", .worktreeRebaseNeedsForcePush(target.trackingName))
      }
      return .init(ref: target.trackingRef, observedOID: published.oid)
    }
    // A deleted remote branch can still have a stale local tracking ref.
    let local = try await git.oid(target.trackingRef, at: path)
    return .init(ref: target.trackingRef, observedOID: local)
  }

  private func checkRebasePaths(
    range: String, head: String, base: String, context: ResourceReadContext
  ) async throws {
    let path = context.path
    // Git's initial rebase checkout and intermediate replay steps can both replace ignored files.
    let ignored = try await git.run(
      ["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], at: path)
    guard !ignored.stdout.isEmpty || context.resource.kind == .group else { return }
    let replay = try await git.run(
      ["log", "--format=", "--no-renames", "--name-only", "-z", range], at: path)
    let caseSensitive =
      try path.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
      .volumeSupportsCaseSensitiveNames ?? true
    func names(_ data: Data) -> Set<String> {
      Set(
        data.split(separator: 0).map {
          let name = String(decoding: $0, as: UTF8.self)
          return caseSensitive ? name : name.lowercased()
        })
    }
    let replayed = names(replay.stdout)
    if case .group(let group) = context.resource {
      let members = context.workspace.groups[group]?.repositoryIDs ?? []
      let reserved = Set(
        ([".gitignore", "worktrees", "repositories"] + members).map {
          caseSensitive ? $0 : $0.lowercased()
        })
      guard !replayed.contains(where: { reserved.contains(String($0.prefix { $0 != "/" })) }) else {
        throw WorktreeUpdateSkip("path-conflict", .worktreeRebaseProtectedPaths)
      }
    }
    guard !ignored.stdout.isEmpty else { return }
    let checkout = try await git.run(
      ["diff", "--no-renames", "--name-only", "-z", head, base, "--"], at: path)
    let writes = replayed.union(names(checkout.stdout))
    for ignoredName in names(ignored.stdout) {
      let file = ignoredName.hasSuffix("/") ? String(ignoredName.dropLast()) : ignoredName
      if writes.contains(where: {
        $0 == file || $0.hasPrefix(file + "/") || file.hasPrefix($0 + "/")
      }) {
        throw WorktreeUpdateSkip("ignored-files-at-risk", .worktreeRebaseWouldOverwriteIgnored)
      }
    }
  }

  private func validateWorktreeUpdate(
    _ state: WorktreeUpdateState, command: BranchUpdateCommand, origin: String, base: FetchedBranch,
    pushCheck: WorktreePushCheck?, repository: RepositoryInspection, context: ResourceReadContext,
    item: inout ItemResult
  ) async throws {
    let path = context.path
    let record =
      context.resource.kind == .repository
      ? try store.load(context.workspace.rootURL) : context.workspace
    let changed = WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
    guard context.isValid(in: record) else { throw changed }
    let current = try await checkedRepository(
      for: context.resource, in: record, forBranchUpdate: true)
    guard current.commonDirectory == repository.commonDirectory else { throw changed }
    try await checkWorktree(
      context.resource, at: path, repository: current.forLinkedWorktreeUpdate, validateHEAD: false)
    let (branch, _) = try state.checkedCheckout()
    if let owner = try await git.branchOccupant(
      branch, at: current.mainWorktreeURL, excluding: path, registrations: current.registrations)
    {
      item.data?["worktree-path"] = owner
      throw WorktreeUpdateSkip("branch-in-use", .branchInUseAt(branch, owner))
    }
    guard try await worktreeOrigin(in: current) == origin else { throw changed }
    if command == .fromDefaultBranch {
      let ref = try await git.run(
        ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: current.mainWorktreeURL,
        allowFailure: true)
      guard ref.status == 0 && ref.text == base.branch.trackingRef else { throw changed }
    }
    let latest = try await worktreeUpdateState(context)
    guard latest == state,
      try await git.oid(base.branch.trackingRef, at: current.mainWorktreeURL) == base.oid,
      context.isValid(in: record)
    else { throw changed }
    if let pushCheck,
      try await git.oid(pushCheck.ref, at: current.mainWorktreeURL) != pushCheck.observedOID
    {
      throw changed
    }
    try checkCancellation()
  }

  private func applyWorktreeUpdate(
    to base: FetchedBranch, branch: String, fastForward: Bool, context: ResourceReadContext,
    item: inout ItemResult
  ) async throws {
    let path = context.path
    let action = fastForward ? "fast-forward" : "rebase"
    let arguments =
      fastForward
      ? base.fastForwardArguments
      : [
        "-c", "submodule.recurse=false", "rebase", "--merge", "--no-autostash", "--no-update-refs",
        "--no-rebase-merges", "--no-fork-point", "--no-rerere-autoupdate", base.oid,
      ]
    let effect = item.effects.count
    item.effects.append(.init(action, path.path, state: "unknown"))
    do {
      let output = try await git.run(arguments, at: path, allowFailure: true, cancellable: false)
      guard context.isValid(in: context.workspace) else {
        throw MonoDeckError("worktree-changed", .worktreeChangedDuringUpdate)
      }
      if output.status != 0 {
        if !fastForward && rebaseInProgress(context.gitDirectory) {
          let unmerged = try await git.run(
            ["ls-files", "--unmerged", "-z"], at: path, cancellable: false)
          if !unmerged.stdout.isEmpty {
            item.effects[effect].state = "paused"
            throw MonoDeckError("rebase-conflict", .worktreeRebaseConflict)
          }
        }
        throw Git.failure(action, output)
      }
      guard let after = try await git.oid("HEAD", at: path, cancellable: false),
        try await git.checkedOutLocalBranchRef(at: path, cancellable: false)
          == "refs/heads/\(branch)",
        fastForward
          ? after == base.oid
          : try await isUpdateAncestor(base.oid, of: after, at: path, cancellable: false)
      else { throw MonoDeckError("worktree-changed", .worktreeChangedDuringUpdate) }
      item.effects[effect].state = "applied"
      item.data?["disposition"] = fastForward ? "updated" : "rebased"
    } catch {
      if context.isValid(in: context.workspace) {
        await recordCheckoutState(at: path, item: &item)
      }
      throw error
    }
  }

  private func recordCheckoutState(at path: URL, item: inout ItemResult) async {
    item.data?["actual-head"] = try? await git.oid("HEAD", at: path, cancellable: false)
    let status = try? await inspectionService().git.run(
      ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"],
      at: path, cancellable: false)
    if let status { item.data?["working-tree"] = status.stdout.isEmpty ? "clean" : "dirty" }
  }

  private func worktreeUpdateState(_ context: ResourceReadContext) async throws
    -> WorktreeUpdateState
  {
    let state = try await inspectionService().git.workingStateForUpdate(at: context.path)
    let ref = try await git.run(
      ["symbolic-ref", "--quiet", "HEAD"], at: context.path, allowFailure: true)
    guard ref.status == 0 || ref.status == 1 else {
      throw Git.failure("symbolic-ref", ref)
    }
    let prefix = "refs/heads/"
    let branch =
      ref.status == 0 && ref.text.hasPrefix(prefix) ? String(ref.text.dropFirst(prefix.count)) : nil
    let operationInProgress = updateOperationInProgress(in: context.gitDirectory)
    return .init(
      branch: branch, head: state.headOID, dirty: !state.changes.isEmpty,
      operationInProgress: operationInProgress)
  }
}

extension RepositoryInspection {
  fileprivate var forLinkedWorktreeUpdate: RepositoryInspection {
    // Fetch uses the registered main worktree's origin, independently of linked-worktree remotes.
    var linked = self
    linked.origin = nil
    return linked
  }
}

private struct WorktreeUpdateExpectation: Sendable {
  let identity: ResourceDetailCacheIdentity?
  let branch: String?
  let source: String?
}

private enum WorktreeFetchSource: Hashable {
  case remoteDefault(String)
  case named(OriginBranch, origin: String)
}

private typealias WorktreeFetchCache = [WorktreeFetchSource: Result<FetchedBranch?, MonoDeckError>]

private struct WorktreePushCheck {
  let ref: String
  let observedOID: String?
}

private struct WorktreeUpdateState: Equatable {
  let branch: String?
  let head: String?
  let dirty: Bool
  let operationInProgress: Bool

  func checkedCheckout() throws -> (String, String) {
    if operationInProgress {
      throw WorktreeUpdateSkip("git-operation-in-progress", .worktreeUpdateOperationInProgress)
    }
    if dirty { throw WorktreeUpdateSkip("working-tree-dirty", .workingTreeHasChanges) }
    guard let branch else { throw WorktreeUpdateSkip("detached-head", .detachedHEAD) }
    guard let head else { throw MonoDeckError("resource-unavailable", .headIsUnavailable) }
    return (branch, head)
  }
}

private struct WorktreeUpdateSkip: Error {
  let error: MonoDeckError

  init(_ code: String, _ message: UserMessage) { error = .init(code, message) }
}
