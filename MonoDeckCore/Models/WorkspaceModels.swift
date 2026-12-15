import Foundation

public struct Repository: Codable, Equatable, Identifiable, Sendable {
  public var url: String
  public var displayNameOverride: String?
  public var id: String { (try? RepositoryIdentity(url).id) ?? "invalid-repository" }
  public var displayName: String { displayNameOverride ?? id }
  enum CodingKeys: String, CodingKey {
    case url
    case displayNameOverride = "display-name"
  }
  public init(url: String, displayNameOverride: String? = nil) {
    self.url = url
    self.displayNameOverride = displayNameOverride
  }
}

public struct WorktreeGroup: Codable, Equatable, Sendable {
  public var branchName: String
  public var createdAt: String
  public var repositoryIDs: [String]
  enum CodingKeys: String, CodingKey {
    case branchName = "branch-name"
    case createdAt = "created-at"
    case repositoryIDs = "repository-ids"
  }
  public init(
    branchName: String, createdAt: String = ISO8601DateFormatter().string(from: Date()),
    repositoryIDs: [String] = []
  ) {
    self.branchName = branchName
    self.createdAt = createdAt
    self.repositoryIDs = repositoryIDs
  }
}

public struct WorkspaceRecord: Codable, Equatable, Sendable {
  public var version: Int = 2
  public var root: String
  public var repositories: [Repository] = []
  public var groups: [String: WorktreeGroup] = [:]
  public init(root: String) { self.root = root }
  public var rootURL: URL { URL(fileURLWithPath: root, isDirectory: true) }

  public var registeredResources: [Resource] {
    var resources = repositories.map { Resource.repository($0.id) }
    for (groupName, group) in groupsSortedByName {
      resources.append(.group(groupName))
      for repositoryID in group.repositoryIDs {
        resources.append(.member(groupName: groupName, repositoryID: repositoryID))
      }
    }
    return resources
  }

  public func contains(_ resource: Resource) -> Bool {
    switch resource {
    case .repository(let repositoryID): repositories.contains { $0.id == repositoryID }
    case .group(let groupName): groups[groupName] != nil
    case .member(let groupName, let repositoryID):
      groups[groupName]?.repositoryIDs.contains(repositoryID) == true
    case .workspace, .cli: false
    }
  }

  var groupsSortedByName: [(key: String, value: WorktreeGroup)] {
    groups.sorted { $0.key < $1.key }
  }

  func groupNames(containing repositoryID: String) -> [String] {
    groups.compactMap { groupName, group in
      group.repositoryIDs.contains(repositoryID) ? groupName : nil
    }
  }

  public func repositoryDirectoryURL(_ repositoryID: String) -> URL {
    rootURL.appending(path: "repositories/\(repositoryID)")
  }
  public func groupURL(_ groupName: String) -> URL {
    rootURL.appending(path: "worktrees/\(groupName)")
  }
  public func memberURL(_ groupName: String, _ repositoryID: String) -> URL {
    groupURL(groupName).appending(path: repositoryID)
  }

  func checkedMainWorktreeURL(for resource: Resource) throws -> URL {
    guard let repositoryID = resource.repositoryID else { return rootURL }
    return try PathSafety.child(
      Resource.repository(repositoryID).path, of: rootURL, allowMissing: false)
  }
}
