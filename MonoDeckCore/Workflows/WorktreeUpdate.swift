import Foundation

extension WorkspaceService {
  public func updateWorktrees(at root: URL, progress: ProgressHandler = { _ in }) async
    -> OperationResult
  {
    await updateWorktrees(at: root, mode: .followDefault, progress: progress)
  }

  public func pullWorktrees(at root: URL, progress: ProgressHandler = { _ in }) async
    -> OperationResult
  {
    await updateWorktrees(at: root, mode: .followRemote, progress: progress)
  }

  private func updateWorktrees(at root: URL, mode: WorktreeUpdateMode, progress: ProgressHandler)
    async -> OperationResult
  {
    var result = OperationResult(command: mode.command, workspace: root.path)
    do {
      let lease = try await store.lock(root)
      defer { lease.unlock() }
      let record = try store.load(root)
      let targets = resources(record).filter { $0.kind == .group || $0.kind == .member }
      result.items = await updateWorktrees(targets, in: record, mode: mode, progress: progress)
      result.summarize(
        cancelled: Task.isCancelled || result.items.contains { $0.status == .cancelled })
    } catch {
      result = .init(
        command: mode.command, workspace: root.path, status: .failed, error: .wrap(error))
    }
    return result
  }

  private func updateWorktrees(
    _ targets: [Resource], in record: WorkspaceRecord, mode: WorktreeUpdateMode,
    progress: ProgressHandler
  ) async -> [ItemResult] {
    var items: [ItemResult?] = targets.map { ItemResult.notProcessed($0) }
    // Worktrees of one repository share refs and one fetch snapshot per operation.
    var queues = Dictionary(grouping: targets.indices, by: { targets[$0].repositoryID ?? "" })
      .values.sorted { $0[0] < $1[0] }.map { $0[...] }
    progress(.init("", mode.phase, total: targets.count))
    await withTaskGroup(of: (Int, Int, ItemResult?, WorktreeFetchCache).self) { group in
      func enqueue(_ queue: Int, cache: WorktreeFetchCache = [:]) {
        guard let index = queues[queue].popFirst() else { return }
        _ = group.addTaskUnlessCancelled {
          var nextCache = cache
          let item = await updateWorktree(targets[index], in: record, mode: mode, cache: &nextCache)
          return (queue, index, item, nextCache)
        }
      }
      let initial = min(6, queues.count)
      for queue in 0..<initial { enqueue(queue) }
      var next = initial
      var completed = 0
      while let (queue, index, item, cache) = await group.next() {
        items[index] = item
        completed += 1
        progress(.init(targets[index].path, mode.phase, completed: completed, total: targets.count))
        guard !Task.isCancelled else { continue }
        if !queues[queue].isEmpty {
          enqueue(queue, cache: cache)
        } else if next < queues.count {
          enqueue(next)
          next += 1
        }
      }
    }
    return items.compactMap { $0 }
  }

