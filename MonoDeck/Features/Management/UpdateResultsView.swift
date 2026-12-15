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
      statusWidth: items.contains { $0.reasonCode == "rebase-conflict" } ? 226 : 156
    ) { row in
      let resource = row.resource
      let title =
        resource.repositoryID ?? resource.groupName ?? (resource.path as NSString).lastPathComponent
      DialogResourceLabel(resource: resource, title: title, isHeader: resource.kind == .group)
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
      case .skipped: ("info.circle", .secondary)
      case .cancelled: ("stop.circle", .secondary)
      default: ("checkmark.circle", .green)
      }
    return Button {
      showingDetails.toggle()
    } label: {
      InlineStatusLabel(title: text.resultStatus(item), symbol: icon.symbol, iconColor: icon.color)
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
      UpdateResultPopover(
        text: text, item: item, fullPath: fullPath,
        updateID: updateID, branchDetails: branchDetails)
    }
  }

  private var branchDetails: String? {
    let branch: String
    if command.targetsWorktrees {
      branch = item.data?["branch"] ?? "—"
    } else {
      guard item.data?["branch"] != nil || item.data?["base"] != nil else { return nil }
      branch = item.data?["current-branch"] ?? "—"
    }
    let base = item.data?["base"] ?? "—"
    let source = text.string(
      command == .followRemoteBranch ? .uiRemoteBranch : .uiRemoteDefaultBranch)
    let transition = item.data?["previous-base"].map { "\($0) → \(base)" } ?? base
    return "\(text.string(.uiHeadBranch)) \(branch)\n\(source) \(transition)"
  }
  private var updateID: String { command.rawValue.replacingOccurrences(of: ".", with: "-") }
}

struct UpdateResultPopover: View {
  var text: InterfaceText
  var item: ItemResult
  var fullPath: String
  var updateID: String
  var branchDetails: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      details
    }
    .font(DialogTypography.auxiliary).padding(16).frame(width: 420)
    .textSelection(.enabled)
    .accessibilityIdentifier("\(updateID)-details-\(item.resource.id)")
  }

  private var details: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if let message { Text(message).font(DialogTypography.body) }
        Text(fullPath).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
        if let branchDetails { Text(branchDetails).font(DialogTypography.path) }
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
        if let diagnostic {
          Divider()
          Text(diagnostic).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
    }.frame(maxHeight: 300)
  }

  private var message: String? {
    text.resultMessage(item, overallMessage: nil).map { Git.sanitize($0) }
  }
  private var diagnostic: String? {
    guard let raw = item.message else { return nil }
    let sanitized = Git.sanitize(raw)
    return sanitized.isEmpty || sanitized == message ? nil : sanitized
  }
}
