import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct ActivationReadSchedulingTests {
  @Test(arguments: [false, true])
  func onlyManualRefreshFetchesAndDiscoversANewDefault(_ fetchedInTerminal: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try f.service.store.load(f.root)
    let git = f.service.git
    let source = f.directory.appending(path: "source")
    let path = record.repositoryDirectoryURL("repo")
    let original = try #require(await git.oid("HEAD", at: path))
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: try f.makeDefaults(), now: { clock.now },
      diagnostics: counts.diagnostics)
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:main"], at: source)
    details.refresh(member, in: record)
    #expect(details.detailLoading && !details.manualRefreshLoading)
    await details.detailTask?.value
    clock.advance(.seconds(10))
    details.activate(member, in: record)
    await details.detailTask?.value
    #expect(counts.count("detail.fetch") == 0 && details.detail.summary?.baseOID == original)
    let repository = Resource.repository("repo")
    details.setPreloadScope(in: record, including: [repository, member])
    #expect(details.behindStatus(for: member) == nil)
    if fetchedInTerminal { _ = try await git.run(["fetch", "origin"], at: path) }
    details.refresh(member, in: record, trigger: .manual)
    #expect(details.manualRefreshLoading)
    await details.detailTask?.value
    #expect(!details.manualRefreshLoading && counts.count("detail.fetch") == 1)
    #expect(details.detail.behindCommits?.map(\.subject) == ["upstream"])
    #expect(details.behindStatus(for: member)?.count == 1)
    details.drainPreload()
    await details.snapshotPreloadTask?.value
    #expect(details.behindStatus(for: repository)?.base == "origin/main")
    #expect(details.behindStatus(for: repository)?.count == 1)
    _ = try await git.run(["push", f.remoteURL, "HEAD:trunk"], at: source)
    _ = try await git.run(
      ["symbolic-ref", "HEAD", "refs/heads/trunk"], at: f.directory.appending(path: "repo.git"))
    details.refresh(member, in: record, trigger: .manual)
    details.refresh(member, in: record, trigger: .manual)
    await details.detailTask?.value
    #expect(counts.count("detail.fetch") == 2 && details.detail.summary?.base == "origin/trunk")
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(details.detail.summary?.base == "origin/trunk" && counts.count("detail.fetch") == 2)
    #expect(try await git.oid("HEAD", at: path) == original)
    #expect(try await git.oid("HEAD", at: record.memberURL("feature", "repo")) == original)
    _ = try await git.run(["merge", "--ff-only", "origin/trunk"], at: path)
    details.refresh(repository, in: record)
    await details.detailTask?.value
    #expect(details.behindStatus(for: repository) == nil)
    #expect(details.behindStatus(for: member)?.base == "origin/trunk")
  }

  @Test func localRetrySkipsFetchAndFailedManualRefreshKeepsLocalChanges() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    try Data("pending".utf8).write(to: path.appending(path: "pending.txt"))
    try FileManager.default.moveItem(
      at: f.directory.appending(path: "repo.git"), to: f.directory.appending(path: "offline.git"))
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: try f.makeDefaults(), diagnostics: counts.diagnostics)
    let resource = Resource.repository("repo")
    details.refresh(resource, in: record)
    await details.detailTask?.value
    details.selectTab(.terminal)
    details.selectTab(.changes)
    await details.detailTask?.value
    details.refresh(resource, in: record, trigger: .retry)
    #expect(!details.manualRefreshLoading)
    await details.detailTask?.value
    #expect(counts.count("detail.fetch") == 0 && details.pendingFailure == nil)
    #expect(details.detail.changes?.map(\.path) == ["pending.txt"])
    details.refresh(resource, in: record, trigger: .manual)
    await details.detailTask?.value
    #expect(
      counts.count("detail.fetch") == 1 && details.failureForPresentation?.userInitiated == true)
    #expect(!details.manualRefreshLoading)
    #expect(details.detail.changes?.map(\.path) == ["pending.txt"])
  }

  @Test(arguments: [Resource.repository("repo"), Resource.group("feature")], [false, true])
  func startupMaintenanceOnlyRereadsDetailsAffectedByItsChanges(
    _ resource: Resource, _ changesWorkspaceGit: Bool
  ) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try f.service.store.load(f.root)
    let defaults = try f.makeDefaults()
    let installer = try f.makeCLIInstaller()
    let initial = AppModel(defaults: defaults, service: f.service, installer: installer)
    defaults.set(record.root, forKey: "workspace")
    initial.workspace.record = record
    await initial.workspace.maintainWorkspace()
    initial.workspace.selection = resource
    await initial.workspace.details.detailTask?.value
    await initial.workspace.stopReads()
    if changesWorkspaceGit {
      try FileManager.default.removeItem(at: f.root.appending(path: ".gitignore"))
    }

    let counts = RepositoryReadCounts()
    let reopened = AppModel(
      defaults: defaults, service: f.service, installer: installer, diagnostics: counts.diagnostics)
    #expect(await reopened.start() == false)
    await reopened.workspace.details.detailTask?.value
    #expect(reopened.workspace.canManage && reopened.workspace.detail.summary != nil)
    #expect(counts.count("detail.fetch") == 0)
    if changesWorkspaceGit && resource.kind == .group {
      #expect(counts.count("detail.read") >= 2)
    } else {
      #expect(counts.count("detail.read") == 1)
    }
    await reopened.workspace.stopReads()
  }

  @Test(arguments: ["none", "context", "invalidation"])
  func maintenancePauseOnlyRefreshesInvalidDetails(_ change: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let defaults = try f.makeDefaults()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults, diagnostics: counts.diagnostics)
    details.refresh(resource, in: record)
    await details.detailTask?.value
    do {
      details.pause(keepingCurrentDetail: true)
      switch change {
      case "context":
        _ = try await f.service.git.run(["config", "user.name", "Updated Author"], at: path)
      case "invalidation": details.invalidate(resources: [resource])
      default: break
      }
      #expect(!details.detailLoading && counts.count("detail.read") == 1)
      details.resume()
      if change == "none" {
        #expect(!details.detailLoading && counts.count("detail.read") == 1)
      } else {
        try await eventually { counts.count("detail.read") == 2 && !details.detailLoading }
      }
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func selectionReusesTenSecondDetailsWithoutExtendingFreshness(_ preloaded: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareEmptyGroup("other")
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let defaults = try f.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    do {
      if preloaded {
        details.setPreloadScope(in: record, including: [resource])
        details.drainPreload()
        await details.detailPreloadTask?.value
        details.drainPreload()
        await details.snapshotPreloadTask?.value
        #expect(counts.count("detail.preload.completed") == 1)
      } else {
        details.refresh(resource, in: record)
        await details.detailTask?.value
      }
      details.refresh(.group("other"), in: record)
      await details.detailTask?.value
      let reads = counts.count("detail.read")
      clock.advance(.milliseconds(9_999))
      details.refresh(resource, in: record)
      #expect(!details.snapshotLoading)
      await details.detailTask?.value
      #expect(details.detail.summary != nil && details.detail.uniqueCommits != nil)
      #expect(counts.count("detail.read") == reads && counts.count("detail.selection.hit") == 1)

      details.refresh(nil, in: record)
      clock.advance(.milliseconds(1))
      details.refresh(resource, in: record)
      let expired = try #require(details.detailTask)
      await expired.value
      #expect(counts.count("detail.read") == reads + 1)
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func explicitRefreshAndInvalidationBypassSelectionCooldown() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let resource = Resource.repository("repo")
    let defaults = try f.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    do {
      details.refresh(resource, in: record)
      await details.detailTask?.value
      details.refresh(nil, in: record)
      details.refresh(resource, in: record)
      #expect(details.detailTask == nil && counts.count("detail.selection.hit") == 1)

      try Data("tracked change".utf8).write(
        to: record.repositoryDirectoryURL("repo").appending(path: "README"))
      #expect(!details.hasActiveReads && details.detail.changes?.isEmpty == true)
      details.refresh(resource, in: record, trigger: .manual)
      await details.detailTask?.value
      #expect(counts.count("detail.read") == 2 && details.detail.changes?.map(\.path) == ["README"])
      details.refresh(nil, in: record)
      details.invalidate(resources: [resource])
      details.refresh(resource, in: record)
      let invalidated = try #require(details.detailTask)
      await invalidated.value
      #expect(counts.count("detail.read") == 3)
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func detailActivationReusesTenSecondResultsButExplicitRequestsBypassThem() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let defaults = try f.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    details.refresh(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(counts.count("detail.read") == 1)
    clock.advance(.seconds(9))
    details.activate(.repository("repo"), in: record)
    #expect(details.detailTask == nil && counts.count("detail.read") == 1)
    clock.advance(.seconds(1))
    details.activate(.repository("repo"), in: record)
    await details.detailTask?.value
    #expect(counts.count("detail.read") == 2)
    details.refresh(.repository("repo"), in: record, trigger: .manual)
    await details.detailTask?.value
    #expect(counts.count("detail.read") == 3)
    clock.advance(.seconds(120))
    await Task.yield()
    #expect(details.detailTask == nil && counts.count("detail.read") == 3)
    details.stop()
    await details.waitForReads()
  }

  @Test func activationTracksExternalFetchAndFastForwardOnCleanWorktrees() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try f.service.store.load(f.root)
    let path = record.repositoryDirectoryURL("repo")
    let source = f.directory.appending(path: "source")
    let git = f.service.git
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: try f.makeDefaults(), now: { clock.now },
      diagnostics: counts.diagnostics)
    let repository = Resource.repository("repo")
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    func activate() async {
      clock.advance(.seconds(10))
      await details.activateAndWaitForPreload(in: record, including: [repository, member])
    }
    await activate()
    #expect(details.behindStatus(for: repository) == nil)
    #expect(details.behindStatus(for: member) == nil)

    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", f.remoteURL, "HEAD:main"], at: source)
    _ = try await git.run(["fetch", "origin"], at: path)
    await activate()
    #expect(details.behindStatus(for: repository)?.count == 1)
    #expect(details.behindStatus(for: member)?.count == 1)

    _ = try await git.run(["merge", "--ff-only", "origin/main"], at: path)
    await activate()
    #expect(details.behindStatus(for: repository) == nil)
    #expect(details.behindStatus(for: member)?.count == 1)
    #expect(counts.count("detail.preload.read") == 5 && counts.count("detail.fetch") == 0)
    details.stop()
    await details.waitForReads()
  }

  @Test func removingOnlyRemoteClearsWorkspaceComparisonsAcrossGroupRoots() async throws {
    let f = try await Fixture(template: .emptyWorkspace)
    defer { f.remove() }
    try await f.prepareEmptyGroup("feature")
    try await f.prepareEmptyGroup("other")
    let record = try f.service.store.load(f.root)
    let git = f.service.git
    _ = try await git.run(["remote", "add", "origin", f.remoteURL], at: f.root)
    _ = try await git.run(["commit", "--allow-empty", "-m", "workspace update"], at: f.root)
    _ = try await git.run(["update-ref", "refs/remotes/origin/trunk", "HEAD"], at: f.root)
    _ = try await git.run(["remote", "set-head", "origin", "trunk"], at: f.root)
    let details = GitBrowserModel(service: f.service, defaults: try f.makeDefaults())
    let groups: Set<Resource> = [.group("feature"), .group("other")]
    await details.activateAndWaitForPreload(in: record, including: groups)
    for group in groups {
      #expect(details.behindStatus(for: group)?.base == "origin/trunk")
      #expect(details.behindStatus(for: group)?.count == 1)
    }

    _ = try await git.run(["remote", "remove", "origin"], at: f.root)
    details.refresh(.group("feature"), in: record, trigger: .manual)
    await details.detailTask?.value
    details.drainPreload()
    await details.snapshotPreloadTask?.value
    for group in groups {
      #expect(details.branchSummary(for: group)?.hasRemotes == false)
      #expect(details.behindStatus(for: group) == nil)
    }
    details.stop()
    await details.waitForReads()
  }

  @Test func sideActivationHasItsOwnFreshnessAndIdleDoesNotCreateRequests() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let defaults = try f.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    let resource = Resource.repository("repo")
    details.setPreloadScope(in: record, including: [resource])
    details.drainPreload()
    await details.detailPreloadTask?.value
    details.drainPreload()
    await details.snapshotPreloadTask?.value
    #expect(counts.count("sidebar.completed") == 1)
    clock.advance(.seconds(9))
    details.activatePreload(in: record, including: [resource])
    #expect(details.detailPreloadTask == nil)
    clock.advance(.seconds(1))
    details.activatePreload(in: record, including: [resource])
    await details.detailPreloadTask?.value
    #expect(counts.count("sidebar.completed") == 2)
    details.activate(resource, in: record)
    await details.detailTask?.value
    #expect(counts.count("detail.read") == 1)
    details.refresh(nil, in: record)
    details.activatePreload(in: record, including: [resource])
    #expect(details.detailPreloadTask == nil)
    clock.advance(.seconds(120))
    details.drainPreload()
    #expect(details.detailPreloadTask == nil && counts.count("sidebar.completed") == 2)
    details.stop()
    await details.waitForReads()
  }

  @Test func failedActivationChecksHaveACooldown() async throws {
    let f = try await Fixture(template: .emptyWorkspace)
    defer { f.remove() }
    var record = try f.service.store.load(f.root)
    record.groups["missing"] = WorktreeGroup(branchName: "missing")
    try f.service.store.save(record)
    let defaults = try f.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    let resource = Resource.group("missing")
    details.refresh(resource, in: record)
    await details.detailTask?.value
    #expect(details.detail.summaryError != nil && counts.count("detail.read") == 1)
    clock.advance(.seconds(9))
    details.activate(resource, in: record)
    #expect(details.detailTask == nil)
    clock.advance(.seconds(1))
    details.activate(resource, in: record)
    await details.detailTask?.value
    #expect(counts.count("detail.read") == 2)
    _ = try await f.service.git.run(
      ["worktree", "add", "-b", "missing", record.groupURL("missing").path], at: f.root)
    details.activate(resource, in: record)
    await details.detailTask?.value
    #expect(details.detail.summary != nil && counts.count("detail.read") == 3)
    details.stop()
    await details.waitForReads()
  }

  @Test func activationJoinsAnInFlightRead() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let record = try f.service.store.load(f.root)
    let defaults = try f.makeDefaults()
    let gate = ActivationHistoryGate()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: f.service, defaults: defaults,
      readCommits: { _, _, _ in
        await gate.read()
        return []
      }, diagnostics: counts.diagnostics)
    let resource = Resource.repository("repo")
    details.refresh(resource, in: record)
    do {
      try await eventually { await gate.started }
      details.activate(resource, in: record)
      details.activate(resource, in: record)
      await gate.release()
      await details.detailTask?.value
      #expect(counts.count("detail.read") == 1)
      details.stop()
      await details.waitForReads()
    } catch {
      await gate.release()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  private func eventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while await !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await condition())
  }
}

private actor ActivationHistoryGate {
  private var continuations: [CheckedContinuation<Void, Never>] = []
  private var released = false
  var started: Bool { !continuations.isEmpty }
  func read() async {
    if released { return }
    await withCheckedContinuation { continuations.append($0) }
  }
  func release() {
    released = true
    for continuation in continuations { continuation.resume() }
    continuations = []
  }
}
