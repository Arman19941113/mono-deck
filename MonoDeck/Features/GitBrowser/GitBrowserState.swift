import Foundation
import MonoDeckCore

enum GitBrowserTab: String, CaseIterable {
  case changes, commits, terminal
}

struct GitBrowserFailure: Identifiable {
  let id = UUID()
  let workspace: String
  let resource: Resource
  let generation: Int
  let error: MonoDeckError
  let keepsPreviousResult: Bool
  let userInitiated: Bool
  var signature: Signature { .init(code: error.code, diagnostic: Git.sanitize(error.message)) }

  struct Signature: Equatable {
    let code: String
    let diagnostic: String
  }
}

struct GitBrowserState: Sendable {
  var summary: GitSummary?
  var summaryError: MonoDeckError?
  var changes: [FileChange]?
  var changesError: MonoDeckError?
  var uniqueCommits: [GitCommit]?
  var uniqueCommitsError: MonoDeckError?
  var behindCommits: [GitCommit]?
  var behindCommitsError: MonoDeckError?
}

extension GitBrowserState {
  init(_ snapshot: GitDetailSnapshot) {
    summary = snapshot.summary
    changes = snapshot.changes
    uniqueCommits = snapshot.uniqueCommits
    behindCommits = snapshot.behindCommits
  }

  var readError: MonoDeckError? {
    changesError ?? summaryError ?? uniqueCommitsError ?? behindCommitsError
      ?? summary?.baseError.map {
        MonoDeckError("base-unavailable", $0, userMessage: summary?.baseMessage)
      }
  }

  func successfulSnapshot(observedAt: Date) -> GitDetailSnapshot? {
    guard readError == nil, let summary, let changes,
      !summary.hasRemotes
        || (summary.baseOID != nil && uniqueCommits != nil && behindCommits != nil)
    else { return nil }
    return .init(
      summary: summary, changes: changes, uniqueCommits: uniqueCommits,
      behindCommits: behindCommits, observedAt: observedAt)
  }
}
