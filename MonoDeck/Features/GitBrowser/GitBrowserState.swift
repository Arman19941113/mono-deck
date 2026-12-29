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
  var remoteBehindCommits: [GitCommit]?
  var remoteBehindCommitsError: MonoDeckError?
  private(set) var isFallback = false
}

extension GitBrowserState {
  init(_ snapshot: GitDetailSnapshot) {
    summary = snapshot.summary
    changes = snapshot.changes
    uniqueCommits = snapshot.uniqueCommits
    behindCommits = snapshot.behindCommits
    remoteBehindCommits = snapshot.remoteBehindCommits
  }

  var readError: MonoDeckError? {
    changesError ?? summaryError ?? uniqueCommitsError ?? behindCommitsError
      ?? remoteBehindCommitsError
      ?? summary?.baseError.map {
        MonoDeckError("base-unavailable", $0, userMessage: summary?.baseMessage)
      }
  }

  func invalidatesFallback(_ saved: GitDetailSnapshot) -> Bool {
    guard let summary else { return false }
    if summary.head != saved.summary.head { return true }
    // Do not revive a removed tracking ref when the other source cannot be read.
    guard summary.remoteMessage == nil, summary.remoteOID == nil else { return false }
    return saved.summary.remoteOID != nil
      || (summary.base == nil && saved.summary.base == summary.remote)
  }

  func displayed(fallingBackTo saved: GitDetailSnapshot?) -> Self {
    guard readError != nil, let saved else { return self }
    // A failing source must not hide fresh results from the other source.
    if remoteBehindCommitsError != nil, behindCommits != nil { return self }
    if let summary, remoteBehindCommits != nil {
      // Missing origin/HEAD can make the previous default appear to be a second source.
      guard summary.base == nil, summary.remote == saved.summary.base,
        summary.remoteOID == saved.summary.baseOID, summary.head == saved.summary.head,
        summary.headOID == saved.summary.headOID
      else { return self }
    }
    var fallback = Self(saved)
    fallback.isFallback = true
    return fallback
  }

  var behindStatuses: [(base: String, count: Int)] {
    var statuses: [(base: String, count: Int)] = []
    if let base = summary?.base, let commits = behindCommits, !commits.isEmpty {
      statuses.append((base, commits.count))
    }
    if let remote = summary?.remote, let commits = remoteBehindCommits, !commits.isEmpty {
      statuses.append((remote, commits.count))
    }
    return statuses
  }

  func successfulSnapshot(observedAt: Date) -> GitDetailSnapshot? {
    guard readError == nil, let summary, let changes,
      summary.remoteOID == nil || remoteBehindCommits != nil,
      !summary.hasRemotes
        || (summary.baseOID != nil && uniqueCommits != nil && behindCommits != nil)
    else { return nil }
    return .init(
      summary: summary, changes: changes, uniqueCommits: uniqueCommits,
      behindCommits: behindCommits, remoteBehindCommits: remoteBehindCommits, observedAt: observedAt
    )
  }
}
