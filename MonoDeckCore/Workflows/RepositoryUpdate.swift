import Foundation

extension WorkspaceService {
  public func updateRepositories(at root: URL, progress: ProgressHandler = { _ in }) async
    -> OperationResult
  {
    let command = BranchUpdateCommand.syncDefaultBranch
    var result = OperationResult(command: command.rawValue, workspace: root.path)
    do {
      let record = try store.load(root)
      result.items = record.repositories.map { .notProcessed(.repository($0.id)) }
      progress(.init("", command.phase, total: record.repositories.count))
      await withTaskGroup(of: (Int, ItemResult).self) { group in
        func enqueue(_ index: Int) -> Bool {
          group.addTaskUnlessCancelled {
            (index, await updateRepository(record.repositories[index], in: record))
          }
        }
        var next = 0
        var completed = 0
        while next < min(6, record.repositories.count), enqueue(next) { next += 1 }
        while let (index, item) = await group.next() {
          result.items[index] = item
          completed += 1
          progress(
            .init(
              record.repositories[index].displayName, command.phase,
              completed: completed, total: record.repositories.count))
          if next < record.repositories.count, enqueue(next) { next += 1 }
        }
      }
      result.summarize(
        cancelled: result.items.contains {
          $0.status == .cancelled || $0.reasonCode == "not-processed"
        })
    } catch {
      result = .init(
        command: result.command, workspace: root.path, status: .failed, error: .wrap(error))
    }
    return result
  }

