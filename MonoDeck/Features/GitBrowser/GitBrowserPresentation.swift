import AppKit
import MonoDeckCore

@MainActor final class GitBrowserPresentation {
  private struct FileStatus: Hashable {
    let index: String
    let workingTree: String
    let locale: AppLocale
  }

  struct CommitRow: Identifiable {
    let commit: GitCommit
    let date: String
    let index: Int
    var id: String { commit.id }
  }

  struct Commits {
    let rows: [CommitRow]
    let authorWidth: CGFloat
    let dateWidth: CGFloat
    let hashWidth: CGFloat
  }

  private let diagnostics: RepositoryReadDiagnostics?
  private var changes: [FileChange]?
  private var tree: [ChangeNode] = []
  private var collapsed: Set<String>?
  private var rows: [ChangeNode.Row] = []
  private var statusLabels: [FileStatus: (staged: String?, unstaged: String?)] = [:]
  private var uniqueCommits: [GitCommit]?
  private var locale: AppLocale?
  private var timeZone: String?
  private var fonts: [String] = []
  private var commitPresentation = Commits(rows: [], authorWidth: 0, dateWidth: 0, hashWidth: 0)

  init(diagnostics: RepositoryReadDiagnostics? = nil) { self.diagnostics = diagnostics }

  func changeRows(_ changes: [FileChange], collapsed: Set<String>) -> [ChangeNode.Row] {
    let changed = self.changes != changes
    if changed {
      let started = ContinuousClock.now
      self.changes = changes
      tree = ChangeNode.tree(changes)
      diagnostics?.record("presentation.change-tree", duration: started.duration(to: .now))
    }
    if changed || self.collapsed != collapsed {
      self.collapsed = collapsed
      rows = tree.flatMap { $0.visibleRows(collapsed: collapsed) }
      diagnostics?.record("presentation.change-rows")
    }
    return rows
  }

  func fileStatusLabels(_ change: FileChange, text: InterfaceText) -> (
    staged: String?, unstaged: String?
  ) {
    // Localizing each status can reload the strings table as rows enter the viewport.
    let key = FileStatus(index: change.index, workingTree: change.workingTree, locale: text.locale)
    if let labels = statusLabels[key] { return labels }
    let labels = (
      text.fileStatusHelp(change, staged: true), text.fileStatusHelp(change, staged: false)
    )
    statusLabels[key] = labels
    return labels
  }

  func commitRows(
    _ commits: [GitCommit], locale: AppLocale, timeZone: TimeZone = .current,
    font: NSFont = .systemFont(ofSize: 12),
    hashFont: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
  ) -> Commits {
    let fonts = [font.fontName, "\(font.pointSize)", hashFont.fontName, "\(hashFont.pointSize)"]
    guard
      self.uniqueCommits != commits || self.locale != locale || self.timeZone != timeZone.identifier
        || self.fonts != fonts
    else { return commitPresentation }
    let started = ContinuousClock.now
    self.uniqueCommits = commits
    self.locale = locale
    self.timeZone = timeZone.identifier
    self.fonts = fonts
    let rows = commits.enumerated().map { index, commit in
      CommitRow(
        commit: commit, date: commit.displayDate(locale: locale, timeZone: timeZone), index: index)
    }
    var author: CGFloat = 0
    var date: CGFloat = 0
    var hash: CGFloat = 0
    for row in rows {
      author = max(
        author, ceil((row.commit.author as NSString).size(withAttributes: [.font: font]).width))
      date = max(date, ceil((row.date as NSString).size(withAttributes: [.font: font]).width))
      hash = max(
        hash,
        ceil((String(row.id.prefix(7)) as NSString).size(withAttributes: [.font: hashFont]).width))
    }
    commitPresentation = Commits(rows: rows, authorWidth: author, dateWidth: date, hashWidth: hash)
    diagnostics?.record("presentation.commit-columns", duration: started.duration(to: .now))
    return commitPresentation
  }
}

extension GitBrowserState {
  func changesPanel(loading: Bool) -> GitBrowserChangesPanel {
    if let changesError { return .unavailable(changesError) }
    guard let changes else { return loading ? .loading : .unavailable(nil) }
    return changes.isEmpty ? .empty : .rows(changes)
  }

  func commitsPanel(loading: Bool) -> GitBrowserCommitsPanel {
    guard let summary else {
      if let error = summaryError ?? uniqueCommitsError { return .unavailable(error) }
      return loading ? .loading : .unavailable(nil)
    }
    // Without a base, an empty array does not mean a comparison succeeded.
    guard summary.baseOID != nil else { return .baseUnavailable(summary) }
    if let uniqueCommitsError { return .unavailable(uniqueCommitsError) }
    guard let uniqueCommits else { return loading ? .loading : .unavailable(nil) }
    return uniqueCommits.isEmpty ? .empty(base: summary.base) : .rows(uniqueCommits)
  }
}

enum GitBrowserChangesPanel {
  case loading
  case unavailable(MonoDeckError?)
  case empty
  case rows([FileChange])

  var count: Int? {
    switch self {
    case .rows(let changes): changes.count
    case .empty: 0
    case .loading, .unavailable: nil
    }
  }
}

enum GitBrowserCommitsPanel {
  case loading
  case unavailable(MonoDeckError?)
  case baseUnavailable(GitSummary)
  case empty(base: String?)
  case rows([GitCommit])

  var count: Int? {
    switch self {
    case .rows(let commits): commits.count
    case .empty: 0
    case .loading, .unavailable, .baseUnavailable: nil
    }
  }
}
