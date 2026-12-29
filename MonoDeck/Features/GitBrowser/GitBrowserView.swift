import AppKit
import MonoDeckCore
import SwiftUI

struct GitBrowserView<TerminalContent: View>: View {
  let workspace: WorkspaceModel
  let management: ManagementModel
  let terminal: TerminalModel
  var preferences: AppPreferences
  var tools: [ExternalTool]
  var preferredToolIDs: [String: String]
  var openTool: (ExternalTool) -> Void
  @ViewBuilder var terminalContent: (Resource, UUID) -> TerminalContent
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private let tabIndicatorInset: CGFloat = 10
  private let branchRowHeight: CGFloat = 24
  private let branchSpacing: CGFloat = 2
  private var selectedTab: GitBrowserTab { workspace.details.selectedTab }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      summary.textSelection(.enabled)
      ToolBarView(
        tools: tools, preferredToolIDs: preferredToolIDs, text: preferences.text, open: openTool
      )
      .textSelection(.disabled)
      detailPanel
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .padding(.top, 12)
    .padding([.horizontal, .bottom], 16)
  }

  private var detailPanel: some View {
    VStack(spacing: 0) {
      tabBar
      if let resource = workspace.selection {
        // A retiring panel must not attach the new selection's terminal view.
        let context = workspace.contextID
        GitBrowserPanelContent(workspace: workspace, preferences: preferences) {
          terminalContent(resource, context)
        }
        .id(context).id(resource)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .detailCard()
    .padding(.leading, -tabIndicatorInset)
  }

  private var tabBar: some View {
    HStack(spacing: 8) {
      ForEach(GitBrowserTab.allCases, id: \.self) { tab in
        let selected = selectedTab == tab
        let title = preferences.text.string(tab.title)
        let count = tabCount(tab)
        Button {
          workspace.details.selectTab(tab)
        } label: {
          HStack(spacing: 6) {
            Text(title).font(.system(size: 12, weight: .medium))
            if let count, count > 0 { countBadge(count) }
          }
          .padding(.horizontal, 12)
          .frame(height: 26)
          .contentShape(Rectangle())
          .overlay(alignment: .bottom) {
            if selected {
              Capsule().fill(Color.primary.opacity(0.7))
                .frame(height: 2)
                .padding(.horizontal, tabIndicatorInset)
            }
          }
        }
        .buttonStyle(GitBrowserTabButtonStyle(isSelected: selected))
        .accessibilityLabel(title)
        .accessibilityValue(count.map(preferences.text.number) ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(alignment: .bottom) {
      Rectangle().fill(DesignStyle.border).frame(height: 1)
        .padding(.leading, tabIndicatorInset)
    }
  }

  private func tabCount(_ tab: GitBrowserTab) -> Int? {
    switch tab {
    case .changes: workspace.detail.changesPanel(loading: workspace.detailLoading).count
    case .commits: workspace.detail.commitsPanel(loading: workspace.detailLoading).count
    case .terminal:
      if let root = workspace.record?.rootURL, let resource = workspace.selection {
        terminal.tab(in: root, for: resource)?.activePaneCount
      } else {
        nil
      }
    }
  }

  private func countBadge(_ count: Int) -> some View {
    Text(verbatim: count > 99 ? "99+" : String(count))
      .font(.system(size: 11, weight: .medium)).monospacedDigit()
      .foregroundStyle(DesignStyle.gitSecondary)
      .help(preferences.text.number(count))
      .frame(width: 24, height: 16)
      .background(DesignStyle.field, in: Capsule())
  }

  private var summary: some View {
    HStack(spacing: 6) {
      if let summary = workspace.detail.summary {
        branchSummary(summary)
      } else if let error = workspace.detail.summaryError {
        IssueDescriptionView(
          message: preferences.text.message(error), details: error.message, text: preferences.text
        ).foregroundStyle(.secondary)
      } else {
        Color.clear.frame(height: 22).accessibilityElement()
          .accessibilityLabel(preferences.text.string(.uiLoadingSummary))
      }
      if workspace.details.manualRefreshLoading {
        ProgressView().controlSize(.mini)
          .accessibilityLabel(preferences.text.string(.uiLoadingGitDetails))
      }
      Spacer(minLength: 0)
    }
  }

  private func branchSummary(_ summary: GitSummary) -> some View {
    let detail = workspace.detail
    let remote =
      detail.remoteBehindCommits?.isEmpty == false && summary.remote != summary.base
      ? summary.remote : nil
    let refreshing = workspace.details.refreshingUpdateSource != nil
    let animate = !reduceMotion && !refreshing
    return VStack(alignment: .leading, spacing: branchSpacing) {
      branchRow(
        summary, command: .fromDefaultBranch, base: summary.base, oid: summary.baseOID,
        commits: detail.behindCommits, error: detail.behindCommitsError)
      if let remote {
        branchRow(
          summary, command: .fromMatchingRemoteBranch, base: remote, oid: summary.remoteOID,
          commits: detail.remoteBehindCommits, error: detail.remoteBehindCommitsError
        )
        .transition(.opacity)
      }
    }
    .animation(animate ? .easeOut(duration: 0.15) : nil, value: refreshing)
    .frame(
      height: remote == nil ? branchRowHeight : 2 * branchRowHeight + branchSpacing,
      alignment: .topLeading
    )
    .animation(animate ? .easeInOut(duration: 0.18) : nil, value: refreshing)
    .id(workspace.selection)
  }

  private func branchRow(
    _ summary: GitSummary, command: BranchUpdateCommand, base: String?, oid: String?,
    commits: [GitCommit]?, error: MonoDeckError?
  ) -> some View {
    let text = preferences.text
    let head =
      summary.detachedHeadShortOID.map { text.string(.uiDetachedHeadAt($0)) } ?? summary.head
    return HStack(spacing: 6) {
      DesignIcon(name: "BaseBranch", size: 13).frame(width: 16, height: 16)
        .foregroundStyle(DesignStyle.gitSecondary)
      Text(verbatim: head).fontWeight(.medium).foregroundStyle(DesignStyle.workspaceLabel)
        .truncationMode(.middle).help(head)
        .accessibilityElement()
        .accessibilityLabel(text.string(.uiHeadBranch)).accessibilityValue(head)
      if summary.hasRemotes {
        let name = base ?? text.string(.uiUnavailable)
        Image(systemName: "arrow.left").font(.caption.weight(.medium))
          .foregroundStyle(.secondary).accessibilityHidden(true)
        Text(verbatim: name).font(.system(size: 12)).foregroundStyle(DesignStyle.gitSecondary)
          .truncationMode(.middle).accessibilityElement()
          .help(base ?? text.baseBranchHelp(summary))
          .accessibilityLabel(text.string(.uiBaseBranch)).accessibilityValue(name)
      }
      if let commits, !commits.isEmpty, let base {
        HStack(spacing: 6) {
          BehindCommitsButton(base: base, commits: commits, text: text)
            .id(
              "\(workspace.contextID)|\(workspace.selection?.id ?? "")|\(summary.headOID)|\(base)|\(oid ?? "")"
            )
          if let resource = workspace.selection {
            updateButton(command, resource: resource, summary: summary, base: base)
          }
        }
        .transition(.opacity)
      }
      if let error {
        let hint = text.message(error)
        if commits?.isEmpty == false {
          Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            .help(hint).accessibilityLabel(hint)
        } else {
          Rectangle().fill(DesignStyle.border).frame(width: 1, height: 14)
          Text(text.string(.uiBranchComparisonUnavailable)).foregroundStyle(DesignStyle.secondary)
            .help(hint)
        }
      }
    }.font(.body).lineLimit(1).frame(height: branchRowHeight)
      .accessibilityElement(children: .contain)
  }

  private func updateButton(
    _ command: BranchUpdateCommand, resource: Resource, summary: GitSummary, base: String
  ) -> some View {
    let target = BranchUpdateTarget(.single(resource), in: workspace, displayed: summary)
    let updating = management.isUpdating(resource, from: base, summary: summary)
    let detached = summary.detachedHeadShortOID != nil
    let disabled = updating || detached || !workspace.canManage
    let dimmed = !updating && (detached || (!workspace.canManage && !management.hasBranchUpdate))
    let title = preferences.text.string(
      updating ? .uiUpdatingFromBranch(base) : .uiUpdateFromBranch(base))
    return Button {
      guard workspace.selection == resource else { return }
      management.updateBranches(command, target: target)
    } label: {
      if updating {
        ProgressView().controlSize(.mini).frame(width: 14, height: 14)
      } else {
        Image(command.icon).resizable().scaledToFit().frame(width: 14, height: 14)
      }
    }
    .buttonStyle(BranchUpdateButtonStyle(dimmed: dimmed)).fixedSize().textSelection(.disabled)
    .disabled(disabled)
    .help(title)
    .accessibilityLabel(title)
  }
}

private struct BranchUpdateButtonStyle: ButtonStyle {
  let dimmed: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label.modifier(UpdateBackground(pressed: configuration.isPressed, dimmed: dimmed))
  }

  private struct UpdateBackground: ViewModifier {
    let pressed: Bool
    let dimmed: Bool
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func body(content: Content) -> some View {
      let opacity = pressed ? 0.15 : (enabled && hovered ? 0.10 : 0.05)
      content
        .foregroundStyle(Color.primary.opacity(0.8))
        .frame(width: 20, height: 20)
        .background(Color.primary.opacity(opacity), in: RoundedRectangle(cornerRadius: 5))
        .frame(width: 24, height: 24).contentShape(Rectangle())
        .onHover { hovered = $0 }
        .opacity(dimmed ? 0.4 : 1)
    }
  }
}

private struct GitBrowserTabButtonStyle: ButtonStyle {
  let isSelected: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label.modifier(TabForeground(isSelected: isSelected))
  }

  private struct TabForeground: ViewModifier {
    let isSelected: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
      content.foregroundStyle(isSelected || hovered ? .primary : DesignStyle.gitSecondary)
        .onHover { hovered = $0 }
    }
  }
}

extension GitBrowserTab {
  fileprivate var title: LocalizedStringResource {
    switch self {
    case .changes: .uiChanges
    case .commits: .uiCommits
    case .terminal: .uiTerminal
    }
  }
}

private struct GitBrowserPanelContent<TerminalContent: View>: View {
  let workspace: WorkspaceModel
  let preferences: AppPreferences
  @ViewBuilder var terminalContent: () -> TerminalContent
  private let rowHeight = DesignStyle.workspaceRowHeight
  private let preRenderLimit = 250
  private let batchSize = 8
  @State private var preparedRows = 24
  @State private var topChangePath: String?
  @State private var topCommitID: String?
  private var text: InterfaceText { preferences.text }
  private var presentation: GitBrowserPresentation { workspace.details.presentationCache }

  var body: some View {
    switch workspace.details.selectedTab {
    case .changes: changes.textSelection(.enabled)
    case .commits: commits.textSelection(.enabled)
    case .terminal: terminalContent()
    }
  }

  @ViewBuilder private var changes: some View {
    switch workspace.detail.changesPanel(loading: workspace.detailLoading) {
    case .loading:
      ProgressView().controlSize(.small).accessibilityLabel(text.string(.uiLoadingLocalChanges))
    case .unavailable(let error):
      readFailure(title: .uiChangesUnavailable, error: error)
    case .empty:
      GitBrowserEmptyState(title: text.string(.uiNoLocalChanges), icon: "EmptyChanges")
    case .rows(let changes):
      changeList(changes)
    }
  }

  @ViewBuilder private var commits: some View {
    switch workspace.detail.commitsPanel(loading: workspace.detailLoading) {
    case .loading:
      ProgressView().controlSize(.small).accessibilityLabel(text.string(.uiLoadingUniqueCommits))
    case .unavailable(let error):
      readFailure(title: .uiCommitsUnavailable, error: error)
    case .baseUnavailable(let summary):
      GitBrowserStatus(
        title: text.string(.uiBaseBranchUnavailable), symbol: "arrow.triangle.branch",
        description: text.string(.uiBaseBranchUnavailableDescription)
      ).help(text.baseBranchHelp(summary))
    case .empty(let base):
      GitBrowserEmptyState(
        title: text.string(base.map { .uiNoCommitsAheadOf($0) } ?? .uiNoUniqueCommits),
        icon: "EmptyCommits")
    case .rows(let commits):
      commitList(commits)
    }
  }

  private func readFailure(title: LocalizedStringResource, error: MonoDeckError?) -> some View {
    GitBrowserReadFailure(
      title: text.string(title), error: error, text: text, retryDisabled: workspace.detailLoading,
      retry: { workspace.refreshDetail(trigger: .retry) })
  }

  private func changeList(_ changes: [FileChange]) -> some View {
    let rows = presentation.changeRows(changes, collapsed: workspace.details.collapsedPaths)
    let verticalPadding: CGFloat = 8
    let preparing = rows.count <= preRenderLimit && preparedRows < rows.count
    return ScrollViewReader { proxy in
      ScrollView {
        changeStack(rows)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.leading, 6)
          .padding(.trailing, 12)
          .padding(.vertical, verticalPadding)
      }
      // Keep up with a tall window or a jump ahead of the next batch.
      .onScrollGeometryChange(for: Int.self) { geometry in
        preparing ? Int(ceil(geometry.visibleRect.maxY / rowHeight)) : 0
      } action: { _, end in
        if end > preparedRows {
          preparedRows = min(rows.count, end + batchSize)
        }
      }
      // Record the top row without feeding a scroll position binding back into the list.
      .onScrollGeometryChange(for: String?.self) { geometry in
        let offset = geometry.contentOffset.y - verticalPadding
        let index = Int((offset / rowHeight).rounded())
        guard index > 0, rows.indices.contains(index) else { return nil }
        return rows[index].id
      } action: { previous, path in
        // The initial layout must not overwrite the path saved before switching tabs.
        if previous != path { topChangePath = path }
      }
      .task {
        guard let topChangePath else { return }
        if preparing { preparedRows = rows.count }
        // The first LazyVStack layout can reset a scroll request made during onAppear.
        await Task.yield()
        guard !Task.isCancelled else { return }
        proxy.scrollTo(topChangePath, anchor: .top)
      }
    }
  }

  @ViewBuilder private func changeStack(_ rows: [ChangeNode.Row]) -> some View {
    let preRender = rows.count <= preRenderLimit
    let content = ForEach(rows.prefix(preRender ? preparedRows : rows.count)) { row in
      ChangeTreeRow(workspace: workspace, row: row)
    }
    if preRender {
      VStack(alignment: .leading, spacing: 0) { content }
        // Reserve the full scroll range while building rows beyond the first screen in batches.
        .frame(height: CGFloat(rows.count) * rowHeight, alignment: .top)
        .task(id: rows.count) {
          while preparedRows < rows.count {
            do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
            preparedRows = min(rows.count, preparedRows + batchSize)
          }
        }
    } else {
      LazyVStack(alignment: .leading, spacing: 0) { content }
    }
  }

  private func commitList(_ commits: [GitCommit]) -> some View {
    let content = presentation.commitRows(commits, locale: preferences.activeLocale)
    return GeometryReader { geometry in
      let columnSpacing = min(36, max(8, 12 + (geometry.size.width - 640) / 20))
      let authorWidth = min(content.authorWidth, geometry.size.width * 0.18)
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(content.rows) { row in
            let commit = row.commit
            HStack(spacing: 2) {
              CommitLaneView(index: row.index, count: commits.count, rowHeight: rowHeight)
                .offset(x: 1)
              HStack(spacing: columnSpacing) {
                Text(commit.subject).truncationMode(.tail)
                  .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).layoutPriority(
                    -1
                  ).help(commit.subject)
                Text(commit.author).font(.system(size: 12)).foregroundStyle(
                  DesignStyle.secondary
                )
                .frame(width: authorWidth, alignment: .leading).help(commit.author)
                Text(row.date).font(.system(size: 12)).foregroundStyle(DesignStyle.secondary)
                  .fixedSize(horizontal: true, vertical: false)
                  .frame(width: content.dateWidth, alignment: .leading).help(commit.date)
                Text(String(commit.id.prefix(7))).font(.system(size: 12, design: .monospaced))
                  .foregroundStyle(DesignStyle.secondary)
                  .fixedSize(horizontal: true, vertical: false)
                  .frame(width: content.hashWidth, alignment: .trailing).help(commit.id)
              }.lineLimit(1)
            }.font(.system(size: 13)).frame(height: rowHeight)
              .accessibilityElement(children: .combine)
          }
        }
        .scrollTargetLayout()
        .padding(.leading, 3)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
      }
      .scrollPosition(id: $topCommitID, anchor: .top)
    }
  }
}

