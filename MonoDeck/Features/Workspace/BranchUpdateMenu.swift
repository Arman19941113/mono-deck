import MonoDeckCore
import SwiftUI

struct BranchUpdateMenu: View {
  let workspace: WorkspaceModel
  let management: ManagementModel
  let text: InterfaceText
  let scope: BranchUpdateScope?
  var showBranchNames = true

  var body: some View {
    let target = scope.map { BranchUpdateTarget($0, in: workspace) }
    Group {
      button(.fromDefaultBranch, target: target)
      if target?.hasDistinctRemote(in: workspace) != false {
        button(.fromMatchingRemoteBranch, target: target)
      }
    }
    .disabled(target == nil || !workspace.canManage || target?.summary?.detachedHeadShortOID != nil)
  }

  private func button(_ command: BranchUpdateCommand, target: BranchUpdateTarget?) -> some View {
    let source = showBranchNames ? target?.source(for: command) : nil
    let title = source.map { text.string(.uiUpdateFromBranch($0)) } ?? text.string(command.title)
    let hint = text.string(command.help)
    return Button(title, image: command.icon) {
      if let target { management.updateBranches(command, target: target) }
    }
    .help(hint)
    .accessibilityHint(hint)
  }
}
