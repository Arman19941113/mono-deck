public enum BranchUpdateCommand: String, Sendable {
  case fromDefaultBranch = "branch.update-from-default"
  case fromMatchingRemoteBranch = "branch.update-from-matching-remote"

  public var phase: OperationPhase {
    switch self {
    case .fromDefaultBranch: .updatingFromDefaultBranch
    case .fromMatchingRemoteBranch: .updatingFromMatchingRemoteBranch
    }
  }
}

public enum BranchUpdateScope: Equatable, Sendable {
  case repositories
  case worktrees
  case group(String)
  case single(Resource)

  public init(row: Resource) {
    if case .group(let name) = row {
      self = .group(name)
    } else {
      self = .single(row)
    }
  }

  public func targets(in record: WorkspaceRecord) -> [Resource] {
    switch self {
    case .repositories: record.repositories.map { .repository($0.id) }
    case .worktrees: record.registeredResources.filter { $0.groupName != nil }
    case .group(let name):
      if let group = record.groups[name] {
        [.group(name)] + group.repositoryIDs.map { .member(groupName: name, repositoryID: $0) }
      } else {
        []
      }
    case .single(let resource): record.contains(resource) ? [resource] : []
    }
  }
}

extension OperationResult {
  public var branchUpdateCommand: BranchUpdateCommand? { BranchUpdateCommand(rawValue: command) }
}
