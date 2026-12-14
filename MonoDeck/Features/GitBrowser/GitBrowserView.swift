import AppKit
import MonoDeckCore
import SwiftUI

struct GitBrowserView<TerminalContent: View>: View {
  let workspace: WorkspaceModel
  var preferences: AppPreferences
  var tools: [ExternalTool]
  var preferredToolIDs: [String: String]
  var openTool: (ExternalTool) -> Void
  @ViewBuilder var terminalContent: (Resource, UUID) -> TerminalContent
  private var selectedTab: GitBrowserTab { workspace.details.selectedTab }

  var body: some View {
    GeometryReader { geometry in
      VStack(alignment: .leading, spacing: 12) {
        ToolBarView(
          tools: tools, preferredToolIDs: preferredToolIDs, text: preferences.text, open: openTool,
          availableWidth: geometry.size.width - 36
        )
        .textSelection(.disabled)
        VStack(spacing: 12) {
          summary(compact: geometry.size.width < 760).textSelection(.enabled)
          detailPanel
        }
      }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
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
    .clipShape(RoundedRectangle(cornerRadius: 10))
    .detailCard()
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
            Text(title).font(.system(size: 13, weight: .medium))
            if tab != .terminal { countBadge(count) }
          }
          .padding(.horizontal, 12)
          .frame(height: 28)
          .contentShape(Rectangle())
          .overlay(alignment: .bottom) {
            if selected {
              Capsule().fill(Color.primary.opacity(0.7))
                .frame(height: 2)
                .padding(.horizontal, 10)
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
    }
  }

  private func tabCount(_ tab: GitBrowserTab) -> Int? {
    switch tab {
    case .changes: workspace.detail.changesPanel(loading: workspace.detailLoading).count
    case .commits: workspace.detail.commitsPanel(loading: workspace.detailLoading).count
    case .terminal: nil
    }
  }

  private func countBadge(_ count: Int?) -> some View {
    ZStack {
      if let count {
        Text(verbatim: count > 99 ? "99+" : String(count))
          .font(.system(size: 11, weight: .medium)).monospacedDigit()
          .foregroundStyle(DesignStyle.secondary)
          .help(preferences.text.number(count))
      }
    }
    .frame(width: 24, height: 16)
    .background(count == nil ? Color.clear : DesignStyle.field, in: Capsule())
  }

  private func summary(compact: Bool) -> some View {
    let path =
      workspace.record.map { record in
        workspace.selection.map { record.rootURL.appending(path: $0.path).path } ?? record.root
      } ?? ""
    return VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        Text(workspace.selection?.path ?? "").font(.system(size: 13)).lineLimit(1).truncationMode(
          .middle
        )
        .help(path).accessibilityValue(path)
        Spacer(minLength: 0)
        if workspace.detailLoading, selectedTab == .terminal || workspace.detail.summary != nil {
          ProgressView().controlSize(.mini)
            .accessibilityLabel(preferences.text.string(.uiLoadingGitDetails))
        }
      }.frame(height: 22)
      if let summary = workspace.detail.summary {
        HStack(spacing: compact ? 8 : 12) {
          if summary.hasRemotes {
            HStack(spacing: 6) {
              DesignIcon(name: "BaseBranch", size: 14)
              Text(preferences.text.string(.uiBaseBranch)).font(.system(size: 12)).foregroundStyle(
                DesignStyle.secondary)
              Text(summary.base ?? preferences.text.string(.uiUnavailable)).fontWeight(.medium)
                .help(preferences.text.baseBranchHelp(summary))
            }.fixedSize()
            Rectangle().fill(DesignStyle.border).frame(width: 1, height: 14)
          }
          HStack(spacing: 6) {
            DesignIcon(name: "HeadBranch", size: 14)
            Text(preferences.text.string(.uiHeadBranch)).font(.system(size: 12)).foregroundStyle(
              DesignStyle.secondary
            ).fixedSize()
            Text(summary.head).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(
              summary.head)
          }
          if let commits = workspace.detail.behindCommits, !commits.isEmpty, let base = summary.base
          {
            Rectangle().fill(DesignStyle.border).frame(width: 1, height: 14)
            BehindCommitsButton(base: base, commits: commits, text: preferences.text)
              .id(
                "\(workspace.record?.root ?? "")|\(workspace.selection?.id ?? "")|\(summary.headOID)|\(summary.baseOID ?? "")"
              )
          } else if let error = workspace.detail.comparisonError {
            Rectangle().fill(DesignStyle.border).frame(width: 1, height: 14)
            Text(preferences.text.string(.uiBranchComparisonUnavailable)).foregroundStyle(
              DesignStyle.secondary
            )
            .lineLimit(1).help(preferences.text.message(error))
          }
          Spacer(minLength: 0)
        }.font(.system(size: 13)).frame(height: 22)
      } else if let error = workspace.detail.summaryError {
        IssueDescriptionView(
          message: preferences.text.message(error), details: error.message, text: preferences.text
        ).foregroundStyle(.secondary)
      } else {
        Color.clear.frame(height: 22).accessibilityElement()
          .accessibilityLabel(preferences.text.string(.uiLoadingSummary))
      }
    }.padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
      .detailCard()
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
      content.foregroundStyle(isSelected || hovered ? Color.primary : Color.secondary)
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
  private let rowHeight: CGFloat = 22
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
      GitBrowserStatus(title: text.string(.uiNoLocalChanges), symbol: "checkmark.square")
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
      GitBrowserStatus(
        title: text.string(base.map { .uiNoCommitsAheadOf($0) } ?? .uiNoUniqueCommits),
        symbol: "arrow.triangle.branch")
    case .rows(let commits):
      commitList(commits)
    }
  }

  private func readFailure(title: LocalizedStringResource, error: MonoDeckError?) -> some View {
    GitBrowserReadFailure(
      title: text.string(title), error: error, text: text, retryDisabled: workspace.detailLoading,
      retry: { workspace.refreshDetail(userInitiated: true) })
  }

  private func changeList(_ changes: [FileChange]) -> some View {
    let rows = presentation.changeRows(changes, collapsed: workspace.details.collapsedPaths)
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(rows) { row in
          changeRow(row.node, depth: row.depth)
        }
      }
      .scrollTargetLayout()
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, 6)
      .padding(.trailing, 12)
      .padding(.vertical, 8)
    }
    .scrollPosition(id: $topChangePath, anchor: .top)
  }

  private func commitList(_ commits: [GitCommit]) -> some View {
    let content = presentation.commitRows(commits, locale: preferences.activeLocale)
    return GeometryReader { geometry in
      let columnSpacing = min(36, max(12, 12 + (geometry.size.width - 640) / 20))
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

  private func changeRow(_ node: ChangeNode, depth: Int) -> some View {
    HStack(spacing: 0) {
      if node.children != nil {
        Button {
          if !workspace.details.collapsedPaths.insert(node.id).inserted {
            workspace.details.collapsedPaths.remove(node.id)
          }
        } label: {
          DisclosureIcon(expanded: !workspace.details.collapsedPaths.contains(node.id))
            .frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(
          preferences.text.string(.uiExpandOrCollapse) + " " + node.name)
      } else {
        Color.clear.frame(width: 20, height: 20)
      }
      HStack(spacing: 6) {
        if let change = node.change {
          status(change.index, conflict: change.conflict, staged: true)
          status(change.workingTree, conflict: change.conflict, staged: false)
        } else {
          DesignIcon(name: "ChangeTreeFolder")
        }
        Text(node.name).font(.system(size: 13)).lineLimit(1)
          .help(node.change?.originalPath.map { "\($0) → \(node.id)" } ?? node.id)
        Spacer(minLength: 0)
      }
    }.padding(.leading, CGFloat(depth) * 14).frame(height: rowHeight)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(
        node.change.map {
          "\($0.path), \(preferences.text.string(.uiStaged)): \(preferences.text.fileStatus($0.index)), \(preferences.text.string(.uiUnstaged)): \(preferences.text.fileStatus($0.workingTree))"
        } ?? node.id
      )
      .contextMenu {
        Button(preferences.text.string(.uiRevealInFinder)) {
          if let url = safeChangedPath(node.id) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
          }
        }.textSelection(.disabled).disabled(safeChangedPath(node.id) == nil)
      }
  }

  @ViewBuilder private func status(_ value: String, conflict: Bool, staged: Bool) -> some View {
    let name = FileChange.label(value)
    if name != "—" {
      let text = preferences.text
      let stagingLabel = text.string(staged ? .uiStaged : .uiUnstaged)
      let statusLabel =
        conflict ? text.statusText("Conflict") + " (\(value))" : text.fileStatus(value)
      Group {
        if conflict {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(
            width: 16)
        } else if value == "?" || ["Added", "Moved", "Modified", "Deleted"].contains(name) {
          Image("GitFileStatus/\(value == "?" ? "Added" : name)").resizable().frame(
            width: 14, height: 14
          )
          .frame(width: 16, height: 16, alignment: .leading)
        } else {
          Text(value).foregroundStyle(.secondary).frame(width: 16)
        }
      }.help(text.string(.uiGitFileStatusHelp(stagingLabel, statusLabel)))
    }
  }
  private func safeChangedPath(_ relative: String) -> URL? {
    guard let root = workspace.currentURL, !relative.hasPrefix("/"),
      !relative.split(separator: "/").contains("..")
    else { return nil }
    let path = root.appending(path: relative)
    let real = PathSafety.canonical(path)
    guard real.path.hasPrefix(PathSafety.canonical(root).path + "/"), PathSafety.exists(path) else {
      return nil
    }
    return path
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
