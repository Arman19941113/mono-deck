import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct RepositoryDiskDetailTests {
  @Test func activationRetriesFailedInitialHistoryAfterCooldownWithoutRefChanges() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let git = fixture.service.git
    let upstream = try await git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "upstream"], at: path
    ).text
    _ = try await git.run(["update-ref", "refs/remotes/origin/main", upstream], at: path)
    let reader = DiskDetailHistoryReader(git: git)
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    let clock = RepositoryReadClock()
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(),
      readCommits: reader.read, now: { clock.now })
    await details.activateAndWaitForPreload(in: record, including: [resource])
    #expect(reader.calls == 2 && details.state(for: resource)?.dirty == false)
    #expect(details.behindStatus(for: resource) == nil)

    reader.failure = nil
    clock.advance(.seconds(9))
    await details.activateAndWaitForPreload(in: record, including: [resource])
    #expect(reader.calls == 2)
    clock.advance(.seconds(1))
    await details.activateAndWaitForPreload(in: record, including: [resource])
    #expect(details.behindStatus(for: resource)?.count == 1)
    details.stop()
    await details.waitForReads()
  }

  @Test func failedForegroundHistoryStillRefreshesLinkedWorktreesAfterTerminalFetch() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let repository = Resource.repository("repo")
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let git = fixture.service.git
    let reader = DiskDetailHistoryReader(git: git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), readCommits: reader.read)
    details.refresh(repository, in: record)
    await details.detailTask?.value
    await details.activateAndWaitForPreload(in: record, including: [repository, member])
    #expect(details.behindStatus(for: member) == nil)

    let source = fixture.directory.appending(path: "source")
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", fixture.remoteURL, "HEAD:main"], at: source)
    _ = try await git.run(["fetch", "origin"], at: record.repositoryDirectoryURL("repo"))
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    details.refresh(repository, in: record, trigger: .manual)
    await details.detailTask?.value
    reader.failure = nil
    details.drainPreload()
    await details.snapshotPreloadTask?.value
    #expect(details.behindStatus(for: member)?.count == 1)
    #expect(details.failureForPresentation?.keepsPreviousResult == true)
    #expect(!details.hasActiveReads)
    details.stop()
    await details.waitForReads()
  }

  @Test(arguments: [false, true])
  func foregroundBaseChangeRefreshesMemberShowingFallbackAfterFailedPreload(_ unshallow: Bool)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let path = record.repositoryDirectoryURL("repo")
    let git = fixture.service.git
    let reader = DiskDetailHistoryReader(git: git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), readCommits: reader.read)
    func advanceBase() async throws {
      _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: path)
      _ = try await git.run(["update-ref", "refs/remotes/origin/main", "HEAD"], at: path)
    }
    func preload() async {
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      await details.snapshotPreloadTask?.value
    }

    let shallow = path.appending(path: ".git/shallow")
    if unshallow {
      let worktree = record.memberURL("feature", "repo")
      _ = try await git.run(["commit", "--allow-empty", "-m", "local"], at: worktree)
      let head = try #require(await git.oid("HEAD", at: worktree))
      try Data((head + "\n").utf8).write(to: shallow)
    } else {
      try await advanceBase()
    }
    details.setPreloadScope(in: record, including: [member])
    await preload()
    #expect(details.behindStatus(for: member)?.count == 1)

    if !unshallow { try await advanceBase() }
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    details.invalidateStates(resources: [member])
    await preload()
    #expect(reader.calls == 4 && details.behindStatus(for: member)?.count == 1)

    reader.failure = nil
    if unshallow { try FileManager.default.removeItem(at: shallow) }
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    await preload()
    #expect(details.state(for: member)?.available == true)
    #expect(details.behindStatus(for: member)?.count == (unshallow ? nil : 2))
    details.stop()
    await details.waitForReads()
  }

  @Test func failedCompletePreloadKeepsThePreviousSuccessAndConsumesItsRequest() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    let cache = RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache"))
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: cache)
    do {
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      await details.snapshotPreloadTask?.value
      await details.flushCache()
      let context = try await fixture.service.prepareResourceRead(resource, in: record)
      let identity = try ResourceDetailCacheIdentity(context: context)
      let original = try #require(await cache.loadDetail(for: identity)?.summary.headOID)
      _ = try await fixture.service.git.run(
        ["commit", "--allow-empty", "-m", "invalidate background history"], at: path)
      try Data("new".utf8).write(to: path.appending(path: "new.txt"))
      reader.failure = MonoDeckError(
        "background-history-failed", "Background history is unavailable.")
      details.invalidateStates(resources: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      await details.snapshotPreloadTask?.value
      #expect(reader.calls == 4)
      #expect(
        details.detail.summary == nil && !details.detailLoading && details.pendingFailure == nil)
      #expect(details.state(for: resource)?.dirty == true)
      details.drainPreload()
      #expect(details.snapshotPreloadTask == nil)
      await details.flushCache()
      #expect(await cache.loadDetail(for: identity)?.summary.headOID == original)
      details.refresh(resource, in: record)
      #expect(
        details.detail.summary?.headOID == original && details.detail.changes?.isEmpty == true)
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: CompletePreloadCancellation.allCases)
  func cancelledCompletePreloadsCannotPublishOrPersist(_ cancellation: CompletePreloadCancellation)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("foreground")
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let resource = Resource.repository("repo")
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    reader.blocked = true
    let cache = RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache"))
    let now = ContinuousClock.now
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: cache, now: { now })
    do {
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      let reading = try #require(details.snapshotPreloadTask)
      try await eventually { reader.calls == 2 }
      switch cancellation {
      case .collapse: details.setPreloadScope(in: record, including: [])
      case .selection: details.refresh(.group("foreground"), in: record)
      case .invalidation: details.invalidateStates(resources: [resource])
      }
      #expect(reading.isCancelled && details.snapshotPreloadTask == nil)
      reader.blocked = false
      await reading.value
      await details.waitForReads()
      await details.detailTask?.value
      await details.flushCache()
      let context = try await fixture.service.prepareResourceRead(resource, in: record)
      #expect(await cache.loadDetail(for: try ResourceDetailCacheIdentity(context: context)) == nil)
      #expect(details.pendingFailure == nil)
      if case .collapse = cancellation {
        details.setPreloadScope(in: record, including: [resource])
        details.drainPreload()
        let retry = try #require(details.snapshotPreloadTask)
        await retry.value
      }
      details.refresh(resource, in: record)
      if case .collapse = cancellation {
        #expect(details.detail.summary != nil && details.detail.uniqueCommits != nil)
      } else {
        #expect(details.detail.summary == nil && details.detail.changes == nil)
      }
      details.stop()
      await details.waitForReads()
      await details.flushCache()
    } catch {
      reader.blocked = false
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: [
    Resource.repository("repo"), Resource.group("cached"),
    Resource.member(groupName: "cached", repositoryID: "repo"),
  ])
  func diskSnapshotAppearsBeforeGitChecksAndDoesNotReleaseTheDetailWaiter(_ resource: Resource)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("cached", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let cache = RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache"))
    let first = GitBrowserModel(service: fixture.service, defaults: defaults, cache: cache)
    first.refresh(resource, in: record)
    await first.detailTask?.value
    let original = try #require(first.detail.summary?.headOID)
    first.stop()
    await first.waitForReads()
    await first.flushCache()

    let path = record.rootURL.appending(path: resource.path)
    _ = try await fixture.service.git.run(["commit", "--allow-empty", "-m", "new head"], at: path)
    let updated = try #require(await fixture.service.git.oid("HEAD", at: path))
    try Data("pending".utf8).write(to: path.appending(path: "pending.txt"))
    let checks = DiskDetailGitCheckGate()
    defer { checks.release() }
    var runner = fixture.service.git.runner
    runner.diagnostics = checks.diagnostics
    let service = WorkspaceService(store: fixture.service.store, git: Git(runner: runner))
    let reopened = GitBrowserModel(
      service: service, defaults: defaults,
      cache: RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache")))
    reopened.refresh(resource, in: record)
    var waiterFinished = false
    let waiter = Task {
      await reopened.waitForDetail()
      waiterFinished = true
    }
    do {
      try await eventually { checks.started }
      #expect(
        reopened.detail.summary?.headOID == original && reopened.detail.changes?.isEmpty == true)
      #expect(reopened.detailLoading && reopened.pendingFailure == nil)
      #expect(reopened.state(for: resource) == nil && !waiterFinished)
      checks.release()
      await reopened.detailTask?.value
      await waiter.value
      #expect(waiterFinished && !reopened.detailLoading)
      #expect(reopened.detail.summary?.headOID == updated)
      if resource.kind != .group {
        #expect(reopened.detail.uniqueCommits?.map(\.subject) == ["new head"])
      }
      #expect(reopened.detail.changes?.map(\.path) == ["pending.txt"])
      reopened.stop()
      await reopened.waitForReads()
    } catch {
      checks.release()
      waiter.cancel()
      reopened.stop()
      await reopened.waitForReads()
      await waiter.value
      throw error
    }
  }

  @Test func preloadedDetailsReuseDiskHistoryWhileReadingFreshChanges() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let directory = fixture.directory.appending(path: "detail-cache")
    let initialCache = RepositoryDiskCache(directory: directory)
    _ = try await fixture.service.git.run(
      ["commit", "--allow-empty", "-m", "preloaded head"], at: record.repositoryDirectoryURL("repo")
    )
    let first = GitBrowserModel(service: fixture.service, defaults: defaults, cache: initialCache)
    first.setPreloadScope(in: record, including: [.repository("repo")])
    first.drainPreload()
    await first.detailPreloadTask?.value
    first.drainPreload()
    await first.snapshotPreloadTask?.value
    #expect(first.detail.summary == nil && first.detail.changes == nil && !first.detailLoading)
    first.refresh(.repository("repo"), in: record)
    #expect(first.detail.uniqueCommits?.map(\.subject) == ["preloaded head"])
    first.stop()
    await first.waitForReads()
    await first.flushCache()
    try Data("fresh".utf8).write(
      to: record.repositoryDirectoryURL("repo").appending(path: "fresh.txt"))
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    reader.failure = MonoDeckError("unexpected-history-read", "History should come from disk.")
    let reopenedCache = RepositoryDiskCache(directory: directory)
    let context = try await fixture.service.prepareResourceRead(.repository("repo"), in: record)
    let saved = await reopenedCache.loadDetail(
      for: try ResourceDetailCacheIdentity(context: context))
    #expect(
      saved?.uniqueCommits?.map(\.subject) == ["preloaded head"] && saved?.changes.isEmpty == true)
    let reopened = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: reopenedCache)
    reopened.refresh(.repository("repo"), in: record)
    await reopened.detailTask?.value
    #expect(reader.calls == 0 && reopened.pendingFailure == nil)
    #expect(reopened.detail.changes?.map(\.path) == ["fresh.txt"])
    reopened.stop()
    await reopened.waitForReads()
  }

  @Test(arguments: [1, 2])
  func failedInitialHistoryRetriesAfterMaintenanceDespiteRestoredDiskSnapshot(_ failures: Int)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let directory = fixture.directory.appending(path: "detail-cache")
    let first = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      cache: RepositoryDiskCache(directory: directory))
    first.refresh(.repository("repo"), in: record)
    await first.detailTask?.value
    let original = try #require(first.detail.summary?.headOID)
    first.stop()
    await first.waitForReads()
    await first.flushCache()

    let path = record.repositoryDirectoryURL("repo")
    _ = try await fixture.service.git.run(["commit", "--allow-empty", "-m", "new head"], at: path)
    let updated = try #require(await fixture.service.git.oid("HEAD", at: path))
    try Data("new".utf8).write(to: path.appending(path: "new.txt"))
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    reader.failuresRemaining = failures
    let reopened = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: RepositoryDiskCache(directory: directory))
    do {
      reopened.refresh(.repository("repo"), in: record)
      await reopened.detailTask?.value
      #expect(reader.calls == 2 && reopened.detail.summary?.headOID == original)
      #expect(reopened.failureForPresentation?.keepsPreviousResult == true)
      reopened.pause(keepingCurrentDetail: true)
      reader.failure = nil
      reopened.resume()
      let retry = try #require(reopened.detailTask)
      await retry.value
      #expect(reader.calls == 2 + failures && reopened.detail.summary?.headOID == updated)
      #expect(reopened.detail.changes?.map(\.path) == ["new.txt"] && reopened.pendingFailure == nil)
      reopened.pause(keepingCurrentDetail: true)
      reopened.resume()
      #expect(reopened.detailTask == nil && reader.calls == 2 + failures)
      reopened.stop()
      await reopened.waitForReads()
    } catch {
      reopened.stop()
      await reopened.waitForReads()
      throw error
    }
  }

  @Test func unbornHeadKeepsFreshChangesWhenSummaryFails() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let path = record.repositoryDirectoryURL("repo")
    _ = try await fixture.service.git.run(["switch", "--orphan", "unborn"], at: path)
    try Data("new".utf8).write(to: path.appending(path: "new.txt"))
    let details = GitBrowserModel(service: fixture.service, defaults: defaults)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(details.detail.summaryError?.userMessage == .headDoesNotIdentifyCommit)
    #expect(
      details.detail.changesError == nil && details.detail.changes?.map(\.path) == ["new.txt"])
    #expect(details.state(for: .repository("repo"))?.dirty == true)
    details.stop()
    await details.waitForReads()
  }

  @Test func failedHistoryKeepsOneCoherentSuccessAndRetryReplacesIt() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let path = record.repositoryDirectoryURL("repo")
    let upstream = try await fixture.service.git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "upstream"], at: path
    ).text
    _ = try await fixture.service.git.run(
      ["update-ref", "refs/remotes/origin/main", upstream], at: path)
    _ = try await fixture.service.git.run(["commit", "--allow-empty", "-m", "old head"], at: path)
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    let cache = RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache"))
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: cache)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    let original = try #require(details.detail.summary?.headOID)
    _ = try await fixture.service.git.run(["commit", "--allow-empty", "-m", "new head"], at: path)
    let updated = try #require(await fixture.service.git.oid("HEAD", at: path))
    try Data("new".utf8).write(to: path.appending(path: "new.txt"))
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(
      details.detail.summary?.headOID == original
        && details.detail.uniqueCommits?.map(\.subject) == ["old head"])
    #expect(details.detail.changes?.isEmpty == true)
    #expect(details.failureForPresentation?.keepsPreviousResult == true)
    #expect(details.failureForPresentation?.error.code == "history-failed")
    #expect(details.state(for: .repository("repo"))?.dirty == true)
    #expect(details.detail.behindCommits?.map(\.subject) == ["upstream"])
    #expect(details.behindStatus(for: .repository("repo"))?.count == 1)
    let context = try await fixture.service.prepareResourceRead(.repository("repo"), in: record)
    await details.flushCache()
    let stored = await cache.loadDetail(for: try ResourceDetailCacheIdentity(context: context))
    #expect(stored?.summary.headOID == original)

    reader.failure = nil
    _ = try await fixture.service.git.run(
      ["update-ref", "refs/remotes/origin/main", updated], at: path)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(
      details.detail.summary?.headOID == updated
        && details.detail.changes?.map(\.path) == ["new.txt"])
    #expect(details.behindStatus(for: .repository("repo")) == nil)
    #expect(details.pendingFailure == nil)
    details.stop()
    await details.waitForReads()
  }

  @Test func detailFailuresDeduplicateUntilRecoveryButAllowManualRetries() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read)
    let resource = Resource.repository("repo")
    details.refresh(resource, in: record)
    #expect(details.detailLoading && details.failureForPresentation == nil)
    await details.detailTask?.value
    #expect(!details.detailLoading && details.failureForPresentation?.keepsPreviousResult == false)
    #expect(details.takeFailureForPresentation()?.error.code == "history-failed")
    details.refresh(resource, in: record, trigger: .retry)
    await details.detailTask?.value
    #expect(details.pendingFailure == nil)
    details.dismissFailure()

    details.selectTab(.terminal)
    details.selectTab(.commits)
    await details.detailTask?.value
    #expect(details.detail.uniqueCommitsError?.code == "history-failed")
    #expect(details.pendingFailure == nil)
    details.refresh(resource, in: record, trigger: .retry)
    await details.detailTask?.value
    #expect(details.pendingFailure?.userInitiated == true)
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.takeFailureForPresentation()?.error.code == "history-failed")
    details.dismissFailure()

    reader.failure = MonoDeckError("other-failure", "Another error.")
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.takeFailureForPresentation()?.error.code == "other-failure")
    details.dismissFailure()
    reader.failure = nil
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.pendingFailure == nil && details.detail.uniqueCommitsError == nil)

    let path = record.repositoryDirectoryURL("repo")
    _ = try await fixture.service.git.run(
      ["commit", "--allow-empty", "-m", "invalidate history"], at: path)
    reader.failure = MonoDeckError("other-failure", "Another error.")
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.takeFailureForPresentation()?.error.code == "other-failure")
    details.stop()
    await details.waitForReads()
  }

  @Test(arguments: [false, true])
  func followUpRefreshSuppressesIntermediateFailureAndKeepsManualIntent(_ manualRetry: Bool)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    reader.failure = MonoDeckError("history-failed", "History temporarily unavailable.")
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read)
    let resource = Resource.repository("repo")
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.takeFailureForPresentation() != nil)
    details.dismissFailure()
    reader.blocked = true
    if !manualRetry { reader.failuresRemaining = 2 }
    let calls = reader.calls
    details.refresh(resource, in: record, trigger: manualRetry ? .retry : .automatic)
    do {
      try await eventually { reader.calls == calls + 2 }
      #expect(details.detailLoading && details.pendingFailure == nil)
      details.refresh(resource, in: record)
      reader.blocked = false
      await details.detailTask?.value
      #expect(reader.calls == calls + 4 && !details.detailLoading)
      if manualRetry {
        #expect(details.failureForPresentation?.error.code == "history-failed")
      } else {
        #expect(
          details.pendingFailure == nil && details.detail.summary != nil
            && details.detail.uniqueCommitsError == nil)
      }
      details.stop()
      await details.waitForReads()
    } catch {
      reader.blocked = false
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func cancelledHydrationCannotPublishOrWriteAndIsDrained() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    try await withSuspendedHydration(fixture, in: record) { details, cache in
      details.refresh(nil, in: record)
      var drainStarted = false
      var drained = false
      let drain = Task {
        drainStarted = true
        await details.waitForReads()
        drained = true
      }
      try await eventually { drainStarted }
      #expect(!drained && details.detail.summary == nil)
      await cache.release()
      await drain.value
      #expect(drained && details.detail.summary == nil && details.pendingFailure == nil)
      #expect(await cache.writes == 0)
    }
  }

  @Test func replacedInvalidGitDirectoryClearsThePreviousSuccess() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let details = GitBrowserModel(service: fixture.service, defaults: defaults)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    try #require(details.detail.summary != nil)
    let gitDirectory = record.repositoryDirectoryURL("repo").appending(path: ".git")
    try FileManager.default.moveItem(
      at: gitDirectory, to: fixture.directory.appending(path: "original-git"))
    try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: false)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(details.detail.summary == nil && details.detail.summaryError != nil)
    #expect(details.failureForPresentation?.keepsPreviousResult == false)
    details.stop()
    await details.waitForReads()
  }

  @Test func replacingGitDirectoryDuringHydrationDiscardsTheDiskSnapshot() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    try await withSuspendedHydration(fixture, in: record) { details, cache in
      let gitDirectory = record.repositoryDirectoryURL("repo").appending(path: ".git")
      try FileManager.default.moveItem(
        at: gitDirectory, to: fixture.directory.appending(path: "original-git"))
      try FileManager.default.createDirectory(at: gitDirectory, withIntermediateDirectories: false)
      await cache.release()
      await details.detailTask?.value
      #expect(details.detail.summary == nil && details.detail.summaryError != nil)
      #expect(details.failureForPresentation?.keepsPreviousResult == false)
      #expect(await cache.writes == 0)
    }
  }

  @Test func shallowHistoryBypassesCacheAndRetriesWhenTheBoundaryChangesDuringARead() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let path = record.repositoryDirectoryURL("repo")
    let base = try #require(await fixture.service.git.oid("HEAD", at: path))
    _ = try await fixture.service.git.run(["commit", "--allow-empty", "-m", "local"], at: path)
    let head = try #require(await fixture.service.git.oid("HEAD", at: path))
    let cache = RepositoryDiskCache(directory: fixture.directory.appending(path: "detail-cache"))
    let reader = DiskDetailHistoryReader(git: fixture.service.git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: reader.read, cache: cache)
    do {
      details.refresh(.repository("repo"), in: record)
      await details.detailTask?.value
      let context = try await fixture.service.prepareResourceRead(.repository("repo"), in: record)
      let identity = try ResourceDetailCacheIdentity(context: context)
      let key = RepositoryHistoryCacheKey(repository: identity.repository, head: head, base: base)
      let stored = await cache.loadHistory(for: key)
      #expect(reader.calls == 2 && stored != nil)
      try Data((head + "\n").utf8).write(to: context.commonDirectory.appending(path: "shallow"))
      details.refresh(.repository("repo"), in: record)
      await details.detailTask?.value
      #expect(reader.calls == 4)
      #expect(await cache.loadHistory(for: key) == nil)
      details.refresh(.repository("repo"), in: record)
      await details.detailTask?.value
      #expect(reader.calls == 6)

      reader.blocked = true
      details.refresh(.repository("repo"), in: record)
      try await eventually { reader.calls == 8 }
      try FileManager.default.removeItem(at: context.commonDirectory.appending(path: "shallow"))
      reader.blocked = false
      await details.detailTask?.value
      #expect(reader.calls == 10 && details.pendingFailure == nil)
      #expect(details.detail.uniqueCommits?.map(\.subject) == ["local"])
      #expect(await cache.loadHistory(for: key) != nil)
      details.refresh(.repository("repo"), in: record)
      await details.detailTask?.value
      #expect(reader.calls == 10)
      details.stop()
      await details.waitForReads()
      await details.flushCache()
    } catch {
      reader.blocked = false
      details.stop()
      await details.waitForReads()
      await details.flushCache()
      throw error
    }
  }

  private func withSuspendedHydration(
    _ fixture: Fixture, in record: WorkspaceRecord,
    _ body: (GitBrowserModel, SuspendedDetailCache) async throws -> Void
  ) async throws {
    let defaults = try fixture.makeDefaults()
    let path = record.repositoryDirectoryURL("repo")
    let head = try #require(await fixture.service.git.oid("HEAD", at: path))
    let cache = SuspendedDetailCache(
      snapshot: .init(
        summary: .init(head: "main", headOID: head, base: "origin/main", baseOID: head),
        changes: [], uniqueCommits: [], behindCommits: [], observedAt: Date()))
    let details = GitBrowserModel(service: fixture.service, defaults: defaults, cache: cache)
    do {
      details.refresh(.repository("repo"), in: record)
      let deadline = ContinuousClock.now.advanced(by: .seconds(10))
      while await !cache.started, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(await cache.started)
      try await body(details, cache)
      details.stop()
      await details.waitForReads()
    } catch {
      await cache.release()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }
}

