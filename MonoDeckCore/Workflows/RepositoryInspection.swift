import Foundation

extension WorkspaceService {
  public func checked(_ resource: Resource, in record: WorkspaceRecord) async throws -> URL {
    let repository = try await checkedRepository(for: resource, in: record)
    let path = try PathSafety.child(resource.path, of: record.rootURL, allowMissing: false)
    try await checkWorktree(resource, at: path, repository: repository)
    return path
  }

  func checkedRepository(
    for resource: Resource, in record: WorkspaceRecord, forBranchUpdate: Bool = false
  ) async throws -> RepositoryInspection {
    try store.checkBoundary(record.rootURL)
    let repository = resource.repositoryID.flatMap { repositoryID in
      record.repositories.first { $0.id == repositoryID }
    }
    let isRegistered = resource.kind == .repository ? repository != nil : record.contains(resource)
    guard isRegistered else {
      throw MonoDeckError("target-not-configured", .resourceIsNotConfigured)
    }
    if resource.repositoryID != nil, repository == nil {
      throw MonoDeckError("target-not-configured", .repositoryIsNotConfigured)
    }
    let mainWorktreeURL = try record.checkedMainWorktreeURL(for: resource)
    let origin = repository?.url
    if forBranchUpdate, let origin {
      var inspection = try await inspectRepository(atMainWorktree: mainWorktreeURL)
      try await git.checkFetchOrigin(origin, at: mainWorktreeURL)
      inspection.origin = origin
      return inspection
    }
    return try await inspectRepository(atMainWorktree: mainWorktreeURL, origin: origin)
  }

  func inspectRepository(atMainWorktree mainWorktreeURL: URL, origin: String? = nil) async throws
    -> RepositoryInspection
  {
    let metadata = try await git.repositoryMetadata(at: mainWorktreeURL)
    if let metadata {
      try await git.checkRepository(
        mainWorktreeURL, origin: origin, main: true, topLevel: metadata.topLevel)
    } else {
      try await git.checkRepository(mainWorktreeURL, origin: origin, main: true)
    }
    let registrations = try await git.registrations(at: mainWorktreeURL)
    let commonDirectory: String
    if let metadata {
      commonDirectory = metadata.commonDirectory
    } else {
      commonDirectory = try await git.run(
        ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: mainWorktreeURL
      ).text
    }
    return .init(
      mainWorktreeURL: mainWorktreeURL, origin: origin, registrations: registrations,
      commonDirectory: commonDirectory)
  }

  func checkWorktree(
    _ resource: Resource, at path: URL, repository: RepositoryInspection, validateHEAD: Bool = true
  ) async throws {
    guard worktreeRegistration(at: path, in: repository.registrations) != nil else {
      throw MonoDeckError(
        "resource-unavailable",
        resource.repositoryID == nil
          ? .groupRootRegistrationIsMissing : .worktreeRegistrationIsMissing(path.path))
    }
    var headValidated = false
    if resource.kind != .repository {
      let actualCommonDirectory: String
      if let metadata = try await git.repositoryMetadata(at: path, validateHEAD: validateHEAD) {
        try await git.checkRepository(path, origin: repository.origin, topLevel: metadata.topLevel)
        actualCommonDirectory = metadata.commonDirectory
        headValidated = validateHEAD
      } else {
        try await git.checkRepository(path, origin: repository.origin)
        actualCommonDirectory = try await git.run(
          ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: path
        ).text
      }
      guard
        PathSafety.identity(URL(fileURLWithPath: repository.commonDirectory))
          == PathSafety.identity(URL(fileURLWithPath: actualCommonDirectory))
      else {
        throw MonoDeckError(
          "resource-unavailable",
          resource.repositoryID == nil
            ? .groupRootBelongsAnotherRepository : .worktreeBelongsAnotherRepository)
      }
    }
    if validateHEAD && !headValidated {
      guard try await git.oid("HEAD", at: path) != nil else {
        throw MonoDeckError("resource-unavailable", .worktreeHEADIsUnavailable)
      }
    }
  }

  func worktreeRegistration(at path: URL, in registrations: [WorktreeRegistration])
    -> WorktreeRegistration?
  {
    let identity = PathSafety.identity(path)
    return registrations.first { PathSafety.identity(URL(fileURLWithPath: $0.path)) == identity }
  }
}

struct RepositoryInspection: Sendable {
  var mainWorktreeURL: URL
  var origin: String?
  var registrations: [WorktreeRegistration]
  var commonDirectory: String

  func checkBranchNotInUse(_ branch: String, excluding worktreePath: String? = nil) throws {
    let occupied = registrations.compactMap { $0.path == worktreePath ? nil : $0.branch }
    guard !occupied.isEmpty else { return }
    let heads = URL(fileURLWithPath: commonDirectory).appending(path: "refs/heads")
    // Differently cased branch names can share one loose ref on case-insensitive volumes.
    let identity = PathSafety.identity(heads.appending(path: branch))
    guard !occupied.contains(where: { PathSafety.identity(heads.appending(path: $0)) == identity })
    else {
      throw MonoDeckError("branch-in-use", .branchIsAlreadyCheckedOut(branch))
    }
  }
}