  private func updateRepository(_ repository: Repository, in record: WorkspaceRecord) async
    -> ItemResult
  {
    var item = ItemResult(.repository(repository.id))
    do {
      try checkCancellation()
      let path = try PathSafety.child(item.resource.path, of: record.rootURL)
      guard PathSafety.exists(path) else {
        return ItemResult(
          item.resource, status: .skipped,
          error: MonoDeckError("resource-missing", .repositoryDirectoryIsMissing))
      }
      try await git.checkRepository(path, main: true)
      try await git.checkFetchOrigin(repository.url, at: path)
      let context = try RepositoryUpdateContext(path: path)
      item.data = [:]
      let initial = try await repositoryUpdateState(at: path)
      let refs = try await git.run(
        ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)", "refs/heads/"], at: path
      )
      var localBranchOIDs: [String: String] = [:]
      for line in refs.stdout.split(separator: 10) {
        let fields = line.split(separator: 0, omittingEmptySubsequences: false)
        if fields.count == 3, fields[2].isEmpty {
          localBranchOIDs[String(decoding: fields[0], as: UTF8.self)] = String(
            decoding: fields[1], as: UTF8.self)
        }
      }
      guard let origin = try await resolvedOriginURL(at: path) else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      let base = try await fetchDefaultBranch(at: path, origin: origin)
      base.recordEffects(in: &item, at: path)
      let branchName = base.branch.name
      let localRef = base.branch.ref
      item.data?["branch"] = branchName
      item.data?["base"] = base.branch.trackingName
      if let checkout = initial.branchRef, checkout.hasPrefix("refs/heads/") {
        item.data?["current-branch"] = String(checkout.dropFirst("refs/heads/".count))
      }
      try context.validateIdentity()
      try await git.checkRepository(path, main: true)
      try await git.checkFetchOrigin(repository.url, at: path)
      let current = try await repositoryUpdateState(at: path)
      guard current.branchRef == initial.branchRef, current.headOID == initial.headOID,
        try await git.oid(localRef, at: path) == localBranchOIDs[localRef]
      else { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
      let checkedOut = current.branchRef == localRef
      if let owner = try await git.branchOccupant(
        branchName, at: path, excluding: checkedOut ? path : nil)
      {
        item.data?["worktree-path"] = owner
        throw MonoDeckError("branch-in-use", .branchInUseAt(branchName, owner))
      }
      guard let before = localBranchOIDs[localRef] else {
        throw MonoDeckError("local-branch-missing", .localDefaultBranchMissing(branchName))
      }
      if checkedOut {
        guard current.changes == initial.changes else {
          throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
        }
        if updateOperationInProgress(in: context.gitDirectory.url) {
          throw MonoDeckError("git-operation-in-progress", .worktreeUpdateOperationInProgress)
        }
        guard current.changes.isEmpty else {
          throw MonoDeckError("working-tree-dirty", .workingTreeHasChanges)
        }
      }
      if try await isUpdateAncestor(base.oid, of: before, at: path) {
        item.data?["disposition"] = "up-to-date"
        return item
      }
      guard try await isUpdateAncestor(before, of: base.oid, at: path) else {
        throw MonoDeckError("not-fast-forward", .worktreeUpdateCannotFastForward)
      }
      try context.validateIdentity()
      guard try await git.oid(base.branch.trackingRef, at: path) == base.oid,
        try await git.run(
          ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], at: path, allowFailure: true
        ).text == base.branch.trackingRef
      else { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
      try checkCancellation()
      if checkedOut {
        let latest = try await repositoryUpdateState(at: path)
        guard latest.branchRef == localRef, latest.headOID == before, latest.changes.isEmpty,
          !updateOperationInProgress(in: context.gitDirectory.url)
        else { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
        item.effects.append(.init("fast-forward", path.path, state: "unknown"))
        _ = try await git.run(base.fastForwardArguments, at: path, cancellable: false)
      } else {
        try await advanceUnoccupiedBranch(from: before, to: base, in: context, item: &item)
      }
      try context.validateIdentity()
      guard try await git.oid(localRef, at: path, cancellable: false) == base.oid else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      item.effects[item.effects.count - 1].state = "applied"
      item.data?["disposition"] = "updated"
    } catch {
      if let failure = error as? RemoteFetchFailure {
        item.effects += failure.effects
        fail(&item, failure.error)
      } else {
        fail(&item, error)
      }
      if [
        "branch-in-use", "local-branch-missing", "working-tree-dirty", "git-operation-in-progress",
        "not-fast-forward",
      ].contains(item.reasonCode ?? "") {
        item.status = .skipped
      }
      if !item.effects.isEmpty || item.status == .cancelled {
        let path = record.repositoryDirectoryURL(repository.id)
        if let head = try? await git.oid("HEAD", at: path, cancellable: false) {
          item.data?["actual-head"] = head
        }
        let status = try? await git.run(
          ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=all"],
          at: path, allowFailure: true,
          cancellable: false)
        if status?.status == 0 {
          item.data?["working-tree"] = status?.stdout.isEmpty == true ? "clean" : "dirty"
        }
      }
    }
    return item
  }

  private func advanceUnoccupiedBranch(
    from before: String, to base: FetchedBranch, in context: RepositoryUpdateContext,
    item: inout ItemResult
  ) async throws {
    let path = context.directory.url
    let branchName = base.branch.name
    let localRef = base.branch.ref
    let registrations = try await git.registrations(at: path)
    if let owner = try await git.branchOccupant(branchName, at: path, registrations: registrations)
    {
      item.data?["worktree-path"] = owner
      throw MonoDeckError("branch-in-use", .branchInUseAt(branchName, owner))
    }
    guard let main = registrations.first else {
      throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
    }
    // Git permits a transaction to verify HEAD only for its own checkout.
    var commands: [String]
    if let checkedOut = main.branch {
      commands = ["option no-deref", "symref-verify HEAD", "refs/heads/\(checkedOut)"]
    } else {
      commands = ["verify HEAD", main.oid]
    }
    commands += [
      "option no-deref", "symref-verify refs/remotes/origin/HEAD", base.branch.trackingRef,
      "verify \(base.branch.trackingRef)", base.oid,
      "option no-deref", "update \(localRef)", base.oid, before,
    ]
    try context.validateIdentity()
    try checkCancellation()
    let output = try await git.run(
      ["update-ref", "-m", "MonoDeck: fast-forward default branch", "--stdin", "-z"],
      at: path, allowFailure: true, cancellable: false,
      input: Data((commands.joined(separator: "\0") + "\0").utf8))
    guard output.status == 0 else {
      throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
    }
    item.effects.append(.init("fast-forward", localRef, state: "unknown"))
  }

  private func repositoryUpdateState(at path: URL) async throws -> (
    changes: [FileChange], branchRef: String?, headOID: String?
  ) {
    var reader = git
    reader.runner.environment["GIT_OPTIONAL_LOCKS"] = "0"
    let state = try await reader.workingStateForUpdate(at: path)
    var branchRef = state.branch.map { "refs/heads/\($0)" }
    // Git's status markers can also be legal branch names or describe refs outside refs/heads.
    if state.branch == nil || state.branch == "(null)" {
      let ref = try await git.run(
        ["symbolic-ref", "--quiet", "HEAD"], at: path, allowFailure: true)
      guard ref.status == 0 || ref.status == 1 else {
        throw MonoDeckError("git-failed", .couldNotReadCurrentBranch)
      }
      branchRef = ref.status == 0 ? ref.text : nil
    }
    return (state.changes, branchRef, state.headOID)
  }

  func isUpdateAncestor(
    _ ancestor: String, of descendant: String, at path: URL, cancellable: Bool = true
  ) async throws -> Bool {
    let result = try await git.run(
      ["merge-base", "--is-ancestor", ancestor, descendant], at: path, allowFailure: true,
      cancellable: cancellable)
    switch result.status {
    case 0: return true
    case 1: return false
    default: throw Git.failure("merge-base", result)
    }
  }

  func updateOperationInProgress(in gitDirectory: URL) -> Bool {
    rebaseInProgress(gitDirectory)
      || ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "sequencer", "BISECT_START"].contains {
        PathSafety.exists(gitDirectory.appending(path: $0))
      }
  }

  func rebaseInProgress(_ gitDirectory: URL) -> Bool {
    ["rebase-merge", "rebase-apply"].contains {
      PathSafety.exists(gitDirectory.appending(path: $0))
    }
  }
}

struct RepositoryUpdateContext: Sendable {
  let directory: RepositoryDirectory
  let gitDirectory: RepositoryDirectory
  init(path: URL) throws {
    directory = try RepositoryDirectory(path)
    gitDirectory = try RepositoryDirectory(path.appending(path: ".git"))
  }

  func validateIdentity() throws {
    do {
      try directory.validate()
      try gitDirectory.validate()
    } catch { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
  }
}