enum CompletePreloadCancellation: CaseIterable {
  case collapse, selection, invalidation
}

@MainActor private final class DiskDetailHistoryReader {
  let git: Git
  var blocked = false
  var failure: MonoDeckError?
  var failuresRemaining: Int?
  private(set) var calls = 0

  init(git: Git) { self.git = git }

  @Sendable func read(at path: URL, head: String, base: String) async throws -> [GitCommit] {
    calls += 1
    while blocked { try await Task.sleep(for: .milliseconds(10)) }
    if let failure, failuresRemaining.map({ $0 > 0 }) ?? true {
      if let remaining = failuresRemaining { failuresRemaining = remaining - 1 }
      throw failure
    }
    return try await git.commits(at: path, head: head, base: base, limit: nil)
  }
}

private final class DiskDetailGitCheckGate: @unchecked Sendable {
  private let condition = NSCondition()
  private var entered = false
  private var released = false
  var started: Bool {
    condition.lock()
    defer { condition.unlock() }
    return entered
  }
  var diagnostics: RepositoryReadDiagnostics {
    .init { [self] event in
      guard event.name == "command.git.rev-parse" else { return }
      condition.lock()
      defer { condition.unlock() }
      entered = true
      while !released { condition.wait() }
    }
  }
  func release() {
    condition.lock()
    defer { condition.unlock() }
    released = true
    condition.broadcast()
  }
}

private actor SuspendedDetailCache: RepositoryDetailCaching {
  let snapshot: GitDetailSnapshot
  private var continuation: CheckedContinuation<Void, Never>?
  private(set) var started = false
  private(set) var writes = 0

  init(snapshot: GitDetailSnapshot) { self.snapshot = snapshot }

  func loadDetail(for identity: ResourceDetailCacheIdentity) async -> GitDetailSnapshot? {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      started = true
    }
    return snapshot
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
  func saveDetail(_ value: GitDetailSnapshot, for identity: ResourceDetailCacheIdentity) async {
    writes += 1
  }
  func loadHistory(for key: RepositoryHistoryCacheKey) async -> RepositoryHistorySnapshot? { nil }
  func saveHistory(_ value: RepositoryHistorySnapshot, for key: RepositoryHistoryCacheKey) async {
    writes += 1
  }
  func invalidateDetail(for identity: ResourceDetailCacheIdentity) async {}
  func invalidateHistory(for repository: RepositoryCacheIdentity) async {}
}
