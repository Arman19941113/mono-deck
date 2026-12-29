import AppKit
import MonoDeckCore
import SwiftUI

struct ResourceActions: View {
  var workspace: WorkspaceModel
  var management: ManagementModel
  var text: InterfaceText
  var resource: Resource?
  var body: some View {
    if let resource, workspace.record != nil {
      let context = workspace.contextID
      if case .group(let groupName) = resource {
        Button(text.string(.uiEditWorktreeGroup), image: .DesignIcons.pencil) {
          management.beginEditingGroup(groupName)
        }.disabled(!workspace.canManage)
        Divider()
      }
      let missing = workspace.isActionDirectoryUnavailable(resource)
      if !missing {
        Button(text.string(.uiCopyPath), image: .DesignIcons.copyPath) {
          guard let path = workspace.actionDirectory(resource, in: context, title: .uiCopyPath)
          else { return }
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(path.path, forType: .string)
        }
      }
      Button(text.string(.uiRevealInFinder), image: .DesignIcons.revealInFinder) {
        if let path = workspace.actionDirectory(resource, in: context, title: .uiRevealInFinder) {
          NSWorkspace.shared.activateFileViewerSelecting([path])
        }
      }.disabled(missing)
      Divider()
      if let request = DeleteRequest(resource) {
        Button(text.string(.uiDelete), image: .DesignIcons.delete, role: .destructive) {
          management.prepareDelete(request)
        }.disabled(!workspace.canManage)
      }
    }
  }
}
