import MonoDeckCore
import SwiftUI

struct UpdateResultsView: View {
  let text: InterfaceText
  let items: [ItemResult]
  let workspace: String?
  let command: String
  let targetHeading: String

  var body: some View {
    DialogResourceTable(
      rows: displayRows(),
      targetHeading: targetHeading,
      statusHeading: text.string(.uiResult),
      statusWidth: 226
    ) { row in
      let resource = row.resource
      DialogResourceLabel(
        resource: resource, title: resource.updateTitle(text), isHeader: resource.kind == .group
      )
      .help(fullPath(for: resource))
    } status: { row in
      if let item = row.item {
        UpdateResultButton(
          text: text, item: item, fullPath: fullPath(for: row.resource), command: command)
      }
    }
  }

  private func fullPath(for resource: Resource) -> String {
    if resource.kind == .workspace, let workspace { return workspace }
    return workspace.map { URL(fileURLWithPath: $0).appending(path: resource.path).path }
      ?? resource.path
  }

  private func displayRows() -> [Row] {
    var shownGroups = Set(
      items.compactMap { item -> String? in
        if case .group(let name) = item.resource { return name }
        return nil
      })
    var rows: [Row] = []
    for item in items {
      if case .member(let groupName, _) = item.resource,
        shownGroups.insert(groupName).inserted
      {
        rows.append(Row(id: rows.count, resource: .group(groupName), item: nil))
      }
      rows.append(Row(id: rows.count, resource: item.resource, item: item))
    }
    return rows
  }

  private struct Row: Identifiable {
    let id: Int
    let resource: Resource
    let item: ItemResult?
  }
}

extension Resource {
  fileprivate func updateTitle(_ text: InterfaceText) -> String {
    if kind == .workspace { return text.string(.uiWorkspace) }
    return repositoryID ?? groupName ?? (path as NSString).lastPathComponent
  }
}

private struct UpdateResultButton: View {
  var text: InterfaceText
  var item: ItemResult
  var fullPath: String
  var command: String
  @State private var showingDetails = false

  var body: some View {
    let branchUpdate = BranchUpdateCommand(rawValue: command)
    let title = branchUpdate == nil ? text.batchStatus(item) : text.updateStatus(item)
    let icon: (symbol: String, color: Color) =
      switch item.status {
      case .failed: (branchUpdate == nil ? "xmark.circle" : "exclamationmark.circle", .red)
      case .skipped where item.reasonCode == "not-processed": ("info.circle", .secondary)
      case .skipped, .partialSuccess, .confirmationRequired: ("exclamationmark.circle", .orange)
      case .success where item.hasWarning: ("exclamationmark.circle", .orange)
      case .cancelled: ("stop.circle", .secondary)
      case .success: ("checkmark.circle", .green)
      }
    return Button {
      showingDetails.toggle()
    } label: {
      InlineStatusLabel(title: title, symbol: icon.symbol, iconColor: icon.color)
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
      UpdateResultPopover(text: text, item: item, fullPath: fullPath, command: branchUpdate)
        .accessibilityIdentifier("\(updateID)-details-\(item.resource.id)")
    }
  }

  private var updateID: String { command.replacingOccurrences(of: ".", with: "-") }
}

struct UpdateResultPopover: View {
  var text: InterfaceText
  var item: ItemResult
  var fullPath: String
  var command: BranchUpdateCommand?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if command != nil, let skip = text.updateSkip(item) {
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
    return VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          WorkspaceResourceIcon(kind: item.resource.kind)
          Text(item.resource.updateTitle(text)).font(DialogTypography.body.weight(.medium))
            .accessibilityAddTraits(.isHeader)
        }
        Text(fullPath).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
      }
      if let message { Text(message).font(DialogTypography.body) }
      updateFields
      if let trash = item.trashPath {
        Text(text.string(.uiTrash2(trash))).font(DialogTypography.path)
      }
      if let diagnostic = diagnostic(for: message) {
        Divider()
        Text(diagnostic).font(DialogTypography.path).foregroundStyle(DesignStyle.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var updateFields: some View {
    let branch = item.data?[command?.targetsWorktrees == true ? "branch" : "current-branch"]
    let base = item.data?["base"]
    let head = item.data?["actual-head"]
    let workingTree = item.data?["working-tree"]
    let hasBranches = branch != nil || base != nil || remoteBranch != nil
    let hasResults = !item.effects.isEmpty || head != nil || workingTree != nil
    if hasBranches || hasResults {
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
        if let branch {
          valueRow(text.string(.uiCurrentBranch), branch)
        }
        if let base {
          let transition = item.data?["previous-base"].map { "\($0) → \(base)" } ?? base
          valueRow(
            text.string(command == .followRemoteBranch ? .uiRemoteBranch : .uiRemoteDefaultBranch),
            transition)
        }
        if let remoteBranch {
          valueRow(text.string(.uiRemoteBranch), remoteBranch)
        }
        if hasBranches && hasResults {
          Divider().padding(.vertical, 6).gridCellUnsizedAxes(.horizontal)
        }
        ForEach(Array(item.effects.enumerated()), id: \.offset) { _, effect in
          detailRow(text.statusText(effect.action)) {
            VStack(alignment: .leading, spacing: 4) {
              effectStatus(effect.state)
              if effect.target != item.resource.path, effect.target != fullPath,
                effect.target != base, effect.target != remoteBranch
              {
                Text(effect.target).font(DialogTypography.path).foregroundStyle(
                  DesignStyle.secondary)
              }
            }
          }
        }
        if let head { valueRow("HEAD", head) }
        if let workingTree {
          detailRow(text.string(.uiWorkingTree)) {
            WorkingTreeStatus(text: text, status: workingTree == "clean" ? .clean : .dirty)
          }
        }
      }
    }
  }

  private var remoteBranch: String? {
    guard case .worktreeRebaseNeedsForcePush(let branch) = item.userMessage else { return nil }
    return branch
  }

  private func valueRow(_ label: String, _ value: String) -> some View {
    detailRow(label) { Text(verbatim: value).font(DialogTypography.path) }
  }

  private func detailRow(_ label: String, @ViewBuilder value: () -> some View) -> some View {
    GridRow(alignment: .firstTextBaseline) {
      Text(label).foregroundStyle(DesignStyle.secondary).fixedSize()
      value().frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder private func effectStatus(_ state: String) -> some View {
    let title = text.statusText(state)
    switch state {
    case "applied":
      InlineStatusLabel(title: title, symbol: "checkmark.circle", iconColor: .green)
    case "paused":
      InlineStatusLabel(title: title, symbol: "pause.circle", iconColor: .orange)
    default:
      InlineStatusLabel(title: title, symbol: "info.circle", iconColor: .secondary)
    }
  }

  private func diagnostic(for message: String?) -> String? {
    guard let raw = item.message else { return nil }
    // A translated message can also arrive as English text. Keep separate Git diagnostics.
    if let issue = item.userMessage, raw == issue.englishDescription,
      (command != nil && text.updateSkip(item) != nil)
        || raw == InterfaceText(locale: .english).message(issue)
    {
      guard case .diagnostic = issue else { return nil }
    }
    let sanitized = Git.sanitize(raw)
    return sanitized.isEmpty || sanitized == message ? nil : sanitized
  }
}
