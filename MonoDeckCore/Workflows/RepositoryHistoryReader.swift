import Foundation

public actor RepositoryHistoryReader {
  public typealias ReadCommits = @Sendable (URL, String, String) async throws -> [GitCommit]

  public struct Inputs: Sendable {
    let summary: GitSummary
    let history: RepositoryHistoryCacheState?

    public func baseChanged(since previous: GitSummary?, historyFrom cached: Self?) -> Bool {
      guard let previous else { return false }
      if summary.base != previous.base || summary.baseOID != previous.baseOID { return true }
      guard let history, let previousHistory = cached?.history else { return false }
      return history != previousHistory
    }
  }

  public struct Comparison: Sendable {
    public let inputs: Inputs?
    public let uniqueCommits: [GitCommit]?
    public let behindCommits: [GitCommit]?
    public let uniqueCommitsError: MonoDeckError?
    public let behindCommitsError: MonoDeckError?
    public let needsRefresh: Bool

    fileprivate static func failure(
      _ error: MonoDeckError, inputs: Inputs? = nil, needsRefresh: Bool = false
    ) -> Self {
      .init(
        inputs: inputs, uniqueCommits: nil, behindCommits: nil, uniqueCommitsError: error,
        behindCommitsError: error, needsRefresh: needsRefresh)
    }
  }

  private let service: WorkspaceService
  private let session: ResourceReadSession
  private let diskCache: (any RepositoryDetailCaching)?
  private let readCommits: ReadCommits
  private let diagnostics: RepositoryReadDiagnostics?
  private var entries: [RepositoryHistoryCacheKey: Entry] = [:]
  private var lastUse = 0
  private var invalidatedStates: [RepositoryCacheIdentity: RepositoryHistoryCacheState] = [:]

  public init(
    service: WorkspaceService, session: ResourceReadSession, cache: (any RepositoryDetailCaching)?,
    readCommits: ReadCommits? = nil, diagnostics: RepositoryReadDiagnostics? = nil
  ) {
    self.service = service
    self.session = session
    diskCache = cache
    self.diagnostics = diagnostics
    self.readCommits =
      readCommits ?? { path, head, base in
        try await service.git.commits(at: path, head: head, base: base, limit: nil)
      }
  }

  public func compare(
    _ summary: GitSummary, in context: ResourceReadContext, identity: ResourceDetailCacheIdentity
  ) async -> Comparison? {
    let started = ContinuousClock.now
    defer { diagnostics?.record("detail.history", duration: started.duration(to: .now)) }
    guard !Task.isCancelled else { return nil }
    guard let baseOID = summary.baseOID else {
      return Comparison(
        inputs: summary.hasRemotes ? nil : Inputs(summary: summary, history: nil),
        uniqueCommits: summary.hasRemotes ? nil : [], behindCommits: nil,
        uniqueCommitsError: summary.baseError.map {
          MonoDeckError("base-unavailable", $0, userMessage: summary.baseMessage)
        }, behindCommitsError: nil, needsRefresh: false)
    }
    let key = RepositoryHistoryCacheKey(
      repository: identity.repository, head: summary.headOID, base: baseOID)
    do {
      let before = try await service.historyCacheState(context, session: session)
      try Task.checkCancellation()
      let cached = await cachedHistory(for: key, state: before)
      try Task.checkCancellation()
      async let unique = readRange(
        at: context.path, head: key.head, base: key.base, cached: cached?.uniqueCommits)
      async let behind = readRange(
        at: context.path, head: key.base, base: key.head, cached: cached?.behindCommits)
      let (uniqueResult, behindResult) = await (unique, behind)
      try Task.checkCancellation()
      let after = try await service.historyCacheState(context, session: session)
      try Task.checkCancellation()
      guard before == after else {
        await invalidateHistory(for: key.repository)
        try Task.checkCancellation()
        let error = MonoDeckError("repository-changed", "Repository history changed while reading.")
        return .failure(error, needsRefresh: true)
      }
      guard identity.isCurrent() else {
        throw MonoDeckError("repository-changed", "Repository identity changed while reading.")
      }
      let comparison = Comparison(
        inputs: Inputs(summary: summary, history: after),
        uniqueCommits: uniqueResult.commits, behindCommits: behindResult.commits,
        uniqueCommitsError: uniqueResult.error, behindCommitsError: behindResult.error,
        needsRefresh: false)
      if after.reusable {
        remember(comparison, for: key)
        if cached?.uniqueCommits == nil || cached?.behindCommits == nil,
          let unique = comparison.uniqueCommits, let behind = comparison.behindCommits
        {
          await diskCache?.saveHistory(.init(ahead: unique, behind: behind), for: key)
          try Task.checkCancellation()
        }
      }
      return comparison
    } catch {
      guard !Task.isCancelled else { return nil }
      return .failure(.wrap(error), inputs: Inputs(summary: summary, history: nil))
    }
  }

  private func cachedHistory(for key: RepositoryHistoryCacheKey, state: RepositoryHistoryCacheState)
    async -> Entry?
  {
    guard state.reusable else {
      if invalidatedStates[key.repository] != state {
        await invalidateHistory(for: key.repository)
        if !Task.isCancelled { invalidatedStates[key.repository] = state }
      }
      return nil
    }
    invalidatedStates.removeValue(forKey: key.repository)
    if var entry = entries[key] {
      diagnostics?.record("history.memory.hit")
      lastUse += 1
      entry.lastUse = lastUse
      entries[key] = entry
      return entry
    }
    diagnostics?.record("history.memory.miss")
    guard let stored = await diskCache?.loadHistory(for: key) else { return nil }
    return Entry(uniqueCommits: stored.ahead, behindCommits: stored.behind)
  }

  private func invalidateHistory(for repository: RepositoryCacheIdentity) async {
    entries = entries.filter { $0.key.repository != repository }
    await diskCache?.invalidateHistory(for: repository)
  }

  private func readRange(at path: URL, head: String, base: String, cached: [GitCommit]?) async
    -> (commits: [GitCommit]?, error: MonoDeckError?)
  {
    if let cached { return (cached, nil) }
    do { return (try await readCommits(path, head, base), nil) } catch {
      return (nil, .wrap(error))
    }
  }

  private func remember(_ comparison: Comparison, for key: RepositoryHistoryCacheKey) {
    // Keep a successful range for retries even if the other direction failed.
    guard comparison.uniqueCommits != nil || comparison.behindCommits != nil else { return }
    lastUse += 1
    entries[key] = Entry(
      uniqueCommits: comparison.uniqueCommits, behindCommits: comparison.behindCommits,
      lastUse: lastUse)
    let repositoryEntries = entries.filter { $0.key.repository == key.repository }
    if repositoryEntries.count > 2,
      let oldest = repositoryEntries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key
    {
      entries.removeValue(forKey: oldest)
    }
    if entries.count > 32,
      let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key
    {
      entries.removeValue(forKey: oldest)
    }
  }

  private struct Entry {
    let uniqueCommits: [GitCommit]?
    let behindCommits: [GitCommit]?
    var lastUse = 0
  }
}
