import AppKit
import MonoDeckCore
import SwiftUI

// Expansion state belongs inside the AppKit-hosted sidebar so root-view updates preserve its animation history.
struct WorkspaceSidebar: View {
  @Bindable var workspace: WorkspaceModel
  var management: ManagementModel
  var preferences: AppPreferences
  let terminal: TerminalModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @AppStorage private var repositoriesExpanded: Bool
  @AppStorage private var groupsExpanded: Bool
  @FocusState private var sidebarFocused: Bool
  private var expansionAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }

  init(
    workspace: WorkspaceModel, management: ManagementModel,
    preferences: AppPreferences, terminal: TerminalModel
  ) {
    self.workspace = workspace
    self.management = management
    self.preferences = preferences
    self.terminal = terminal
    _repositoriesExpanded = AppStorage(
      wrappedValue: true, workspace.sidebarPreferenceKey("repositoriesExpanded"),
      store: preferences.defaults)
    _groupsExpanded = AppStorage(
      wrappedValue: true, workspace.sidebarPreferenceKey("groupsExpanded"),
      store: preferences.defaults)
  }

  var body: some View {
    // Build rows outside the geometry closure; width changes only need to resize the viewport.
    let sections = sections
    let resources = Set(visibleResources)
    let workspaceRoot = workspace.record?.root
    GeometryReader { geometry in
      ScrollViewReader { proxy in
        ScrollView {
          sections
            .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
            .background {
              Button {
                workspace.selection = nil
                sidebarFocused = true
              } label: {
                Color.clear.contentShape(Rectangle())
              }.accessibilityLabel(preferences.text.string(.uiShowWorkspace))
            }
        }
        .onChange(of: workspace.selection, initial: true) { _, selection in
          if let selection { proxy.scrollTo(selection.id) }
        }
        .onChange(of: resources, initial: true) { _, resources in
          if let workspaceRoot { workspace.setVisibleResources(resources, in: workspaceRoot) }
        }
      }
    }
    .background(DesignStyle.sidebar)
    .buttonStyle(SidebarButtonStyle())
    .focusable().focused($sidebarFocused).focusEffectDisabled()
    .onAppear { workspace.refreshSidebarStructure() }
    .onReceive(
      NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
    ) { _ in
      workspace.refreshSidebarStructure()
    }
    .onKeyPress(.downArrow) { moveSelection(1) }
    .onKeyPress(.upArrow) { moveSelection(-1) }
    .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
      guard !press.modifiers.contains([.command, .option]), let selection = workspace.selection,
        let group = selection.groupName
      else { return .ignored }
      if press.key == .rightArrow {
        guard selection.kind == .group else { return .ignored }
        workspace.expandedGroups.insert(group)
      } else {
        workspace.expandedGroups.remove(group)
        workspace.selection = .group(group)
      }
      return .handled
    }
  }

  private var sections: some View {
    let structure = workspace.sidebarStructure
    let sessions = terminal.sidebarSessions(
      in: workspace.record?.rootURL, expandedGroups: workspace.expandedGroups)
    func row(_ resource: Resource, title: String) -> some View {
      WorkspaceSidebarRow(
        workspace: workspace, management: management,
        preferences: preferences, resource: resource, title: title,
        sidebarFocused: $sidebarFocused, terminalSessions: sessions[resource] ?? [],
        showTerminal: showTerminal)
    }
    return VStack(spacing: 12) {
      VStack(spacing: 0) {
        sectionHeader("repositories", expanded: $repositoriesExpanded, add: .addRepository)
        if repositoriesExpanded {
          VStack(spacing: 0) {
            ForEach(structure.repositories) { repo in
              row(.repository(repo.id), title: repo.title)
            }
          }.transition(.opacity)
        }
      }.clipped()
      VStack(spacing: 0) {
        sectionHeader("worktrees", expanded: $groupsExpanded, add: .createGroup)
        if groupsExpanded {
          VStack(spacing: 6) {
            ForEach(structure.groups) { group in
              VStack(spacing: 0) {
                row(.group(group.name), title: group.name)
                if workspace.expandedGroups.contains(group.name) {
                  VStack(spacing: 0) {
                    ForEach(group.members) { repo in
                      row(.member(groupName: group.name, repositoryID: repo.id), title: repo.title)
                    }
                  }.transition(.opacity)
                }
              }.clipped()
            }
          }.transition(.opacity)
        }
      }.clipped()
    }
    .animation(expansionAnimation, value: repositoriesExpanded)
    .animation(expansionAnimation, value: groupsExpanded)
    .animation(expansionAnimation, value: workspace.expandedGroups)
    .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 12)
  }

  private func showTerminal(_ session: TerminalModel.Session) {
    guard let root = workspace.record?.rootURL, session.isRunning,
      terminal.tab(in: root, for: session.resource)?.contains(session) == true
    else { return }
    session.didFocus()
    workspace.selectTerminal(session.resource)
    session.process.focus()
  }

  private func sectionHeader(_ title: String, expanded: Binding<Bool>, add: ManagementFormAction)
    -> some View
  {
    let addTitle = preferences.text.string(
      add == .addRepository ? .uiAddRepository2 : .uiCreateWorktreeGroup2)
    return HStack(spacing: 0) {
      Button {
        expanded.wrappedValue.toggle()
      } label: {
        HStack(spacing: 7) {
          DisclosureIcon(expanded: expanded.wrappedValue)
          Text(title).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DesignStyle.sidebarHeader)
          Spacer(minLength: 0)
        }.contentShape(Rectangle())
      }.accessibilityLabel(title).accessibilityValue(
        expanded.wrappedValue
          ? preferences.text.string(.uiExpanded) : preferences.text.string(.uiCollapsed)
      )
      .padding(.trailing, 4)
      if add == .addRepository {
        updateButton(.syncDefaultBranch)
      } else {
        updateButton(.followRemoteBranch)
        updateButton(.followDefaultBranch)
      }
      headerButton("SidebarAdd") {
        management.requestForm(add)
      }
      .help(addTitle)
      .accessibilityLabel(addTitle)
    }.frame(height: 26)
  }

  @ViewBuilder private func updateButton(_ command: BranchUpdateCommand) -> some View {
    if management.hasTargets(for: command) {
      let title = preferences.text.string(command.title)
      let hint = preferences.text.string(command.help)
      let icon =
        switch command {
        case .syncDefaultBranch: "SyncDefaultBranch"
        case .followRemoteBranch: "FollowRemoteBranch"
        case .followDefaultBranch: "FollowDefaultBranch"
        }
      headerButton(icon) {
        management.updateBranches(command)
      }
      .help("\(title)\n\(hint)")
      .accessibilityLabel(title)
      .accessibilityHint(hint)
    }
  }

  private func headerButton(_ icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      DesignIcon(name: icon, size: 15).frame(width: 24, height: 24)
    }
    .buttonStyle(
      HoverPlainButtonStyle(
        shape: Circle(), foreground: DesignStyle.sidebarHeader,
        hoverForeground: DesignStyle.sidebarHeader
      )
    )
  }

  private var visibleResources: [Resource] {
    workspace.sidebarStructure.resources(
      expandedGroups: workspace.expandedGroups,
      repositoriesExpanded: repositoriesExpanded, groupsExpanded: groupsExpanded)
  }

  private func moveSelection(_ offset: Int) -> KeyPress.Result {
    let resources = visibleResources
    guard !resources.isEmpty else { return .ignored }
    let current =
      workspace.selection.flatMap { resources.firstIndex(of: $0) }
      ?? (offset > 0 ? -1 : resources.count)
    workspace.selection = resources[min(resources.count - 1, max(0, current + offset))]
    return .handled
  }
}
