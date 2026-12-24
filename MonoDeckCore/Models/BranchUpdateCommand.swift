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

  public func fetchedDefaultBranches(in record: WorkspaceRecord) -> Set<Resource> {
    guard workspace == record.root, !dryRun,
      branchUpdateCommand == .syncDefaultBranch || branchUpdateCommand == .followDefaultBranch
    else { return [] }
    var fetched = Set(items.filter { $0.data?["base"] != nil }.map(\.resource))
    if branchUpdateCommand == .followDefaultBranch, reasonCode == nil {
      // Follow Default Branch omits worktrees that were already up to date after fetching.
      let reported = Set(items.map(\.resource))
      fetched.formUnion(
        record.registeredResources.filter {
          $0.kind != .repository && !reported.contains($0)
        })
    }
    return fetched
  }
}
