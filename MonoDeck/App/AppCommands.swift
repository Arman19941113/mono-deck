import SwiftUI

struct AppCommands: Commands {
  var model: AppModel
  var startupWindowReady: Bool
  var showAboutPanel: () -> Void
  @Environment(\.openWindow) private var openWindow
  @FocusedValue(WorkspaceModel.self) private var focusedWorkspace

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button(model.text.string(.uiAboutMonoDeck), action: showAboutPanel)
      Button(model.text.string(.uiCheckForUpdates)) {
        openWindow(id: "updates")
        model.updates.check()
      }
    }
    CommandGroup(replacing: .newItem) {}
    CommandGroup(replacing: .singleWindowList) {
      Button {
        openWindow(id: "main")
      } label: {
        Text(verbatim: "MonoDeck")
      }.disabled(!startupWindowReady)
      Button(model.text.string(.uiMonoDeckSetup)) { openWindow(id: "setup") }.disabled(
        model.busy || !startupWindowReady)
    }
    CommandGroup(after: .newItem) {
      Button(model.text.string(.uiRefreshGitDetails)) {
        model.workspace.refreshDetail(userInitiated: true)
      }.keyboardShortcut("r").disabled(model.workspace.selection == nil)
      Button(model.text.string(.uiOpenWorkspaceInCodex)) {
        openWindow(id: "main")
        if let codex = ExternalTool.builtIn.first(where: { $0.id == "codex" }) {
          model.openTool(codex, workspaceRoot: true)
        }
      }
      .help(model.text.string(.uiStartCodexFromWorkspaceRootDiscoverWorkflowSkill))
      .accessibilityHint(model.text.string(.uiStartCodexFromWorkspaceRootDiscoverWorkflowSkill))
    }
    CommandGroup(after: .sidebar) {
      Group {
        Button(model.text.string(.uiSelectPreviousSidebarItem)) {
          focusedWorkspace?.cycleSidebarSelection(by: -1)
        }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
        Button(model.text.string(.uiSelectNextSidebarItem)) {
          focusedWorkspace?.cycleSidebarSelection(by: 1)
        }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
      }.disabled(focusedWorkspace?.canCycleSidebarSelection != true)
    }
    CommandMenu(model.text.string(.uiActions)) {
      Button(model.text.string(.uiAddRepository)) {
        openWindow(id: "main")
        model.management.requestForm(.addRepository)
      }.keyboardShortcut("n")
      Button(model.text.string(.uiCreateWorktreeGroup)) {
        openWindow(id: "main")
        model.management.requestForm(.createGroup)
      }.keyboardShortcut("n", modifiers: [.command, .shift])
      updateButton(.uiUpdateRepositories, help: .uiUpdateRepositoriesHelp) {
        model.management.updateRepositories()
      }
      .disabled(!model.workspace.canManage || model.workspace.sidebarStructure.repositories.isEmpty)
      Group {
        updateButton(.uiUpdateWorktrees, help: .uiUpdateWorktreesHelp) {
          model.management.updateWorktrees()
        }
        updateButton(.uiFollowRemoteBranch, help: .uiFollowRemoteBranchHelp) {
          model.management.pullWorktrees()
        }
      }
      .disabled(!model.workspace.canManage || model.workspace.sidebarStructure.groups.isEmpty)
      Divider()
      ResourceActions(
        workspace: model.workspace, management: model.management, operations: model.operations,
        text: model.presentation.text, resource: model.workspace.selection)
    }
  }

  private func updateButton(
    _ title: LocalizedStringResource, help: LocalizedStringResource, action: @escaping () -> Void
  ) -> some View {
    let title = model.text.string(title)
    let hint = model.text.string(help)
    return Button(title, action: action)
      .help("\(title)\n\(hint)")
      .accessibilityLabel(title)
      .accessibilityHint(hint)
  }
}