  private func updateWorktree(
    _ resource: Resource, in record: WorkspaceRecord, mode: WorktreeUpdateMode,
    cache: inout WorktreeFetchCache
  ) async -> ItemResult? {
    var item = ItemResult(resource)
    item.data = [:]
    do {
      try checkCancellation()
      let repository = try await checkedRepository(for: resource, in: record, forBranchUpdate: true)
      let context = try await prepareResourceRead(
        resource, in: record, repository: repository.forLinkedWorktreeUpdate)
      let state = try await worktreeUpdateState(context)
      item.data?["branch"] = state.branch
      let (branch, head) = try state.checkedCheckout()
      let main = repository.mainWorktreeURL
      let origin = try await worktreeOrigin(in: repository)
      let base = try await worktreeUpdateBase(
        for: branch, mode: mode, at: main, origin: origin, context: context, cache: &cache,
        item: &item)
      item.data?["base"] = base.name
      if try await isUpdateAncestor(base.oid, of: head, at: context.path) {
        guard !item.effects.isEmpty else { return nil }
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
          from: head, branch: branch, to: base, mode: mode, at: main, origin: origin,
          context: context, cache: &cache, item: &item)
      }
      try await validateWorktreeUpdate(
        state, mode: mode, origin: origin, base: base, pushCheck: pushCheck,
        repository: repository, context: context)
      try await applyWorktreeUpdate(
        to: base, branch: branch, fastForward: fastForward, context: context, item: &item)
    } catch let skip as WorktreeUpdateSkip {
      fail(&item, skip.error)
      item.status = .skipped
    } catch {
      fail(&item, error)
      if item.reasonCode == "remote-unavailable" { item.status = .skipped }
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
    for branch: String, mode: WorktreeUpdateMode, at main: URL, origin: String,
    context: ResourceReadContext, cache: inout WorktreeFetchCache, item: inout ItemResult
  ) async throws -> FetchedBranch {
    let target = OriginBranch(branch: branch)
    let source: WorktreeFetchSource
    if mode == .followRemote {
      item.data?["base"] = target.name
      source = .named(target, origin: origin)
    } else {
      source = .remoteDefault(origin)
    }
    if let snapshot = try await worktreeFetch(
      source, at: main, context: context, cache: &cache, item: &item)
    {
      return snapshot
    }
    throw WorktreeUpdateSkip("remote-branch-missing", .worktreeRemoteBranchMissing(target.name))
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
        let branch = OriginBranch(branch: String(fetched.name.dropFirst("origin/".count)))
        cache[.named(branch, origin: origin)] = .success(fetched)
        snapshot = fetched
      case .named(let branch, let origin):
        snapshot = try await fetchOriginBranch(branch, at: path, origin: origin)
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
    from head: String, branch: String, to base: FetchedBranch, mode: WorktreeUpdateMode,
    at main: URL, origin: String, context: ResourceReadContext,
    cache: inout WorktreeFetchCache,
    item: inout ItemResult
  ) async throws -> WorktreePushCheck? {
    let path = context.path
    let common = try await git.run(["merge-base", head, base.oid], at: path, allowFailure: true)
    if common.status == 1 {
      throw WorktreeUpdateSkip("unrelated-histories", .worktreeRebaseUnrelated)
    }
    guard common.status == 0 else { throw worktreeUpdateGitFailure("merge-base", common) }
    let range = "\(base.oid)..\(head)"
    let merges = try await git.run(["rev-list", "--merges", "--max-count=1", range], at: path)
    guard merges.text.isEmpty else {
      throw WorktreeUpdateSkip("rebase-merges", .worktreeRebaseContainsMerges)
    }
    var pushCheck: WorktreePushCheck?
    if mode == .followDefault {
      pushCheck = try await checkWorktreePushTarget(
        for: branch, base: base, at: main, origin: origin, context: context, cache: &cache,
        item: &item)
    }
    try await checkRebasePaths(range: range, head: head, base: base.oid, context: context)
    return pushCheck
  }