private struct ChangeTreeRow: View {
  let workspace: WorkspaceModel
  let row: ChangeNode.Row

  var body: some View {
    let node = row.node
    let indent = CGFloat(row.depth) * DesignStyle.workspaceIndent
    let path = node.change?.originalPath.map { "\($0) → \(node.id)" } ?? node.id
    let text = workspace.text
    let labels = node.change.map {
      workspace.details.presentationCache.fileStatusLabels($0, text: text)
    }
    HStack(spacing: 0) {
      if node.children != nil {
        let expanded = !workspace.details.collapsedPaths.contains(node.id)
        Button {
          if !workspace.details.collapsedPaths.insert(node.id).inserted {
            workspace.details.collapsedPaths.remove(node.id)
          }
        } label: {
          DisclosureIcon(expanded: expanded)
            .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text.disclosureLabel(node.name, expanded: expanded))
      }
      if let change = node.change {
        let conflict = change.conflict
        if let staged = labels?.staged {
          status(change.index, conflict: conflict, label: staged)
        }
        if let unstaged = labels?.unstaged {
          status(change.workingTree, conflict: conflict, label: unstaged)
        }
      } else {
        DesignIcon(name: "ChangeTreeFolder").padding(.trailing, 6)
      }
      Text(node.name).font(.system(size: 13)).lineLimit(1).help(path)
    }
    .padding(.leading, indent + (node.children == nil ? 20 : 0))
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: DesignStyle.workspaceRowHeight)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(
      [path, labels?.staged, labels?.unstaged].compactMap { $0 }.joined(separator: "\n")
    )
    .contextMenu {
      RevealChangeButton(workspace: workspace, relativePath: node.id)
    }
  }

  private func status(_ value: String, conflict: Bool, label: String) -> some View {
    let name = FileChange.label(value)
    return Group {
      if conflict {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(width: 16)
      } else if value == "?" || ["Added", "Moved", "Modified", "Deleted"].contains(name) {
        Image("GitFileStatus/\(value == "?" ? "Added" : name)").resizable().frame(
          width: 14, height: 14
        )
        .frame(width: 16, height: 16, alignment: .leading)
      } else {
        Text(value).foregroundStyle(.secondary).frame(width: 16)
      }
    }
    .help(label)
    .accessibilityLabel(label)
    .padding(.trailing, 6)
  }
}

