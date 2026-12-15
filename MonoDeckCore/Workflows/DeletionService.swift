import Foundation

public enum DeleteRequest: Sendable {
  case repository(String)
  case group(String)
  case member(groupName: String, repositoryID: String)
  case members(groupName: String, repositoryIDs: [String])

  public init?(_ resource: Resource) {
    switch resource {
    case .repository(let name): self = .repository(name)
    case .group(let name): self = .group(name)
    case .member(let group, let repo): self = .member(groupName: group, repositoryID: repo)
    case .workspace, .cli: return nil
    }
  }
}

extension WorkspaceService {
  public func previewDelete(
    _ request: DeleteRequest, at root: URL,
    publish: @Sendable (DeletionTarget) async -> Void = { _ in }
  ) async throws -> [DeletionTarget] {
    let record = try await read(root)
    let reader = inspectionService()
    return try await reader.deletionTargets(
      deleteResources(request, record: record), record: record, publish: publish)
  }
  public func delete(
    _ request: DeleteRequest, at root: URL, authorization: [DeletionTarget]? = nil,
    confirmCurrentTargets: Bool = false, dryRun: Bool = false, progress: ProgressHandler = { _ in }
  ) async -> OperationResult {
    let command: String
    switch request {
    case .repository: command = "repo.delete"
    case .group: command = "group.delete"
    case .member, .members: command = "group.member.delete"
    }
    var result = OperationResult(command: command, workspace: root.path)
    var cleanup = WorktreeRemovalBatch(removal: worktreeRemoval)
    do {
      if dryRun || (authorization == nil && !confirmCurrentTargets) {
        let preview = try await previewDelete(request, at: root)
        result.plan = deletionPlan(preview)
        result.dryRun = dryRun
        result.status = dryRun ? .success : .confirmationRequired
        if !dryRun { result.reasonCode = "confirmation-required" }
        return result
      }
      let lease = try await store.lock(root)
      defer { lease.unlock() }
      var record = try store.load(root)
      let targets = try await authorizedDeletionTargets(
        deleteResources(request, record: record), record: record, authorization: authorization,
        confirmCurrentTargets: confirmCurrentTargets)
      result.items = await deleteTargets(
        targets, record: &record, cleanup: &cleanup, progress: progress)
      result.summarize(cancelled: result.items.contains { $0.status == .cancelled })
    } catch {
      result = .init(command: command, workspace: root.path, status: .failed, error: .wrap(error))
      result.dryRun = dryRun
    }
    await cleanup.finish()
    return result
  }

  func deletionPlan(_ targets: [DeletionTarget]) -> OperationPlan {
    let actions = targets.flatMap { target -> [PlannedAction] in
      var actions: [PlannedAction] = []
      if target.resource.kind == .repository {
        if target.exists {
          actions.append(.init("move-to-trash", resource: target.resource, target: target.path))
        }
      } else {
        if target.exists || target.gitRegistered {
          actions.append(.init("remove-worktree", resource: target.resource, target: target.path))
        }
      }
      actions.append(
        .init("remove-record-entry", resource: target.resource, target: target.resource.path))
      if let branch = target.branch {
        actions.append(.init("delete-branch", resource: target.resource, target: branch))
      }
      return actions
    }
    return .init(actions: actions, deletions: targets)
  }

  func authorizedDeletionTargets(
    _ resources: [Resource], record: WorkspaceRecord, authorization: [DeletionTarget]?,
    confirmCurrentTargets: Bool = false
  ) async throws -> [DeletionTarget] {
    let changed = MonoDeckError(
      "confirmation-changed", .deletionTargetsOrCheckedOutBranchesChangedNothing)
    guard resources.isEmpty || authorization != nil || confirmCurrentTargets else { throw changed }
    let targets = try await deletionTargets(resources, record: record, readRisks: false)
    guard let authorization else { return targets }
    guard authorization.count == targets.count,
      zip(authorization, targets).allSatisfy({ a, b in
        a.resource == b.resource && a.path == b.path && a.branch == b.branch
          && a.detached == b.detached
      })
    else { throw changed }
    return targets
  }