  private func checkWorktreePushTarget(
    for branch: String, base: FetchedBranch, at path: URL, origin: String,
    context: ResourceReadContext, cache: inout WorktreeFetchCache, item: inout ItemResult
  ) async throws -> WorktreePushCheck {
    let target = OriginBranch(branch: branch)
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
          "require-force-push", .worktreeRebaseNeedsForcePush(target.name))
      }
      return .init(ref: target.ref, observedOID: published.oid)
    }
    // A deleted remote branch can still have a stale local tracking ref.
    let local = try await git.oid(target.ref, at: path)
    return .init(ref: target.ref, observedOID: local)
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
    _ state: WorktreeUpdateState, mode: WorktreeUpdateMode, origin: String, base: FetchedBranch,
    pushCheck: WorktreePushCheck?, repository: RepositoryInspection, context: ResourceReadContext
  ) async throws {
    let path = context.path
    let record = context.workspace
    let changed = WorktreeUpdateSkip("worktree-changed", .worktreeChangedDuringUpdate)
    guard context.isValid(in: record) else { throw changed }
    let current = try await checkedRepository(
      for: context.resource, in: record, forBranchUpdate: true)
    guard current.commonDirectory == repository.commonDirectory else { throw changed }
    try await checkWorktree(
      context.resource, at: path, repository: current.forLinkedWorktreeUpdate, validateHEAD: false)
    let (branch, _) = try state.checkedCheckout()
    if try await git.branchOccupant(branch, at: current.mainWorktreeURL, excluding: path) != nil {
      throw WorktreeUpdateSkip("branch-in-use", .branchIsAlreadyCheckedOut(branch))
    }
    guard try await worktreeOrigin(in: current) == origin else { throw changed }
    if mode == .followDefault {
      let ref = try await git.run(
        ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: current.mainWorktreeURL,
        allowFailure: true)
      guard ref.status == 0 && ref.text == base.ref else { throw changed }
    }
    let latest = try await worktreeUpdateState(context)
    _ = try latest.checkedCheckout()
    guard latest.branch == state.branch, latest.head == state.head,
      try await git.oid(base.ref, at: current.mainWorktreeURL) == base.oid,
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
      ? ["merge", "--ff-only", "--no-squash", "--no-autostash", "--no-overwrite-ignore", base.oid]
      : [
        "rebase", "--merge", "--no-autostash", "--no-update-refs", "--no-rebase-merges",
        "--no-fork-point", "--no-rerere-autoupdate", base.oid,
      ]
    let effect = item.effects.count
    item.effects.append(.init(action, path.path, state: "unknown"))
    do {
      let output = try await git.run(
        ["-c", "submodule.recurse=false"] + arguments, at: path, allowFailure: true,
        cancellable: false)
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
        throw worktreeUpdateGitFailure(action, output)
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
        item.data?["actual-head"] = try? await git.oid("HEAD", at: path, cancellable: false)
        let status = try? await git.run(
          ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"],
          at: path, cancellable: false)
        if let status { item.data?["working-tree"] = status.stdout.isEmpty ? "clean" : "dirty" }
      }
      throw error
    }
  }

  private func worktreeUpdateState(_ context: ResourceReadContext) async throws
    -> WorktreeUpdateState
  {
    let status = try await git.run(
      [
        "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z",
        "--untracked-files=normal", "--ignore-submodules=none",
      ],
      at: context.path)
    let state = try Git.parseWorkingState(status.stdout)
    let ref = try await git.run(
      ["symbolic-ref", "--quiet", "HEAD"], at: context.path, allowFailure: true)
    guard ref.status == 0 || ref.status == 1 else {
      throw worktreeUpdateGitFailure("symbolic-ref", ref)
    }
    let prefix = "refs/heads/"
    let branch =
      ref.status == 0 && ref.text.hasPrefix(prefix) ? String(ref.text.dropFirst(prefix.count)) : nil
    let operationInProgress = updateOperationInProgress(in: context.gitDirectory)
    return .init(
      branch: branch, head: state.headOID, dirty: !state.changes.isEmpty,
      operationInProgress: operationInProgress)
  }

  private func worktreeUpdateGitFailure(_ command: String, _ output: CommandOutput) -> MonoDeckError
  {
    let diagnostic = Git.sanitize(String(decoding: output.stderr, as: UTF8.self))
    return MonoDeckError(
      "git-failed", .gitFailed(command, Int(output.status), .diagnostic(diagnostic)))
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

private enum WorktreeUpdateMode {
  case followDefault
  case followRemote
  var command: String { self == .followDefault ? "worktree.update" : "worktree.pull" }
  var phase: OperationPhase { self == .followDefault ? .updatingWorktrees : .pullingWorktrees }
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

private struct WorktreeUpdateState {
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
