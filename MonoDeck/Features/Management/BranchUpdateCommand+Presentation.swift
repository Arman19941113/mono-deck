import DeveloperToolsSupport
import Foundation
import MonoDeckCore

extension BranchUpdateCommand {
  var icon: ImageResource { .DesignIcons.updateBranch }

  var title: LocalizedStringResource {
    switch self {
    case .fromDefaultBranch: .uiUpdateFromDefaultBranch
    case .fromMatchingRemoteBranch: .uiUpdateFromMatchingRemoteBranch
    }
  }

  var help: LocalizedStringResource {
    switch self {
    case .fromDefaultBranch: .uiUpdateFromDefaultBranchHelp
    case .fromMatchingRemoteBranch: .uiUpdateFromMatchingRemoteBranchHelp
    }
  }
}
