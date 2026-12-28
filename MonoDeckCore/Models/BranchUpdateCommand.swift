public enum BranchUpdateCommand: String, Sendable {
  case syncDefaultBranch = "repo.update"
  case followDefaultBranch = "worktree.update"
  case followRemoteBranch = "worktree.pull"

  public var targetsWorktrees: Bool {
    switch self {
    case .syncDefaultBranch: false
    case .followDefaultBranch, .followRemoteBranch: true
    }
  }

  public var phase: OperationPhase {
    switch self {
    case .syncDefaultBranch: .updatingRepositories
    case .followDefaultBranch: .updatingWorktrees
    case .followRemoteBranch: .pullingWorktrees
    }
  }
}

extension OperationResult {
  public var branchUpdateCommand: BranchUpdateCommand? { BranchUpdateCommand(rawValue: command) }
}
