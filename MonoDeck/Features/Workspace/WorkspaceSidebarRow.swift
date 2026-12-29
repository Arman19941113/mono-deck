import MonoDeckCore
import SwiftUI

struct WorkspaceSidebarRow: View {
  var workspace: WorkspaceModel
  var management: ManagementModel
  var preferences: AppPreferences
  let terminal: TerminalModel
  let resource: Resource
  let title: String
  let selected: Bool
  var sidebarFocused: FocusState<Bool>.Binding
  let terminalSessions: [TerminalModel.Session]
  @State private var hovered = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let rowHeight = DesignStyle.workspaceRowHeight
  private let statusWidth = DesignStyle.sidebarStatusWidth

  var body: some View {
    let ready = workspace.details.sidebarIndicatorsReady
    let state = workspace.state(for: resource)
    let expanded = resource.kind == .group && workspace.expandedGroups.contains(title)
    let unavailable = state?.available == false
    let update = management.sidebarUpdate(for: .init(row: resource))
    let refreshing =
      update == nil && !unavailable && workspace.details.refreshingSidebarAfterUpdate(for: resource)
    let showsCount = (update?.total ?? 0) > 1
    let comparisons = ready && update == nil ? workspace.details.behindStatuses(for: resource) : []
    let behind =
      comparisons.isEmpty
      ? nil
      : comparisons.map {
        preferences.text.string(.uiBaseHasNewCommits($0.base, $0.count))
      }.joined(separator: "\n")
    let disclosure =
      resource.kind == .group
      ? preferences.text.string(expanded ? .uiExpanded : .uiCollapsed) : nil
    let inlineUpdate = showsCount ? nil : update
    let hasBranchStatus = behind != nil || inlineUpdate != nil || refreshing
    let statusSpacing: CGFloat = hasBranchStatus ? 16 : statusWidth
    let showDots = update == nil && !refreshing
    let terminalSession = showDots ? terminalSessions.first : nil
    let dirty = showDots && ready && !unavailable && state?.dirty == true
    let hasStatus = (unavailable && update == nil) || hasBranchStatus
    HStack(spacing: 0) {
      if resource.kind == .group {
        Button {
          workspace.toggleGroup(title)
          sidebarFocused.wrappedValue = true
        } label: {
          DisclosureIcon(expanded: expanded)
        }.accessibilityLabel(preferences.text.disclosureLabel(title, expanded: expanded))
          .padding(.trailing, 6)
      }
      Button {
        workspace.selectSidebarRow(resource)
        sidebarFocused.wrappedValue = true
      } label: {
        HStack(spacing: 6) {
          if resource.kind != .group {
            DisclosureIcon(expanded: false).hidden()
          }
          HStack(spacing: 6) {
            WorkspaceResourceIcon(kind: resource.kind)
            Text(title).font(.system(size: 13, weight: resource.kind.labelWeight)).lineLimit(1)
              .allowsTightening(false).truncationMode(.tail)
              .foregroundStyle(resource.kind == .group ? DesignStyle.workspaceLabel : .primary)
            if !showsCount { Spacer(minLength: terminalSession == nil ? 4 : 0) }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .frame(height: rowHeight)
          .help(workspace.record?.rootURL.appending(path: resource.path).path ?? resource.path)
          HStack(spacing: statusSpacing - statusWidth) {
            if terminalSession != nil {
              Color.clear.frame(width: statusWidth)
            } else if dirty {
              Circle().fill(.tertiary).frame(width: 6, height: 6)
                .frame(width: statusWidth, height: 20)
                .accessibilityLabel(preferences.text.string(.uiWorkingTreeHasChanges))
            }
            if unavailable && update == nil {
              Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                .frame(width: statusWidth)
                .help(
                  state?.reasonMessage.map(preferences.text.message)
                    ?? preferences.text.string(.uiUnavailable)
                ).accessibilityLabel(preferences.text.string(.uiUnavailable))
            } else if let behind {
              DesignIcon(name: "SidebarBehind", size: 11)
                .foregroundStyle(DesignStyle.commitIndicator)
                .frame(width: statusWidth, height: 20).help(behind)
            } else if inlineUpdate != nil || refreshing {
              // Keep the same slot through cancellation and the follow-up comparison.
              Color.clear.frame(width: statusWidth, height: 20)
            }
          }
        }.contentShape(Rectangle())
      }
      .accessibilityLabel(title).accessibilityAddTraits(selected ? [.isSelected] : [])
      .accessibilityValue([disclosure, behind].compactMap { $0 }.joined(separator: ", "))
      .overlay(alignment: .trailing) {
        if let terminalSession {
          terminalButton(for: terminalSession)
            .padding(.trailing, hasStatus ? statusSpacing : 0)
        }
        if let inlineUpdate {
          SidebarUpdateIndicator(
            progress: inlineUpdate, management: management, text: preferences.text)
        } else if refreshing {
          ProgressView().controlSize(.mini)
            .frame(width: statusWidth, height: rowHeight)
            .accessibilityLabel(preferences.text.string(.uiLoadingGitDetails))
            .allowsHitTesting(false)
            .transition(.opacity)
        }
      }
      .animation(
        !reduceMotion && !refreshing && !hasStatus && update == nil
          ? .easeOut(duration: 0.15) : nil,
        value: refreshing)
      if let update, showsCount {
        SidebarUpdateIndicator(progress: update, management: management, text: preferences.text)
      }
    }
    .padding(.leading, resource.groupName == nil ? 0 : DesignStyle.workspaceIndent)
    .frame(height: rowHeight)
    .modifier(SidebarRowBackground(selected: selected, hovered: hovered))
    .onHover { hovered = $0 }
    .id(resource.id)
    .contextMenu { rowActions.labelStyle(.titleAndIcon) }
  }

  @ViewBuilder private var rowActions: some View {
    BranchUpdateMenu(
      workspace: workspace, management: management, text: preferences.text,
      scope: .init(row: resource))
    Divider()
    ResourceActions(
      workspace: workspace, management: management,
      text: preferences.text, resource: resource)
  }

  private func terminalButton(for session: TerminalModel.Session) -> some View {
    let text = preferences.text
    let paths = Set(terminalSessions.map(\.resource.path))
    let expandsGroup = paths.count > 1
    let label =
      expandsGroup
      ? text.string(.terminalExpandGroup(title, text.number(terminalSessions.count)))
      : text.string(.terminalOpen)
    return Button {
      if expandsGroup {
        workspace.expandedGroups.insert(title)
      } else {
        showTerminal(session)
      }
    } label: {
      Circle().fill(DesignStyle.terminalActivity).frame(width: 7, height: 7)
        .frame(width: statusWidth, height: rowHeight).contentShape(Rectangle())
    }
    .help(label)
    .accessibilityLabel(label)
    .accessibilityValue(paths.sorted().joined(separator: "\n"))
  }

  private func showTerminal(_ session: TerminalModel.Session) {
    guard let root = workspace.record?.rootURL, session.isRunning,
      terminal.tab(in: root, for: session.resource)?.contains(session) == true
    else { return }
    session.didFocus()
    workspace.selectTerminal(session.resource)
    session.process.focus()
  }
}
