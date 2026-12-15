import Foundation

extension WorkspaceService {
  func recoverWorkspaceRecord(_ root: URL) async throws -> WorkspaceRecord {
    let started = ContinuousClock.now
    defer { git.runner.diagnostics?.record("recovery.scan", duration: started.duration(to: .now)) }
    var record = WorkspaceRecord(root: root.path)
    let workspace = try await inspectRepository(atMainWorktree: root)
    let candidates = try await recoverResources(
      recoveryEntries("repositories", at: root), phase: "repositories"
    ) { entry -> RecoveredRepository? in
      let path = try PathSafety.child(
        "repositories/\(entry.lastPathComponent)", of: root, allowMissing: false)
      let origin = try await git.run(["config", "--get", "remote.origin.url"], at: path).text
      let identity = try RepositoryIdentity(origin)
      let expected = try PathSafety.child(
        "repositories/\(identity.id)", of: root, allowMissing: false)
      guard PathSafety.identity(path) == PathSafety.identity(expected) else { return nil }
      var inspection = try await inspectRepository(atMainWorktree: path)
      inspection.origin = origin
      try await checkWorktree(.repository(identity.id), at: path, repository: inspection)
      return .init(repository: Repository(url: origin), inspection: inspection)
    }
    var identities = Set<String>()
    let repositories = candidates.filter {
      identities.insert($0.repository.id.lowercased()).inserted
    }
    record.repositories = repositories.map(\.repository)
    git.runner.diagnostics?.record("recovery.repositories.accepted", count: repositories.count)
    let createdAt = ISO8601DateFormatter().string(from: Date())
    let recoveredGroups = try await recoverResources(
      recoveryEntries("worktrees", at: root), phase: "groups"
    ) { entry -> (String, WorktreeGroup)? in
      let name = entry.lastPathComponent
      try PathSafety.groupName(name)
      let path = try PathSafety.child("worktrees/\(name)", of: root, allowMissing: false)
      try await checkWorktree(.group(name), at: path, repository: workspace)
      let registration = worktreeRegistration(at: path, in: workspace.registrations)
      let branch = registration?.branch ?? name
      try await git.validateRef(branch, at: root)
      return (name, WorktreeGroup(branchName: branch, createdAt: createdAt))
    }
    let groups = recoveredGroups.map { $0.0 }
    record.groups = Dictionary(uniqueKeysWithValues: recoveredGroups)
    git.runner.diagnostics?.record("recovery.groups.accepted", count: groups.count)
    let memberCandidates = groups.flatMap { name in
      repositories.map {
        RecoveryMember(groupName: name, repositoryID: $0.repository.id, inspection: $0.inspection)
      }
    }
    let members = try await recoverResources(memberCandidates, phase: "members") { member in
      let resource = Resource.member(groupName: member.groupName, repositoryID: member.repositoryID)
      let path = try PathSafety.child(resource.path, of: root, allowMissing: false)
      try await checkWorktree(resource, at: path, repository: member.inspection)
      return member
    }
    for member in members {
      record.groups[member.groupName]?.repositoryIDs.append(member.repositoryID)
    }
    git.runner.diagnostics?.record("recovery.members.accepted", count: members.count)
    try checkCancellation()
    guard !record.repositories.isEmpty || !record.groups.isEmpty else {
      throw MonoDeckError("workspace-not-empty", .noRecoverableWorkspaceResources)
    }
    try store.validate(record)
    return record
  }

  private func recoverResources<Input: Sendable, Output: Sendable>(
    _ inputs: [Input], phase: String,
    check: @escaping @Sendable (Input) async throws -> Output?
  ) async throws -> [Output] {
    let started = ContinuousClock.now
    defer {
      git.runner.diagnostics?.record(
        "recovery.\(phase)", duration: started.duration(to: .now), count: inputs.count)
    }
    try checkCancellation()
    return try await withThrowingTaskGroup(of: (Int, Output?).self) { group in
      func enqueue(_ index: Int) {
        group.addTask {
          try checkCancellation()
          do {
            return (index, try await check(inputs[index]))
          } catch {
            // Skip invalid entries, but cancellation must stop the entire recovery.
            try checkCancellation()
            return (index, nil)
          }
        }
      }
      var results = [Output?](repeating: nil, count: inputs.count)
      var next = min(4, inputs.count)
      for index in 0..<next { enqueue(index) }
      while let (index, result) = try await group.next() {
        try checkCancellation()
        results[index] = result
        if next < inputs.count {
          enqueue(next)
          next += 1
        }
      }
      try checkCancellation()
      return results.compactMap { $0 }
    }
  }

  private func recoveryEntries(_ name: String, at root: URL) throws -> [URL] {
    let directory = try PathSafety.child(name, of: root)
    guard PathSafety.exists(directory) else { return [] }
    return try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil
    )
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
}

private struct RecoveredRepository: Sendable {
  let repository: Repository
  let inspection: RepositoryInspection
}

private struct RecoveryMember: Sendable {
  let groupName: String
  let repositoryID: String
  let inspection: RepositoryInspection
}
