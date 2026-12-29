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
        SidebarSectionHeader(
          expanded: $repositoriesExpanded, add: .addRepository,
          workspace: workspace, management: management, text: preferences.text)
        if repositoriesExpanded {
          VStack(spacing: 0) {
            ForEach(structure.repositories) { repo in
              row(.repository(repo.id), title: repo.title)
            }
          }.transition(.opacity)
        }
      }.clipped()
      VStack(spacing: 0) {
        SidebarSectionHeader(
          expanded: $groupsExpanded, add: .createGroup,
          workspace: workspace, management: management, text: preferences.text)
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

private struct SidebarSectionHeader: View {
  @Binding var expanded: Bool
  let add: ManagementFormAction
  let workspace: WorkspaceModel
  let management: ManagementModel
  let text: InterfaceText
  private var scope: BranchUpdateScope { add == .addRepository ? .repositories : .worktrees }

  var body: some View {
    let title = add == .addRepository ? "repositories" : "worktrees"
    HStack(spacing: 0) {
      Button {
        expanded.toggle()
      } label: {
        HStack(spacing: 7) {
          DisclosureIcon(expanded: expanded)
          Text(title).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(DesignStyle.sidebarHeader)
          Spacer(minLength: 0)
        }.frame(height: 26).contentShape(Rectangle())
      }
      .accessibilityLabel(title)
      .accessibilityValue(text.string(expanded ? .uiExpanded : .uiCollapsed))
      if let progress = management.sidebarUpdate(for: scope) {
        SidebarUpdateIndicator(progress: progress, management: management, text: text)
      }
    }
    .contextMenu { actions.labelStyle(.titleAndIcon) }
  }

  @ViewBuilder private var actions: some View {
    if management.hasTargets(for: scope) {
      BranchUpdateMenu(workspace: workspace, management: management, text: text, scope: scope)
      Divider()
    }
    let addTitle = text.string(add == .addRepository ? .uiAddRepository : .uiCreateWorktreeGroup)
    Button(addTitle, image: .DesignIcons.sidebarAdd) {
      management.requestForm(add)
    }
  }
}

struct SidebarUpdateIndicator: View {
  let progress: OperationProgress
  let management: ManagementModel
  let text: InterfaceText
  @State private var hovered = false

  var body: some View {
    let canCancel = management.canCancelBranchUpdate
    let action = text.string(canCancel ? .uiCancelBranchUpdate : .uiCancelling)
    let phase = text.phaseText(progress.phase)
    let count =
      progress.total > 1
      ? "\(text.number(progress.completed))/\(text.number(progress.total))" : nil
    Button {
      management.cancelBranchUpdate()
    } label: {
      HStack(spacing: 0) {
        if let count {
          Text(count).font(.system(size: 11)).monospacedDigit()
            .foregroundStyle(DesignStyle.gitSecondary)
        }
        ZStack {
          if hovered && canCancel {
            Image(systemName: "xmark.circle.fill").font(.system(size: 12))
              .foregroundStyle(DesignStyle.gitSecondary)
          } else {
            ProgressView().controlSize(.mini).accessibilityHidden(true)
          }
        }.frame(width: DesignStyle.sidebarStatusWidth, height: DesignStyle.workspaceRowHeight)
      }
      .fixedSize().contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!canCancel)
    .onHover { hovered = $0 }
    .help(action)
    .accessibilityLabel(action)
    .accessibilityValue([phase, count].compactMap { $0 }.joined(separator: " "))
  }
}
