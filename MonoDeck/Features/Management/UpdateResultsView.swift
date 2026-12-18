import MonoDeckCore
import SwiftUI

struct UpdateResultsView: View {
  let text: InterfaceText
  let items: [ItemResult]
  let workspace: String?
  let command: BranchUpdateCommand

  var body: some View {
    DialogResourceTable(
      rows: displayRows(),
      targetHeading: text.string(
        command.targetsWorktrees ? .uiWorktreeUpdateTarget : .uiRepository),
      statusHeading: text.string(.uiResult),
      statusWidth: 226
    ) { row in
      let resource = row.resource
      let title =
        resource.repositoryID ?? resource.groupName ?? (resource.path as NSString).lastPathComponent
      DialogResourceLabel(resource: resource, title: title, isHeader: resource.kind == .group)
        .padding(.leading, resource.kind == .member ? 16 : 0)
        .help(fullPath(for: resource))
    } status: { row in
      if let item = row.item {
        UpdateResultButton(
          text: text, item: item, fullPath: fullPath(for: row.resource), command: command)
      }
    }
  }

  private func fullPath(for resource: Resource) -> String {
    workspace.map { URL(fileURLWithPath: $0).appending(path: resource.path).path } ?? resource.path
  }

  private func displayRows() -> [Row] {
    var shownGroups = Set(
      items.compactMap { item -> String? in
        if case .group(let name) = item.resource { return name }
        return nil
      })
    var rows: [Row] = []
    for item in items {
      if command.targetsWorktrees, case .member(let groupName, _) = item.resource,
        shownGroups.insert(groupName).inserted
      {
        rows.append(Row(resource: .group(groupName), item: nil))
      }
      rows.append(Row(resource: item.resource, item: item))
    }
    return rows
  }

  private struct Row: Identifiable {
    let resource: Resource
    let item: ItemResult?
    var id: String { resource.id }
  }
}

private struct UpdateResultButton: View {
  var text: InterfaceText
  var item: ItemResult
  var fullPath: String
  var command: BranchUpdateCommand
  @State private var showingDetails = false

  var body: some View {
    let icon: (symbol: String, color: Color) =
      switch item.status {
      case .failed: ("exclamationmark.circle", .red)
      case .skipped where item.reasonCode == "not-processed": ("info.circle", .secondary)
      case .skipped: ("exclamationmark.circle", .orange)
      case .cancelled: ("stop.circle", .secondary)
      default: ("checkmark.circle", .green)
      }
    return Button {
      showingDetails.toggle()
    } label: {
      InlineStatusLabel(title: text.updateStatus(item), symbol: icon.symbol, iconColor: icon.color)
        .padding(.horizontal, 6).frame(minHeight: 26)
        .contentShape(Rectangle())
    }
    .buttonStyle(
      HoverPlainButtonStyle(shape: RoundedRectangle(cornerRadius: 6), hoverForeground: .primary)
    )
    .background(showingDetails ? DesignStyle.field : .clear, in: RoundedRectangle(cornerRadius: 6))
    .textSelection(.disabled)
    .help(text.string(.uiViewDetails))
    .accessibilityIdentifier("\(updateID)-status-\(item.resource.id)")
    .accessibilityValue(text.string(showingDetails ? .uiExpanded : .uiCollapsed))
    .accessibilityHint(text.string(.uiViewDetails))
    .detailsPopover(isPresented: $showingDetails) {
      UpdateResultPopover(text: text, item: item, fullPath: fullPath, command: command)
        .accessibilityIdentifier("\(updateID)-details-\(item.resource.id)")
    }
  }

  private var updateID: String { command.rawValue.replacingOccurrences(of: ".", with: "-") }
}

struct UpdateResultPopover: View {
  var text: InterfaceText
  var item: ItemResult
  var fullPath: String
  var command: BranchUpdateCommand

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if let skip = text.updateSkip(item) {
          VStack(alignment: .leading, spacing: 5) {
            Text(text.string(skip.detail)).fontWeight(.semibold)
            Text(text.string(skip.advice))
          }.font(DialogTypography.body)
          DisclosureGroup(text.string(.uiDetails)) {
            details.padding(.top, 6)
          }
        } else {
          details
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
    }.frame(maxHeight: 300)
      .font(DialogTypography.auxiliary).padding(16).frame(width: 420)
      .textSelection(.enabled)
  }

  private var details: some View {
    let message = text.resultMessage(item, overallMessage: nil).map(Git.sanitize)
    return VStack(alignment: .leading, spacing: 10) {
      if let message { Text(message).font(DialogTypography.body) }
      branchDetails
      Text(fullPath).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
      if !item.effects.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(item.effects.enumerated()), id: \.offset) { _, effect in
            VStack(alignment: .leading, spacing: 4) {
              HStack(alignment: .firstTextBaseline) {
                Text(text.statusText(effect.action))
                Spacer()
                Text(text.statusText(effect.state)).foregroundStyle(DesignStyle.secondary)
              }
              if effect.target != item.resource.path, effect.target != fullPath {
                Text(effect.target).font(DialogTypography.path).foregroundStyle(
                  DesignStyle.secondary)
              }
            }
          }
        }
      }
      if let head = item.data?["actual-head"] {
        Text(verbatim: "HEAD: \(head)").font(DialogTypography.path)
      }
      if let workingTree = item.data?["working-tree"] {
        let status = text.string(workingTree == "clean" ? .uiClean : .uiDirty)
        Text(text.string(.uiWorkingTree2(status)))
      }
      if let diagnostic = diagnostic(for: message) {
        Divider()
        Text(diagnostic).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private var branchDetails: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
      if let branch = item.data?[command.targetsWorktrees ? "branch" : "current-branch"] {
        branchRow(.uiCurrentBranch, branch)
      }
      if let base = item.data?["base"] {
        let transition = item.data?["previous-base"].map { "\($0) → \(base)" } ?? base
        branchRow(
          command == .followRemoteBranch ? .uiRemoteBranch : .uiRemoteDefaultBranch, transition)
      }
      if case .worktreeRebaseNeedsForcePush(let branch) = item.userMessage {
        branchRow(.uiRemoteBranch, branch)
      }
    }
  }

  private func branchRow(_ label: LocalizedStringResource, _ value: String) -> some View {
    GridRow(alignment: .firstTextBaseline) {
      Text(text.string(label)).foregroundStyle(DesignStyle.secondary).fixedSize()
      Text(verbatim: value).font(DialogTypography.path)
    }
  }

  private func diagnostic(for message: String?) -> String? {
    guard let raw = item.message else { return nil }
    // Avoid repeating a translated skip reason in English. Keep any extra Git output.
    if text.updateSkip(item) != nil, let issue = item.userMessage, raw == issue.englishDescription {
      guard case .diagnostic = issue else { return nil }
    }
    let sanitized = Git.sanitize(raw)
    return sanitized.isEmpty || sanitized == message ? nil : sanitized
  }
}
