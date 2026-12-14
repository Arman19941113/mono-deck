import MonoDeckCore
import SwiftUI

struct WorkspaceSidebarRow: View {
  var workspace: WorkspaceModel
  var management: ManagementModel
  var operations: OperationLifecycle
  var preferences: AppPreferences
  let resource: Resource
  let title: String
  var sidebarFocused: FocusState<Bool>.Binding
  let terminalSessions: [TerminalModel.Session]
  let showTerminal: (TerminalModel.Session) -> Void

  var body: some View {
    let state = workspace.state(for: resource)
    let selected = workspace.selection == resource
    let expanded = resource.kind == .group && workspace.expandedGroups.contains(title)
    let hasStatus = state?.available == false || state?.dirty == true
    HStack(spacing: 6) {
      if resource.kind == .group {
        Button {
          workspace.toggleGroup(title)
          sidebarFocused.wrappedValue = true
        } label: {
          DisclosureIcon(expanded: expanded)
        }.accessibilityLabel(preferences.text.string(.uiExpandOrCollapse) + " " + title)
      }
      Button {
        workspace.selectSidebarRow(resource)
        sidebarFocused.wrappedValue = true
      } label: {
        HStack(spacing: 6) {
          HStack(spacing: 6) {
            WorkspaceResourceIcon(kind: resource.kind)
            Text(title).font(
              .system(size: 13, weight: resource.kind == .group ? .medium : .regular)
            )
            .lineLimit(1)
            Spacer(minLength: terminalSessions.isEmpty ? 4 : 0)
          }
          .frame(height: 28)
          .help(workspace.record?.rootURL.appending(path: resource.path).path ?? resource.path)
          .padding(.trailing, terminalSessions.isEmpty ? 0 : 24)
          if state?.available == false {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary).frame(width: 24)
              .help(
                state?.reasonMessage.map(preferences.text.message)
                  ?? preferences.text.string(.uiUnavailable)
              ).accessibilityLabel(preferences.text.string(.uiUnavailable))
          } else if state?.dirty == true {
            Circle().fill(.tertiary).frame(width: 7, height: 7).frame(width: 24, height: 20)
              .accessibilityLabel(preferences.text.string(.uiWorkingTreeHasChanges))
          }
        }.contentShape(Rectangle())
      }
      .accessibilityLabel(title).accessibilityAddTraits(selected ? [.isSelected] : [])
      .accessibilityValue(
        resource.kind == .group
          ? (expanded
            ? preferences.text.string(.uiExpanded) : preferences.text.string(.uiCollapsed)) : ""
      )
      .overlay(alignment: .trailing) {
        if let session = terminalSessions.first {
          terminalButton(for: session).padding(.trailing, hasStatus ? 24 : 0)
        }
      }
    }
    .padding(.leading, resource.kind == .member ? 32 : 16)
    .frame(height: 28)
    .modifier(SidebarRowBackground(selected: selected))
    .id(resource.id)
    .contextMenu {
      ResourceActions(
        workspace: workspace, management: management, operations: operations,
        text: preferences.text, resource: resource)
    }
  }

  private func terminalButton(for session: TerminalModel.Session) -> some View {
    let text = preferences.text
    let expandsGroup = terminalSessions.count > 1
    let label =
      expandsGroup
      ? text.string(.terminalExpandGroup) + " (\(text.number(terminalSessions.count)))"
      : text.string(.terminalOpen)
    return Button {
      if expandsGroup {
        workspace.expandedGroups.insert(title)
      } else {
        showTerminal(session)
      }
    } label: {
      Image(systemName: "waveform.path.ecg")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(DesignStyle.terminalActivity)
        .frame(width: 24, height: 24).contentShape(Rectangle())
    }
    .accessibilityLabel(label)
    .accessibilityValue(terminalSessions.map(\.resource.path).sorted().joined(separator: "\n"))
  }
}