  func deleteTargets(
    _ targets: [DeletionTarget], record: inout WorkspaceRecord, cleanup: inout WorktreeRemovalBatch,
    progress: ProgressHandler
  ) async -> [ItemResult] {
    var items: [ItemResult] = []
    for (index, target) in targets.enumerated() {
      let item = await delete(target, record: &record, cleanup: &cleanup, progress: progress)
      items.append(item)
      if item.status != .success {
        items += targets.dropFirst(index + 1).map { .notProcessed($0.resource) }
        break
      }
    }
    return items
  }

  public func deleteResources(_ request: DeleteRequest, record: WorkspaceRecord) throws
    -> [Resource]
  {
    switch request {
    case .repository(let repositoryID):
      guard record.contains(.repository(repositoryID)) else {
        throw MonoDeckError("target-not-configured", .repositoryIsNotConfigured)
      }
      return record.groupNames(containing: repositoryID).sorted()
        .map { .member(groupName: $0, repositoryID: repositoryID) } + [.repository(repositoryID)]
    case .group(let groupName):
      guard let group = record.groups[groupName] else {
        throw MonoDeckError("target-not-configured", .groupIsNotConfigured)
      }
      return group.repositoryIDs.map { .member(groupName: groupName, repositoryID: $0) }
        + [.group(groupName)]
    case .member(let groupName, let repositoryID):
      let member = Resource.member(groupName: groupName, repositoryID: repositoryID)
      guard record.contains(member) else {
        throw MonoDeckError("target-not-configured", .worktreeIsNotRegisteredInGroup)
      }
      return [member]
    case .members(let groupName, let repositoryIDs):
      guard !repositoryIDs.isEmpty else {
        throw MonoDeckError("invalid-input", .chooseAtLeastOneRepository)
      }
      guard Set(repositoryIDs).count == repositoryIDs.count else {
        throw MonoDeckError(
          "invalid-input", .groupMembersMustReferenceDistinctConfiguredRepositories)
      }
      return try repositoryIDs.flatMap {
        try deleteResources(.member(groupName: groupName, repositoryID: $0), record: record)
      }
    }
  }
  func deletionTargets(
    _ resources: [Resource], record: WorkspaceRecord, readRisks: Bool = true,
    publish: @Sendable (DeletionTarget) async -> Void = { _ in }
  ) async throws -> [DeletionTarget] {
    for case .repository(let repositoryID) in resources {
      try await checkUnmanagedWorktrees(repositoryID, record: record)
    }
    return try await withThrowingTaskGroup(of: (Int, DeletionTarget).self) { group in
      func enqueue(_ index: Int) {
        group.addTask {
          (index, try await deletionTarget(resources[index], record: record, readRisks: readRisks))
        }
      }
      var targets = [DeletionTarget?](repeating: nil, count: resources.count)
      var next = min(6, resources.count)
      for index in 0..<next { enqueue(index) }
      while let (index, target) = try await group.next() {
        try checkCancellation()
        targets[index] = target
        if next < resources.count {
          enqueue(next)
          next += 1
        }
        await publish(target)
      }
      try checkCancellation()
      return targets.compactMap { $0 }
    }
  }
  private func deletionTarget(_ resource: Resource, record: WorkspaceRecord, readRisks: Bool)
    async throws -> DeletionTarget
  {
    let path = try PathSafety.child(resource.path, of: record.rootURL)
    let exists = PathSafety.exists(path)
    if case .repository(let repositoryID) = resource {
      if exists {
        _ = try await checked(resource, in: record)
      } else if record.groups.values.contains(where: { $0.repositoryIDs.contains(repositoryID) }) {
        throw MonoDeckError("resource-unavailable", .missingRepositoryStillHasConfiguredMembers)
      }
      var risks: [UserMessage] =
        exists ? [.repositoryCloneWillBeMovedToTrash] : [.onlyRepositoryRecordEntryWillBeRemoved]
      var dirty: Bool?
      if exists && readRisks {
        let count = try await git.changeCount(at: path)
        dirty = count > 0
        risks.append(count == 0 ? .workingTreeIsClean : .changedPathsWillBeMovedTrash(count))
      }
      return .init(
        resource: resource, path: path.path, branch: nil, detached: false, gitRegistered: exists,
        exists: exists, risks: risks.map(\.englishDescription), riskMessages: risks, dirty: dirty)
    }
    let mainWorktreeURL = try record.checkedMainWorktreeURL(for: resource)
    let repository = try await inspectRepository(atMainWorktree: mainWorktreeURL)
    let entry = worktreeRegistration(at: path, in: repository.registrations)
    guard !exists || entry != nil else {
      throw MonoDeckError(
        "resource-unavailable", .existingDirectoryHasNoMatchingGitRegistration(path.path))
    }
    if let entry {
      try checkWorktreeUnlocked(entry, at: path)
      if let branch = entry.branch {
        try repository.checkBranchNotInUse(branch, excluding: entry.path)
      }
    }
    var risks: [UserMessage] = []
    var dirty: Bool?
    if exists {
      try await checkWorktree(resource, at: path, repository: repository, validateHEAD: false)
    }
    if exists && readRisks {
      do {
        let count = try await git.changeCount(at: path)
        dirty = count > 0
        risks.append(
          count == 0 ? .workingTreeIsClean : .changedPathsWillBePermanentlyDeleted(count))
      } catch {
        try checkCancellation()
        let failure = MonoDeckError.wrap(error)
        guard failure.code != "cancelled" else { throw failure }
        risks.append(failure.userMessage)
      }
    }
    if readRisks {
      if let branch = entry?.branch {
        risks.append(.currentLocalBranchWillBePermanentlyDeletedIncluding(branch))
      } else {
        risks.append(
          entry == nil ? .missingWorktreeRemovesOnlyRecordEntry : .detachedHEADNoBranchDelete)
      }
    }
    return .init(
      resource: resource, path: path.path, branch: entry?.branch,
      detached: entry != nil && entry?.branch == nil, gitRegistered: entry != nil, exists: exists,
      risks: risks.map(\.englishDescription), riskMessages: risks, dirty: dirty)
  }
  private func checkUnmanagedWorktrees(_ repositoryID: String, record: WorkspaceRecord) async throws
  {
    let resource = Resource.repository(repositoryID)
    let mainWorktreeURL = try PathSafety.child(resource.path, of: record.rootURL)
    guard PathSafety.exists(mainWorktreeURL) else { return }
    let repository = try await checkedRepository(for: resource, in: record)
    try await checkWorktree(resource, at: mainWorktreeURL, repository: repository)
    let allowed = Set(
      [PathSafety.identity(mainWorktreeURL)]
        + record.groupNames(containing: repositoryID).map {
          PathSafety.identity(record.memberURL($0, repositoryID))
        })
    let others = repository.registrations.filter {
      !allowed.contains(PathSafety.identity(URL(fileURLWithPath: $0.path)))
    }
    guard others.isEmpty else {
      throw MonoDeckError("unmanaged-worktree", .unmanagedWorktrees(others.map(\.path)))
    }
  }
  private func delete(
    _ target: DeletionTarget, record: inout WorkspaceRecord, cleanup: inout WorktreeRemovalBatch,
    progress: ProgressHandler
  ) async -> ItemResult {
    var item = ItemResult(target.resource)
    do {
      try checkCancellation()
      let resource = target.resource
      let path = try PathSafety.child(resource.path, of: record.rootURL)
      if case .repository(let repositoryID) = resource {
        try await checkUnmanagedWorktrees(repositoryID, record: record)
        guard !record.groups.values.contains(where: { $0.repositoryIDs.contains(repositoryID) })
        else { throw MonoDeckError("resource-unavailable", .repositoryMembersMustBeRemovedFirst) }
      } else if case .group(let groupName) = resource {
        guard record.groups[groupName]?.repositoryIDs.isEmpty == true else {
          throw MonoDeckError("resource-unavailable", .groupStillHasMembers)
        }
      }
      try checkCancellation()
      // Accept cancellation requests while non-cancellable commands finish this resource.
      progress(.init(resource.path, .deleting, cancellable: false))
      if resource.kind == .repository {
        if PathSafety.exists(path) {
          let trash = try trashDirectory(path)
          item.trashPath = trash.path
          item.effects.append(.init("move-to-trash", path.path))
        }
        var candidate = record
        candidate.repositories.removeAll { $0.id == resource.repositoryID }
        try persist(candidate, into: &record)
        item.effects.append(.init("remove-record-entry", resource.path))
      } else {
        let repository =
          resource.repositoryID.map { record.repositoryDirectoryURL($0) } ?? record.rootURL
        if target.gitRegistered || target.exists {
          try await removeWorktree(path, at: repository, cleanup: &cleanup, item: &item)
        }
        var candidate = record
        if let repo = resource.repositoryID {
          candidate.groups[resource.groupName!]!.repositoryIDs.removeAll { $0 == repo }
        } else {
          candidate.groups.removeValue(forKey: resource.groupName!)
        }
        try persist(candidate, into: &record)
        item.effects.append(.init("remove-record-entry", resource.path))
        if let branch = target.branch {
          do {
            _ = try await git.run(
              ["branch", "-D", "--", branch], at: repository, cancellable: false)
            item.effects.append(.init("delete-branch", branch))
          } catch let failure as MonoDeckError {
            guard case .gitFailed("branch", 1, _) = failure.userMessage else { throw failure }
            let present = try await git.run(
              ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], at: repository,
              allowFailure: true, cancellable: false)
            guard present.status == 1 else { throw failure }
          }
        }
      }
      progress(.init(resource.path, .deleted, snapshot: record))
    } catch {
      fail(&item, error)
      if let branch = target.branch {
        let branchMessage = UserMessage.branchTargetCompletedEffectsAreRetained(branch)
        item.userMessage = .joined(
          [item.userMessage, branchMessage].compactMap { $0 }, separator: " ")
        item.message = [item.message, branchMessage.englishDescription].compactMap { $0 }
          .joined(separator: " ")
      }
    }
    return item
  }

  private func removeWorktree(
    _ path: URL, at repository: URL, cleanup: inout WorktreeRemovalBatch, item: inout ItemResult
  ) async throws {
    let registrations = try await git.registrations(at: repository, cancellable: false)
    guard let entry = worktreeRegistration(at: path, in: registrations) else {
      throw MonoDeckError("resource-unavailable", .worktreeRegistrationIsMissing(path.path))
    }
    try checkWorktreeUnlocked(entry, at: path)
    item.effects.append(.init("remove-worktree", path.path, state: "unknown"))
    let effect = item.effects.count - 1
    let staged = cleanup.stage(path)
    do {
      _ = try await git.run(
        ["worktree", "remove", "--force", "--", path.path], at: repository, cancellable: false)
    } catch {
      guard let staged else { throw error }
      let current = try? await git.registrations(at: repository, cancellable: false)
      let recoveryMessage: UserMessage
      if let current, worktreeRegistration(at: path, in: current) != nil,
        cleanup.restore(staged, to: path)
      {
        item.effects[effect].state = "reverted"
        recoveryMessage = .worktreeFilesRestoredToOriginalPath
      } else {
        recoveryMessage = .worktreeFilesRetainedAt(staged.path)
      }
      let failure = MonoDeckError.wrap(error)
      throw MonoDeckError(
        failure.code, .joined([failure.userMessage, recoveryMessage], separator: "\n"))
    }
    if let staged { cleanup.didUnregister(staged) }
    item.effects[effect].state = "applied"
  }

  private func checkWorktreeUnlocked(_ registration: WorktreeRegistration, at path: URL) throws {
    guard !registration.locked else {
      throw MonoDeckError("worktree-locked", .worktreeIsLocked(path.path))
    }
  }
}
