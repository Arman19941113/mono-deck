import Foundation
import MonoDeckCore

extension BranchUpdateCommand {
  var title: LocalizedStringResource {
    switch self {
    case .syncDefaultBranch: .uiUpdateRepositories
    case .followDefaultBranch: .uiUpdateWorktrees
    case .followRemoteBranch: .uiFollowRemoteBranch
    }
  }

  var help: LocalizedStringResource {
    switch self {
    case .syncDefaultBranch: .uiUpdateRepositoriesHelp
    case .followDefaultBranch: .uiUpdateWorktreesHelp
    case .followRemoteBranch: .uiFollowRemoteBranchHelp
    }
  }

  var noChangesMessage: LocalizedStringResource {
    switch self {
    case .syncDefaultBranch: .uiRepositoriesNeedNoUpdate
    case .followDefaultBranch: .uiWorktreesNeedNoUpdate
    case .followRemoteBranch: .uiRemoteBranchesNeedNoUpdate
    }
  }
}