// SwiftUI builds the menu closure with each row, but evaluates this view when the menu opens.
private struct RevealChangeButton: View {
  let workspace: WorkspaceModel
  let relativePath: String

  var body: some View {
    Button(workspace.text.string(.uiRevealInFinder), image: .DesignIcons.revealInFinder) {
      if let url = safeChangedPath {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      }
    }.labelStyle(.titleAndIcon).textSelection(.disabled).disabled(safeChangedPath == nil)
  }

  private var safeChangedPath: URL? {
    guard let root = workspace.currentURL, !relativePath.hasPrefix("/"),
      !relativePath.split(separator: "/").contains("..")
    else { return nil }
    let path = root.appending(path: relativePath)
    let real = PathSafety.canonical(path)
    guard real.path.hasPrefix(PathSafety.canonical(root).path + "/"), PathSafety.exists(path) else {
      return nil
    }
    return path
  }
}

struct GitBrowserEmptyState: View {
  let title: String
  let icon: String
  var action: (() -> Void)?
  @State private var hovered = false

  var body: some View {
    Group {
      if let action {
        Button(title, action: action)
          .buttonStyle(ActionStyle(icon: icon, hovered: hovered))
          .onHover { hovered = $0 }
      } else {
        VStack(spacing: 6) {
          DesignIcon(name: icon, size: 24)
          Text(title)
        }
        .foregroundStyle(DesignStyle.gitSecondary)
      }
    }
    .font(.system(size: 14, weight: .medium))
    .multilineTextAlignment(.center)
    .padding(.horizontal, 24)
    .padding(.bottom, 64)
  }

