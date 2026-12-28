import MonoDeckCore
import SwiftUI

struct WorkspaceSidebarRow: View {
  var workspace: WorkspaceModel
  var management: ManagementModel
  var preferences: AppPreferences
  let resource: Resource
  let title: String
  var sidebarFocused: FocusState<Bool>.Binding
  let terminalSessions: [TerminalModel.Session]
  let showTerminal: (TerminalModel.Session) -> Void
  private let rowHeight = DesignStyle.workspaceRowHeight
  private let statusWidth: CGFloat = 24

  var body: some View {
    let ready = workspace.details.sidebarIndicatorsReady
    let state = workspace.state(for: resource)
    let selected = workspace.selection == resource
    let expanded = resource.kind == .group && workspace.expandedGroups.contains(title)
    let unavailable = state?.available == false
    let comparison = ready ? workspace.details.behindStatus(for: resource) : nil
    let behind = comparison.map {
      preferences.text.string(.uiBaseHasNewCommits($0.base, $0.count))
    }
    let disclosure =
      resource.kind == .group
      ? preferences.text.string(expanded ? .uiExpanded : .uiCollapsed) : nil
    let statusSpacing: CGFloat = behind == nil ? statusWidth : 16
    HStack(spacing: 6) {
      if resource.kind == .group {
        Button {
          workspace.toggleGroup(title)
          sidebarFocused.wrappedValue = true
        } label: {
          DisclosureIcon(expanded: expanded)
        }.accessibilityLabel(preferences.text.disclosureLabel(title, expanded: expanded))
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
            Spacer(minLength: terminalSessions.isEmpty ? 4 : 0)
          }
          .frame(height: rowHeight)
          .help(workspace.record?.rootURL.appending(path: resource.path).path ?? resource.path)
          HStack(spacing: statusSpacing - statusWidth) {
            if !terminalSessions.isEmpty {
              Color.clear.frame(width: statusWidth)
            } else if ready && !unavailable && state?.dirty == true {
              Circle().fill(.tertiary).frame(width: 7, height: 7)
                .frame(width: statusWidth, height: 20)
                .accessibilityLabel(preferences.text.string(.uiWorkingTreeHasChanges))
            }
            if unavailable {
              Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
                .frame(width: statusWidth)
                .help(
                  state?.reasonMessage.map(preferences.text.message)
                    ?? preferences.text.string(.uiUnavailable)
                ).accessibilityLabel(preferences.text.string(.uiUnavailable))
            } else if let behind {
              Image(systemName: "arrow.down").font(.system(size: 11, weight: .bold))
                .foregroundStyle(DesignStyle.branchBehindTint)
                .frame(width: statusWidth, height: 20).help(behind)
            }
          }
        }.contentShape(Rectangle())
      }
      .accessibilityLabel(title).accessibilityAddTraits(selected ? [.isSelected] : [])
      .accessibilityValue([disclosure, behind].compactMap { $0 }.joined(separator: ", "))
      .overlay(alignment: .trailing) {
        if let session = terminalSessions.first {
          terminalButton(for: session)
            .padding(.trailing, unavailable || behind != nil ? statusSpacing : 0)
        }
      }
    }
    .padding(.leading, resource.groupName == nil ? 0 : DesignStyle.workspaceIndent)
    .frame(height: rowHeight)
    .modifier(SidebarRowBackground(selected: selected))
    .id(resource.id)
    .contextMenu {
      ResourceActions(
        workspace: workspace, management: management,
        text: preferences.text, resource: resource)
    }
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
}
