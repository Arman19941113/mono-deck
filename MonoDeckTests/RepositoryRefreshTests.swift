import Darwin
import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct RepositoryRefreshTests {
  @Test func manualRefreshFollowsBothSourcesAcrossDefaultChangesAndRemoteDeletion() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", branchName: "topic/pickup", repositoryIDs: ["repo"])
    let record = try f.service.store.load(f.root)
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let path = record.memberURL("feature", "repo")
    let source = f.directory.appending(path: "source")
    let remote = f.directory.appending(path: "repo.git")
    let git = f.service.git
    let original = try #require(await git.oid("HEAD", at: path))
    _ = try await git.run(["commit", "--allow-empty", "-m", "base"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:main"], at: source)
    _ = try await git.run(["commit", "--allow-empty", "-m", "pickup"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:refs/heads/topic/pickup"], at: source)
    let trace = f.directory.appending(path: "refresh-trace")
    var traced = git
    traced.runner.environment["GIT_TRACE"] = trace.path
    let service = WorkspaceService(store: f.service.store, git: traced)
    let details = GitBrowserModel(service: service, defaults: try f.makeDefaults())
    func refresh() async throws -> Int {
      try Data().write(to: trace)
      details.refresh(member, in: record, trigger: .manual)
      await details.detailTask?.value
      #expect(details.pendingFailure == nil)
      return try String(contentsOf: trace, encoding: .utf8).split(separator: "\n").filter {
        $0.contains("built-in: git fetch ")
      }.count
    }

    #expect(try await refresh() == 2)
    #expect(details.detail.behindCommits?.map(\.subject) == ["base"])
    #expect(details.detail.remoteBehindCommits?.map(\.subject) == ["pickup", "base"])
    _ = try await git.run(["symbolic-ref", "HEAD", "refs/heads/topic/pickup"], at: remote)
    #expect(try await refresh() == 1)
    #expect(details.detail.summary?.base == "origin/topic/pickup")
    #expect(details.detail.behindCommits?.map(\.subject) == ["pickup", "base"])
    #expect(details.detail.remoteBehindCommits == nil)

    _ = try await git.run(["symbolic-ref", "HEAD", "refs/heads/main"], at: remote)
    _ = try await git.run(["update-ref", "-d", "refs/heads/topic/pickup"], at: remote)
    #expect(try await refresh() == 1)
    #expect(details.detail.summary?.base == "origin/main")
    #expect(details.detail.remoteBehindCommits == nil)
    #expect(try await git.oid("refs/remotes/origin/topic/pickup", at: path) == nil)
    #expect(try await git.oid("HEAD", at: path) == original)
  }

  @Test func missingDefaultDoesNotKeepDeletedRemoteBehind() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let git = f.service.git
    _ = try await git.run(["switch", "-c", "topic"], at: path)
    let original = try #require(await git.oid("HEAD", at: path))
    let stale = try await git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "removed"], at: path
    ).text
    _ = try await git.run(["update-ref", "refs/remotes/origin/topic", stale], at: path)
    let details = GitBrowserModel(service: f.service, defaults: try f.makeDefaults())
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.detail.remoteBehindCommits?.map(\.id) == [stale])

    _ = try await git.run(["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"], at: path)
    _ = try await git.run(
      ["symbolic-ref", "HEAD", "refs/heads/missing"], at: f.directory.appending(path: "repo.git"))
    details.refresh(resource, in: record, trigger: .manual)
    await details.detailTask?.value
    #expect(details.pendingFailure != nil)
    #expect(details.detail.remoteBehindCommits == nil)
    #expect(details.behindStatus(for: resource) == nil)
    #expect(try await git.oid("refs/remotes/origin/topic", at: path) == nil)
    #expect(try await git.oid("refs/remotes/origin/main", at: path) == original)
    #expect(try await git.oid("refs/heads/topic", at: path) == original)
  }

  @Test(arguments: [false, true])
  func failedSourceDoesNotBlockOtherRefreshOrFollowASymbolicAlias(_ failDefault: Bool)
    async throws
  {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    let source = f.directory.appending(path: "source")
    let git = f.service.git
    _ = try await git.run(["switch", "-c", "topic"], at: path)
    let original = try #require(await git.oid("HEAD", at: path))
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:main", "HEAD:topic"], at: source)
    let latest = try #require(await git.oid("HEAD", at: source))
    let alias = "refs/remotes/origin/" + (failDefault ? "main" : "topic")
    _ = try await git.run(["symbolic-ref", alias, "refs/heads/topic"], at: path)
    let context = try await f.service.prepareResourceRead(.repository("repo"), in: record)
    let summary = GitSummary(
      head: "topic", headOID: original, base: "origin/main", baseOID: original)
    let result = await f.service.refreshBranches(in: context, comparing: summary)
    #expect(result.needsRefresh)
    #expect((result.defaultError != nil) == failDefault)
    #expect((result.remoteError != nil) != failDefault)
    #expect(try await git.oid(failDefault ? "origin/topic" : "origin/main", at: path) == latest)
    if !failDefault {
      _ = try await git.run(
        ["update-ref", "-d", "refs/heads/topic"], at: f.directory.appending(path: "repo.git"))
      _ = await f.service.refreshBranches(in: context, comparing: summary)
    }
    #expect(try await git.run(["symbolic-ref", alias], at: path).text == "refs/heads/topic")
    #expect(try await git.oid("HEAD", at: path) == original)
  }

  @Test func failedNewDefaultIsReportedOnItsMatchingBranch() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    let remote = f.directory.appending(path: "repo.git")
    let git = f.service.git
    _ = try await git.run(["switch", "-c", "topic"], at: path)
    _ = try await git.run(["branch", "topic", "main"], at: remote)
    _ = try await git.run(["symbolic-ref", "HEAD", "refs/heads/topic"], at: remote)
    // A symbolic tracking ref makes the fetch fail after default branch discovery.
    _ = try await git.run(
      ["symbolic-ref", "refs/remotes/origin/topic", "refs/heads/topic"], at: path)
    let details = GitBrowserModel(service: f.service, defaults: try f.makeDefaults())
    details.refresh(.repository("repo"), in: record, trigger: .manual)
    await details.detailTask?.value
    #expect(details.detail.summary?.base == "origin/main")
    #expect(details.detail.behindCommitsError == nil)
    #expect(details.detail.remoteBehindCommitsError?.code == "invalid-remote-ref")
    #expect(details.pendingFailure?.error.message.contains("origin/topic") == true)
    #expect(details.pendingFailure?.keepsPreviousResult == false)
  }

  @Test func manualRefreshReportsRemoteFailureAlongsideMissingDefault() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    let git = f.service.git
    _ = try await git.run(["switch", "-c", "topic"], at: path)
    _ = try await git.run(["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"], at: path)
    try FileManager.default.moveItem(
      at: f.directory.appending(path: "repo.git"), to: f.directory.appending(path: "offline.git"))
    let details = GitBrowserModel(service: f.service, defaults: try f.makeDefaults())
    details.refresh(.repository("repo"), in: record, trigger: .manual)
    await details.detailTask?.value
    let failure = try #require(details.pendingFailure)
    #expect(failure.error.code == "base-unavailable")
    #expect(failure.error.message.contains("origin/topic"))
    #expect(details.detail.remoteBehindCommitsError != nil)
  }

  @Test func switchingSelectionCancelsFetchAfterPublishingLocalDetails() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareEmptyGroup("other")
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    let gate = try UpdateGate(f)
    try await gate.configure(path)
    try Data("pending".utf8).write(to: path.appending(path: "pending.txt"))
    let details = GitBrowserModel(service: gate.service, defaults: try f.makeDefaults())
    details.refresh(.repository("repo"), in: record, trigger: .manual)
    do {
      try await gate.waitForStarts(1)
      let fetching = try #require(details.detailTask)
      #expect(
        details.manualRefreshLoading && details.detail.changes?.map(\.path) == ["pending.txt"])
      details.refresh(.group("other"), in: record)
      #expect(!details.manualRefreshLoading)
      await fetching.value
      await details.detailTask?.value
      #expect(fetching.isCancelled && details.pendingFailure == nil)
      #expect(details.detail.summary?.head == "other" && !details.detailLoading)
    } catch {
      try? gate.releaseAll()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func cancelledMatchingQueryRefreshesComparisonsAfterDefaultFetch() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try f.service.store.load(f.root)
    let repository = Resource.repository("repo")
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let path = record.repositoryDirectoryURL("repo")
    let source = f.directory.appending(path: "source")
    let git = f.service.git
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:main"], at: source)
    let upstream = try #require(await git.oid("HEAD", at: source))
    let gate = try UpdateGate(f, blockMatchingQuery: true)
    try await gate.configure(path)
    let clock = RepositoryReadClock()
    let details = GitBrowserModel(
      service: gate.service, defaults: try f.makeDefaults(), now: { clock.now })
    await details.activateAndWaitForPreload(in: record, including: [repository])
    let original = try #require(details.branchSummary(for: repository)?.baseOID)
    #expect(original != upstream)

    details.refresh(member, in: record, trigger: .manual)
    do {
      try await gate.waitForStarts(1)
      try #require(await git.oid("refs/remotes/origin/main", at: path) == upstream)
      #expect(details.detail.summary?.baseOID == original)
      details.refresh(nil, in: record)
      await details.waitForReads()
      #expect(details.detail.summary == nil && details.pendingFailure == nil)

      details.refresh(member, in: record)
      await details.detailTask?.value
      #expect(details.detail.behindCommits?.map(\.id) == [upstream])
      await details.activateAndWaitForPreload(in: record, including: [repository])
      #expect(details.behindStatus(for: repository)?.count == 1)
    } catch {
      try? gate.releaseAll()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func cancelledBackgroundScanDrainsBeforeStopOrWrites(_ startsWrite: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let copies = ["slow", "cached"].map {
      Repository(url: "https://mono-deck-test.invalid/\($0).git")
    }
    let record = try await f.prepareRepositoryCopies(copies)
    let cachedFile = record.repositoryDirectoryURL("cached").appending(path: "pending.txt")
    try Data("before cancellation".utf8).write(to: cachedFile)
    let probe = f.directory.appending(path: "preload-drain-probe")
    try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)
    let hook = probe.appending(path: "fsmonitor")
    try Data(
      """
      #!/bin/sh
      printf 'read\\n' >> "$MONO_DECK_PRELOAD_DRAIN_PROBE/reads"
      finish() {
          trap '' TERM INT
          : > "$MONO_DECK_PRELOAD_DRAIN_PROBE/cancelling"
          while [ ! -e "$MONO_DECK_PRELOAD_DRAIN_PROBE/release" ]; do sleep 0.02; done
          : > "$MONO_DECK_PRELOAD_DRAIN_PROBE/finished"
          exit 143
      }
      trap finish TERM INT
      echo $$ > "$MONO_DECK_PRELOAD_DRAIN_PROBE/pid"
      : > "$MONO_DECK_PRELOAD_DRAIN_PROBE/started"
      while [ ! -e "$MONO_DECK_PRELOAD_DRAIN_PROBE/release" ]; do sleep 0.02; done
      printf 'test-token\\000/\\000'
      """.utf8
    ).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await f.service.git.configureFSMonitor(hook, at: record.repositoryDirectoryURL("slow"))
    var runner = f.service.git.runner
    runner.environment["MONO_DECK_PRELOAD_DRAIN_PROBE"] = probe.path
    let service = WorkspaceService(store: f.service.store, git: Git(runner: runner))
    let defaults = try f.makeDefaults()
    defaults.set(record.root, forKey: "workspace")
    let model = AppModel(defaults: defaults, service: service)
    model.workspace.record = record
    model.workspace.details.cache(
      .init(resource: .repository("slow"), available: true, dirty: false))
    model.workspace.details.cache(
      .init(resource: .repository("cached"), available: true, dirty: false))
    let state = DrainWaitState()
    var background: Task<Void, Never>?
    var waiting: Task<Void, Never>?
    var operation: Task<Void, Never>?
    do {
      model.workspace.selection = .repository("repo")
      try await eventually { !model.workspace.detailLoading }
      model.workspace.details.invalidate(resources: [.repository("slow"), .repository("cached")])
      model.workspace.setVisibleResources(Set(record.registeredResources), in: record.root)
      let scanning = try #require(model.workspace.detailPreloadTask)
      background = scanning
      try await eventually {
        PathSafety.exists(probe.appending(path: "started"))
          && model.workspace.state(for: .repository("cached"))?.dirty == true
      }
      let pidText = try String(contentsOf: probe.appending(path: "pid"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let helperPID = try #require(Int32(pidText))
      try Data("foreground".utf8).write(
        to: record.repositoryDirectoryURL("repo").appending(path: "new.txt"))
      model.workspace.refreshDetail()
      try await eventually { PathSafety.exists(probe.appending(path: "cancelling")) }
      try await eventually { model.workspace.detail.changes?.map(\.path) == ["new.txt"] }
      #expect(background?.isCancelled == true && model.workspace.detailPreloadTask == nil)
      #expect(model.workspace.state(for: .repository("slow"))?.dirty == false)
      try Data("latest".utf8).write(
        to: record.repositoryDirectoryURL("slow").appending(path: "late.txt"))
      try FileManager.default.removeItem(at: cachedFile)
      model.workspace.cancelDetailPreload()
      model.workspace.cancelDetailPreload()
      model.workspace.details.invalidate(resources: [.repository("slow"), .repository("cached")])
      model.workspace.startDetailPreload()
      #expect(model.workspace.detailPreloadTask == nil)
      #expect(
        try String(contentsOf: probe.appending(path: "reads"), encoding: .utf8).split(
          separator: "\n"
        ).count == 1)

      if startsWrite {
        model.management.run { _, root, _ in
          await MainActor.run {
            state.writeStarted = true
            state.writeStartedAfterCleanup =
              PathSafety.exists(probe.appending(path: "finished")) && kill(helperPID, 0) != 0
          }
          return OperationResult(
            command: BranchUpdateCommand.fromDefaultBranch.rawValue, workspace: root.path,
            status: .success)
        }
        let writing = try #require(model.operation)
        operation = writing
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.busy && !state.writeStarted)
      } else {
        waiting = Task {
          state.waitingStarted = true
          await model.workspace.stopReads()
          state.completed = true
        }
        try await eventually { state.waitingStarted }
        #expect(!state.completed && model.workspace.details.hasActiveReads)
      }
      #expect(kill(helperPID, 0) == 0 && !PathSafety.exists(probe.appending(path: "finished")))
      try Data().write(to: probe.appending(path: "release"))
      await background?.value
      await waiting?.value
      await operation?.value
      #expect(PathSafety.exists(probe.appending(path: "finished")) && kill(helperPID, 0) != 0)
      if startsWrite {
        #expect(state.writeStarted && state.writeStartedAfterCleanup)
      } else {
        #expect(state.completed && !model.workspace.details.hasActiveReads)
        model.workspace.resumeAfterFailedQuit()
      }
      try await eventually {
        model.workspace.state(for: .repository("slow"))?.dirty == true
          && model.workspace.state(for: .repository("cached"))?.dirty == false
      }
      await model.workspace.stopReads()
    } catch {
      try? Data().write(to: probe.appending(path: "release"))
      await background?.value
      await waiting?.value
      await operation?.value
      await model.workspace.stopReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func detailsPublishTogetherAfterBothHistoryReads(_ blocksAhead: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let base = try #require(await f.service.git.oid("HEAD", at: path))
    _ = try await f.service.git.run(["commit", "--allow-empty", "-m", "first"], at: path)
    let first = try #require(await f.service.git.oid("HEAD", at: path))
    let gate = HistoryReadGate(git: f.service.git)
    gate.blockedHead = blocksAhead ? first : base
    let defaults = try f.makeDefaults()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      readCommits: gate.read)
    details.cache(.init(resource: resource, available: true, dirty: false))
    details.refresh(resource, in: record)
    do {
      try await eventually {
        gate.started.contains(gate.blockedHead!)
          && gate.completed.contains(blocksAhead ? base : first)
      }
      #expect(details.detail.changes == nil && details.detail.summary == nil)
      #expect(
        details.detail.uniqueCommits == nil && details.detail.behindCommits == nil
          && details.detailLoading)
      gate.blockedHead = nil
      try await settle(details)
      #expect(details.detail.changes?.isEmpty == true && details.detail.summary?.headOID == first)
      #expect(
        details.detail.uniqueCommits?.map(\.subject) == ["first"]
          && details.detail.behindCommits?.isEmpty == true)

      _ = try await f.service.git.run(["checkout", "-b", "feature"], at: path)
      _ = try await f.service.git.run(["commit", "--allow-empty", "-m", "second"], at: path)
      let second = try #require(await f.service.git.oid("HEAD", at: path))
      try Data("edit".utf8).write(to: path.appending(path: "new.txt"))
      gate.started = []
      gate.completed = []
      gate.blockedHead = blocksAhead ? second : base
      var idleNotified = false
      details.onIdle = { idleNotified = true }
      details.refresh(resource, in: record)
      let reading = try #require(details.detailTask)
      try await eventually {
        gate.started.contains(gate.blockedHead!)
          && gate.completed.contains(blocksAhead ? base : second)
      }
      #expect(!idleNotified && !details.snapshotLoading && details.detailLoading)
      #expect(details.detail.changes?.isEmpty == true && details.detail.summary?.head == "main")
      #expect(
        details.detail.summary?.headOID == first
          && details.detail.uniqueCommits?.map(\.subject) == ["first"])
      try Data("during history".utf8).write(to: path.appending(path: "last.txt"))
      details.refresh(resource, in: record)
      #expect(!reading.isCancelled)
      gate.blockedHead = nil
      await reading.value
      try await settle(details)
      #expect(idleNotified)
      #expect(details.detail.changes?.map(\.path) == ["last.txt", "new.txt"])
      #expect(
        details.detail.summary?.head == "feature" && details.detail.summary?.headOID == second)
      #expect(
        details.detail.uniqueCommits?.map(\.subject) == ["second", "first"]
          && details.detail.behindCommits?.isEmpty == true)
      details.stop()
      await details.waitForReads()
    } catch {
      gate.blockedHead = nil
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func cancelledHistoryCannotPublishPartialDetailsOrErrors(_ switchesSelection: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let head = try #require(await f.service.git.oid("HEAD", at: path))
    let gate = HistoryReadGate(git: f.service.git)
    gate.blockedHead = head
    let defaults = try f.makeDefaults()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      readCommits: gate.read)
    details.refresh(resource, in: record)
    do {
      try await eventually { gate.started.contains(head) }
      let reading = try #require(details.detailTask)
      var waiterStarted = false
      var waiterFinished = false
      let waiter = Task {
        waiterStarted = true
        await details.waitForDetail()
        waiterFinished = true
      }
      try await eventually { waiterStarted }
      #expect(!waiterFinished)
      waiter.cancel()
      try await eventually { waiterFinished }
      await waiter.value
      #expect(!reading.isCancelled && details.detailLoading)
      if switchesSelection {
        details.refresh(nil, in: record)
      } else {
        details.pause()
        await details.waitForReads()
      }
      await reading.value
      #expect(reading.isCancelled && !details.detailLoading && details.pendingFailure == nil)
      #expect(
        details.detail.changes == nil && details.detail.summary == nil
          && details.detail.uniqueCommits == nil)
      gate.blockedHead = nil
      if switchesSelection { details.refresh(resource, in: record) } else { details.resume() }
      try await settle(details)
      #expect(details.detail.summary?.headOID == head && details.detail.changes?.isEmpty == true)
      #expect(
        details.detail.uniqueCommits?.isEmpty == true
          && details.detail.behindCommits?.isEmpty == true)
      details.stop()
      await details.waitForReads()
    } catch {
      gate.blockedHead = nil
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func activationRefreshesSelectionWithoutWaitingForBackgroundInspection() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let slow = Repository(url: "https://mono-deck-test.invalid/slow.git")
    let record = try await f.prepareRepositoryCopies([slow])
    let (git, probe) = try await f.makeBlockedFSMonitor(at: record.repositoryDirectoryURL("slow"))
    let service = WorkspaceService(store: f.service.store, git: git)
    let defaults = try f.makeDefaults()
    defaults.set(record.root, forKey: "workspace")
    var now = ContinuousClock.now
    let model = AppModel(
      defaults: defaults, service: service,
      toolService: ExternalTools(applicationURL: { _ in nil }, openURL: { _, _ in }),
      now: { now })
    model.workspace.record = record
    model.workspace.details.cache(
      .init(resource: .repository("slow"), available: true, dirty: false))
    model.workspace.selection = .repository("repo")
    do {
      try await eventually { !model.workspace.details.snapshotLoading }
      model.workspace.details.invalidate(resources: [.repository("slow")])
      model.workspace.setVisibleResources(Set(record.registeredResources), in: record.root)
      try await eventually { PathSafety.exists(probe.appending(path: "started")) }
      try Data("background".utf8).write(
        to: record.repositoryDirectoryURL("slow").appending(path: "slow.txt"))
      try Data("latest".utf8).write(
        to: record.repositoryDirectoryURL("repo").appending(path: "new.txt"))
      now = now.advanced(by: .seconds(10))
      await model.activate()
      try await eventually { model.workspace.detail.changes?.map(\.path) == ["new.txt"] }
      #expect(!PathSafety.exists(probe.appending(path: "release")))
      let operation = try #require(model.operations.begin(.management))
      try Data("while busy".utf8).write(
        to: record.repositoryDirectoryURL("repo").appending(path: "busy.txt"))
      await model.activate()
      #expect(model.workspace.details.detailTask == nil)
      model.operations.finish(operation)
      try await eventually {
        model.workspace.detail.changes?.map(\.path) == ["busy.txt", "new.txt"]
      }
      try Data().write(to: probe.appending(path: "release"))
      try await eventually { model.workspace.state(for: .repository("slow"))?.dirty == true }
      await model.workspace.stopReads()
    } catch {
      try? Data().write(to: probe.appending(path: "release"))
      await model.workspace.stopReads()
      throw error
    }
  }

  @Test func refreshesDuringReadAreCoalescedWithoutCancellingTheRunningRead() async throws {
    let f = try await Fixture(template: .emptyWorkspace)
    defer { f.remove() }
    try await f.prepareEmptyGroup("feature")
    let record = try f.service.store.load(f.root)
    let probe = f.directory.appending(path: "refresh-probe")
    try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: false)
    var runner = f.service.git.runner
    runner.environment["MONO_DECK_REFRESH_PROBE"] = probe.path
    let service = WorkspaceService(store: f.service.store, git: Git(runner: runner))
    let defaults = try f.makeDefaults()
    let details = GitBrowserModel(service: service, defaults: defaults)
    details.refresh(.group("feature"), in: record)
    try await settle(details)
    let hook = probe.appending(path: "fsmonitor")
    try Data(
      """
      #!/bin/sh
      printf 'read\\n' >> "$MONO_DECK_REFRESH_PROBE/reads"
      : > "$MONO_DECK_REFRESH_PROBE/started"
      trap 'exit 143' TERM INT
      while [ ! -e "$MONO_DECK_REFRESH_PROBE/release" ]; do sleep 0.02; done
      printf 'test-token\\000/\\000'
      """.utf8
    ).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await service.git.configureFSMonitor(hook, at: record.rootURL)
    details.refresh(.group("feature"), in: record)
    let reading = try #require(details.detailTask)
    do {
      try await eventually { PathSafety.exists(probe.appending(path: "started")) }
      try Data("latest".utf8).write(to: record.groupURL("feature").appending(path: "new.txt"))
      for _ in 0..<10 { details.refresh(.group("feature"), in: record, trigger: .manual) }
      #expect(!reading.isCancelled)
      try Data().write(to: probe.appending(path: "release"))
      await reading.value
      try await settle(details)
      #expect(details.detail.changes?.map(\.path) == ["new.txt"])
      let reads = try String(contentsOf: probe.appending(path: "reads"), encoding: .utf8).split(
        separator: "\n")
      #expect(reads.count == 2)
      details.stop()
      await details.waitForReads()
    } catch {
      try? Data().write(to: probe.appending(path: "release"))
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func inactiveAndBusyRefreshesWaitUntilReadsResume() async throws {
    let f = try await Fixture(template: .emptyWorkspace)
    defer { f.remove() }
    try await f.prepareEmptyGroup("feature")
    let record = try f.service.store.load(f.root)
    let defaults = try f.makeDefaults()
    let details = GitBrowserModel(service: f.service, defaults: defaults)
    details.refresh(.group("feature"), in: record)
    try await settle(details)
    details.setActive(false)
    try Data("edit".utf8).write(to: record.groupURL("feature").appending(path: "new.txt"))
    details.refresh(.group("feature"), in: record, trigger: .manual)
    #expect(details.detailTask == nil && details.detail.changes?.isEmpty == true)
    details.setActive(true)
    try await settle(details)
    #expect(details.detail.changes?.map(\.path) == ["new.txt"])
    details.pause()
    await details.waitForReads()
    try Data("busy".utf8).write(to: record.groupURL("feature").appending(path: "busy.txt"))
    details.refresh(.group("feature"), in: record)
    #expect(details.detailTask == nil)
    details.resume()
    try await settle(details)
    #expect(details.detail.changes?.map(\.path) == ["busy.txt", "new.txt"])
    details.stop()
    await details.waitForReads()
  }

  private func settle(_ details: GitBrowserModel) async throws {
    try await eventually { !details.detailLoading && details.detailTask == nil }
  }
}

@MainActor private final class DrainWaitState {
  var waitingStarted = false
  var completed = false
  var writeStarted = false
  var writeStartedAfterCleanup = false
}

@MainActor private final class HistoryReadGate {
  let git: Git
  var blockedHead: String?
  var started = Set<String>()
  var completed = Set<String>()
  init(git: Git) { self.git = git }
  @Sendable func read(at path: URL, head: String, base: String) async throws -> [GitCommit] {
    started.insert(head)
    while blockedHead == head { try await Task.sleep(for: .milliseconds(10)) }
    let commits = try await git.commits(at: path, head: head, base: base, limit: nil)
    completed.insert(head)
    return commits
  }
}