  private struct ActionStyle: ButtonStyle {
    let icon: String
    let hovered: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
      let pressed = enabled && configuration.isPressed
      let highlighted = enabled && (hovered || pressed)
      VStack(spacing: 6) {
        DesignIcon(name: icon, size: 24)
          .background(Circle().fill(Color.accentColor.opacity(pressed ? 0.14 : 0)))
        configuration.label
          .foregroundStyle(highlighted ? DesignStyle.gitActionHover : DesignStyle.gitSecondary)
          .underline(enabled)
          .opacity(pressed ? 0.65 : 1)
      }
      .foregroundStyle(DesignStyle.gitSecondary)
      .contentShape(Rectangle())
      .pointerStyle(enabled ? .link : nil)
      .opacity(enabled ? 1 : 0.5)
    }
  }
}

private struct GitBrowserStatus: View {
  let title: String
  let symbol: String
  var description: String?

  var body: some View {
    VStack(spacing: 8) {
      Image(systemName: symbol)
        .font(.system(size: 26, weight: .regular))
        .foregroundStyle(.secondary)
        .padding(.bottom, 4)
        .accessibilityHidden(true)
      Text(title).font(.system(size: 17, weight: .semibold))
      if let description, !description.isEmpty {
        Text(description).font(.system(size: 13)).foregroundStyle(.secondary)
      }
    }
    .multilineTextAlignment(.center)
    .padding(.horizontal, 24)
  }
}

