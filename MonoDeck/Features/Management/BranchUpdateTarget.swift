import Foundation
import MonoDeckCore

// Keep the displayed branch and registration with the action, even when another row is selected.
struct BranchUpdateTarget: Sendable {
  let scope: BranchUpdateScope
  let contextID: UUID
  let record: WorkspaceRecord?
  let summary: GitSummary?
  let identity: ResourceDetailCacheIdentity?

  @MainActor init(
    _ scope: BranchUpdateScope, in workspace: WorkspaceModel, displayed: GitSummary? = nil
  ) {
    self.scope = scope
    contextID = workspace.contextID
    record = workspace.record
    if case .single(let resource) = scope {
      summary = displayed ?? workspace.details.branchSummary(for: resource)
      identity = workspace.details.checkoutIdentity(for: resource)
    } else {
      summary = nil
      identity = nil
    }
  }

  func source(for command: BranchUpdateCommand, fallback: GitSummary? = nil) -> String? {
    switch command {
    case .fromDefaultBranch: summary?.base ?? fallback?.base
    case .fromMatchingRemoteBranch: summary?.remote ?? fallback?.remote
    }
  }

  @MainActor func hasDistinctRemote(in workspace: WorkspaceModel) -> Bool {
    func matches(_ summary: GitSummary?) -> Bool {
      guard let base = summary?.base else { return false }
      return base == summary?.remote
    }
    func groupMatches(_ name: String, _ group: WorktreeGroup) -> Bool {
      matches(workspace.details.branchSummary(for: .group(name)))
        && group.repositoryIDs.allSatisfy {
          matches(
            workspace.details.branchSummary(for: .member(groupName: name, repositoryID: $0)))
        }
    }

    // Menu construction can observe preloaded values, but must never wait for hidden rows.
    switch scope {
    case .single: return !matches(summary)
    case .repositories:
      return !workspace.sidebarStructure.repositories.allSatisfy {
        matches(workspace.details.branchSummary(for: .repository($0.id)))
      }
    case .worktrees:
      return record?.groups.allSatisfy { groupMatches($0.key, $0.value) } != true
    case .group(let name):
      guard let group = record?.groups[name] else { return true }
      return !groupMatches(name, group)
    }
  }
}