private struct GitBrowserReadFailure: View {
  let title: String
  let error: MonoDeckError?
  let text: InterfaceText
  let retryDisabled: Bool
  let retry: () -> Void
  @State private var showingDetails = false

  var body: some View {
    let summary = message.split(whereSeparator: \.isNewline).joined(separator: " ")
    let details = error.map { Git.sanitize($0.message) } ?? ""
    VStack(spacing: 14) {
      GitBrowserStatus(title: title, symbol: "exclamationmark.triangle", description: summary)
      HStack(spacing: 8) {
        Button(text.string(.uiRetry), action: retry).disabled(retryDisabled)
        if !details.isEmpty, details != message {
          Button(text.string(.uiDetails)) { showingDetails.toggle() }
            .buttonStyle(.link).fixedSize()
            .accessibilityValue(text.string(showingDetails ? .uiExpanded : .uiCollapsed))
            .detailsPopover(isPresented: $showingDetails) {
              ScrollView {
                Text(details).font(DialogTypography.path)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .textSelection(.enabled)
              }
              .frame(maxHeight: 240).frame(width: 380).padding(16)
            }
        }
      }
      .textSelection(.disabled)
    }
  }

  private var message: String {
    guard let error else { return "" }
    switch error.userMessage {
    case .diagnostic, .git(_, .diagnostic(_)), .gitFailed(_, _, .diagnostic(_)):
      return ""
    default:
      return Git.sanitize(text.message(error))
    }
  }
}
