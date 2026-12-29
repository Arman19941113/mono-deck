import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct RepositoryReadSchedulingTests {
  @Test func completePreloadsHaveTheirOwnExpansionFreshnessAndActivationDoesNotEnqueueThem()
    async throws
  {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("cached")
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      now: { clock.now }, diagnostics: counts.diagnostics)
    let resource = Resource.group("cached")
    do {
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      await details.snapshotPreloadTask?.value
      #expect(counts.count("detail.preload.read") == 1)
      clock.advance(.seconds(29))
      details.setPreloadScope(in: record, including: [])
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      #expect(details.detailPreloadTask == nil && details.snapshotPreloadTask == nil)
      clock.advance(.seconds(1))
      details.activatePreload(in: record, including: [resource])
      await details.detailPreloadTask?.value
      details.drainPreload()
      #expect(details.snapshotPreloadTask == nil && counts.count("detail.preload.read") == 1)
      #expect(counts.count("sidebar.completed") == 2)
      details.setPreloadScope(in: record, including: [])
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      #expect(details.detailPreloadTask == nil)
      let expired = try #require(details.snapshotPreloadTask)
      await expired.value
      #expect(counts.count("detail.preload.read") == 2)
      details.invalidateStates(resources: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      await details.snapshotPreloadTask?.value
      #expect(counts.count("detail.preload.read") == 3)
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func expandingMemberRefreshesVisibleWorktreesAfterTerminalFetch(_ selected: Bool) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    for name in ["first", "second"] {
      try await fixture.prepareGroup(name, repositoryIDs: ["repo"])
    }
    let record = try fixture.service.store.load(fixture.root)
    let repository = Resource.repository("repo")
    let first = Resource.member(groupName: "first", repositoryID: "repo")
    let second = Resource.member(groupName: "second", repositoryID: "repo")
    let details = GitBrowserModel(service: fixture.service, defaults: try fixture.makeDefaults())
    details.onIdle = { [weak details] in details?.drainPreload() }
    func preload(_ visible: Set<Resource>) async throws {
      details.setPreloadScope(in: record, including: visible)
      details.drainPreload()
      try await eventually { !details.hasActiveReads }
    }
    if selected { details.refresh(repository, in: record) }
    try await preload([repository, first])
    #expect(details.behindStatus(for: repository) == nil && details.behindStatus(for: first) == nil)

    let git = fixture.service.git
    let source = fixture.directory.appending(path: "source")
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: source)
    _ = try await git.run(["push", fixture.remoteURL, "HEAD:main"], at: source)
    _ = try await git.run(["fetch", "origin"], at: record.repositoryDirectoryURL("repo"))
    try await preload([repository, first, second])
    #expect(details.behindStatus(for: second)?.count == 1)
    #expect(details.behindStatus(for: repository)?.count == 1)
    #expect(details.behindStatus(for: first)?.count == 1)
    if selected { #expect(details.detail.behindCommits?.count == 1) }
    details.stop()
    await details.waitForReads()
  }

  @Test(arguments: [false, true])
  func linkedWorktreesTrackMissingAndRestoredDefault(_ hasMatchingBranch: Bool) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let repository = Resource.repository("repo")
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let path = record.repositoryDirectoryURL("repo")
    let git = fixture.service.git
    if hasMatchingBranch {
      _ = try await git.run(["update-ref", "refs/remotes/origin/feature", "HEAD"], at: path)
    }
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: path)
    _ = try await git.run(["update-ref", "refs/remotes/origin/main", "HEAD"], at: path)

    let clock = RepositoryReadClock()
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), now: { clock.now })
    let rows: Set<Resource> = [repository, member]
    await details.activateAndWaitForPreload(in: record, including: rows)
    #expect(details.branchSummary(for: repository)?.base == "origin/main")
    #expect(details.behindStatus(for: member)?.count == 1)

    _ = try await git.run(["remote", "set-head", "origin", "-d"], at: path)
    details.refresh(member, in: record, trigger: .retry)
    await details.detailTask?.value
    await details.activateAndWaitForPreload(in: record, including: rows)
    #expect(details.branchSummary(for: repository)?.remote == "origin/main")
    #expect(details.branchSummary(for: repository)?.base == nil)
    if hasMatchingBranch { #expect(details.behindStatus(for: member) == nil) }

    // Restore the exact ref and tip from the member's last complete snapshot.
    _ = try await git.run(["remote", "set-head", "origin", "main"], at: path)
    details.refresh(repository, in: record, trigger: .retry)
    await details.detailTask?.value
    await details.activateAndWaitForPreload(in: record, including: rows)
    #expect(details.branchSummary(for: member)?.base == "origin/main")
    #expect(details.behindStatus(for: member)?.count == 1)
    details.stop()
    await details.waitForReads()
  }

  @Test(arguments: [false, true])
  func preloadFinishesWithWorktreeSpecificHistory(_ moveBaseDuringRead: Bool) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let path = record.repositoryDirectoryURL("repo")
    var git = fixture.service.git
    let upstream = try await git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "upstream"], at: path
    ).text
    let update = ["update-ref", "refs/remotes/origin/main", upstream]
    if !moveBaseDuringRead { _ = try await git.run(update, at: path) }
    git.runner.environment["GIT_GRAFT_FILE"] = "grafts"
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    try Data().write(to: record.memberURL("feature", "repo").appending(path: "grafts"))

    let counts = RepositoryReadCounts()
    let history = SchedulingHistoryReader(git: git)
    let details = GitBrowserModel(
      service: WorkspaceService(store: fixture.service.store, git: git),
      defaults: try fixture.makeDefaults(), readCommits: history.read,
      diagnostics: counts.diagnostics)
    let rows: Set<Resource> = [.repository("repo"), member]
    details.onIdle = { [weak details] in details?.drainPreload() }
    details.activatePreload(in: record, including: rows)
    do {
      try await history.waitForBothReads()
      try #require(await history.started == 2)
      if moveBaseDuringRead { _ = try await git.run(update, at: path) }
      await history.release()
      let expectedReads = moveBaseDuringRead ? 3 : 2
      try await eventually {
        !details.hasActiveReads || counts.count("detail.preload.read") > expectedReads
      }
      #expect(details.sidebarIndicatorsReady && !details.hasActiveReads)
      #expect(counts.count("detail.preload.read") == expectedReads)
      #expect(await history.started == 2 * expectedReads)
      for row in rows { #expect(details.behindStatus(for: row)?.count == 1) }
    } catch {
      await history.release()
      details.stop()
      await details.waitForReads()
      throw error
    }
    details.stop()
    await details.waitForReads()
  }

  @Test func activationTracksCheckedOutNamesAndSameNameRefsWithoutMovingHEAD() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let repository = Resource.repository("repo")
    let path = record.memberURL("feature", "repo")
    let git = fixture.service.git
    let upstream = try await git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "upstream"], at: path
    ).text
    let clock = RepositoryReadClock()
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), now: { clock.now })
    func activate() async {
      clock.advance(.seconds(10))
      await details.activateAndWaitForPreload(in: record, including: [repository, member])
    }
    await activate()
    #expect(details.branchSummary(for: member)?.remote == "origin/feature")
    #expect(details.branchSummary(for: repository)?.remote == "origin/main")
    #expect(details.branchSummary(for: repository)?.remoteOID == nil)
    #expect(details.behindStatus(for: member) == nil)

    _ = try await git.run(["switch", "-c", "topic/Pickup"], at: path)
    await activate()
    #expect(details.branchSummary(for: member)?.remote == "origin/topic/Pickup")
    let ref = "refs/remotes/origin/topic/Pickup"
    _ = try await git.run(["update-ref", ref, upstream], at: path)
    await activate()
    #expect(details.behindStatus(for: member)?.base == "origin/topic/Pickup")
    #expect(details.behindStatus(for: repository) == nil)
    _ = try await git.run(["update-ref", "-d", ref], at: path)
    await activate()
    #expect(details.behindStatus(for: member) == nil)
    #expect(details.branchSummary(for: member)?.remote == "origin/topic/Pickup")

    _ = try await git.run(["switch", "--detach"], at: path)
    await activate()
    #expect(details.branchSummary(for: member)?.detachedHeadShortOID != nil)
    #expect(details.branchSummary(for: member)?.remote == nil)
    _ = try await git.run(["switch", "-c", "(detached)"], at: path)
    await activate()
    #expect(details.branchSummary(for: member)?.remote == "origin/(detached)")
    #expect(details.branchSummary(for: member)?.detachedHeadShortOID == nil)
    details.invalidateStates(resources: [member])
    #expect(details.branchSummary(for: member) == nil)
    #expect(details.branchSummary(for: repository)?.base == "origin/main")
    details.stop()
    await details.waitForReads()
  }

  @Test func activationTracksRemoteConfigurationAndDefaultNamesAtTheSameTip() async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("feature")
    let record = try fixture.service.store.load(fixture.root)
    let group = Resource.group("feature")
    let git = fixture.service.git
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), now: { clock.now },
      diagnostics: counts.diagnostics)
    func activate() async {
      clock.advance(.seconds(10))
      await details.activateAndWaitForPreload(in: record, including: [group])
    }
    await activate()
    #expect(details.branchSummary(for: group)?.hasRemotes == false)

    _ = try await git.run(["remote", "add", "origin", fixture.remoteURL], at: fixture.root)
    _ = try await git.run(["commit", "--allow-empty", "-m", "upstream"], at: fixture.root)
    _ = try await git.run(["update-ref", "refs/remotes/origin/feature", "HEAD"], at: fixture.root)
    await activate()
    #expect(details.branchSummary(for: group)?.base == nil)
    #expect(details.behindStatus(for: group)?.base == "origin/feature")

    for name in ["main", "trunk"] {
      _ = try await git.run(
        ["update-ref", "refs/remotes/origin/\(name)", "HEAD"], at: fixture.root)
      _ = try await git.run(["remote", "set-head", "origin", name], at: fixture.root)
      await activate()
      #expect(details.branchSummary(for: group)?.base == "origin/\(name)")
      #expect(
        details.behindStatuses(for: group).map(\.base) == ["origin/\(name)", "origin/feature"])
    }

    // Removing only the configuration leaves all tracking refs in place.
    _ = try await git.run(["config", "--remove-section", "remote.origin"], at: fixture.root)
    await activate()
    #expect(details.branchSummary(for: group)?.hasRemotes == false)
    #expect(details.behindStatus(for: group) == nil)
    let reads = counts.count("detail.preload.read")
    await activate()
    #expect(counts.count("detail.preload.read") == reads)
    details.stop()
    await details.waitForReads()
  }

  @Test func activationClearsBehindArrowAfterUnshallowingWithoutMovingRefs() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let member = Resource.member(groupName: "feature", repositoryID: "repo")
    let context = try await fixture.service.prepareResourceRead(member, in: record)
    let git = fixture.service.git
    _ = try await git.run(["commit", "--allow-empty", "-m", "local"], at: context.path)
    let head = try #require(await git.oid("HEAD", at: context.path))
    let shallow = context.commonDirectory.appending(path: "shallow")
    // Hide the parent at origin/main until the shallow boundary is removed.
    try Data((head + "\n").utf8).write(to: shallow)
    let clock = RepositoryReadClock()
    let counts = RepositoryReadCounts()
    let details = GitBrowserModel(
      service: fixture.service, defaults: try fixture.makeDefaults(), now: { clock.now },
      diagnostics: counts.diagnostics)
    await details.activateAndWaitForPreload(in: record, including: [member])
    #expect(details.behindStatus(for: member)?.count == 1)
    clock.advance(.seconds(10))
    await details.activateAndWaitForPreload(in: record, including: [member])
    #expect(counts.count("detail.preload.read") == 1)

    try FileManager.default.removeItem(at: shallow)
    clock.advance(.seconds(10))
    await details.activateAndWaitForPreload(in: record, including: [member])
    #expect(details.state(for: member)?.available == true)
    #expect(details.behindStatus(for: member) == nil)
    details.stop()
    await details.waitForReads()
  }

  @Test func completePreloadsWaitForForegroundHistoryAndReadOneResourceAtATime() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    for name in ["first", "second"] {
      try await fixture.prepareGroup(name, repositoryIDs: ["repo"])
    }
    let record = try fixture.service.store.load(fixture.root)
    let resources: [Resource] = [
      .repository("repo"), .member(groupName: "first", repositoryID: "repo"),
      .member(groupName: "second", repositoryID: "repo"),
    ]
    for resource in resources {
      _ = try await fixture.service.git.run(
        ["commit", "--allow-empty", "-m", resource.id],
        at: record.rootURL.appending(path: resource.path))
    }
    let defaults = try fixture.makeDefaults()
    let history = SchedulingHistoryReader(git: fixture.service.git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: history.read)
    do {
      details.refresh(.repository("repo"), in: record)
      try await history.waitForBothReads()
      try #require(await history.started == 2)
      details.setPreloadScope(in: record, including: Set(resources))
      details.drainPreload()
      #expect(details.detailLoading && !details.snapshotLoading)
      #expect(details.detailPreloadTask == nil && details.snapshotPreloadTask == nil)
      await history.release()
      await details.detailTask?.value
      let selectedHead = try #require(details.detail.summary?.headOID)
      details.drainPreload()
      await details.detailPreloadTask?.value
      details.drainPreload()
      #expect(!details.sidebarIndicatorsReady)
      await details.snapshotPreloadTask?.value
      details.drainPreload()
      #expect(details.sidebarIndicatorsReady)
      #expect(await history.started == 6)
      #expect(await history.maximumConcurrentResources == 1)
      #expect(details.detail.summary?.headOID == selectedHead && details.pendingFailure == nil)
      details.refresh(.member(groupName: "second", repositoryID: "repo"), in: record)
      #expect(
        details.detail.uniqueCommits?.first?.subject
          == Resource.member(groupName: "second", repositoryID: "repo").id)
      #expect(details.sidebarIndicatorsReady)
      details.applyWorkspace(nil)
      #expect(!details.sidebarIndicatorsReady)
      details.stop()
      await details.waitForReads()
    } catch {
      await history.release()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func failedStatusReadsWaitForExpiryUnlessPathIdentityChanges() async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    var record = try fixture.service.store.load(fixture.root)
    let resource = Resource.group("missing")
    record.groups["missing"] = WorktreeGroup(branchName: "missing")
    try fixture.service.store.save(record)
    let defaults = try fixture.makeDefaults()
    let clock = RepositoryReadClock()
    let details = GitBrowserModel(service: fixture.service, defaults: defaults, now: { clock.now })
    do {
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      #expect(details.state(for: resource)?.available == false)
      details.setActive(false)
      details.drainPreload()
      #expect(!details.sidebarIndicatorsReady)
      details.setActive(true)
      details.drainPreload()
      await details.snapshotPreloadTask?.value
      details.drainPreload()
      #expect(details.sidebarIndicatorsReady)
      clock.advance(.seconds(29))
      details.setPreloadScope(in: record, including: [])
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      #expect(details.detailPreloadTask == nil && details.state(for: resource)?.available == false)
      clock.advance(.seconds(2))
      details.setPreloadScope(in: record, including: [])
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      #expect(details.state(for: resource)?.available == false)
      _ = try await fixture.service.git.run(
        ["worktree", "add", "-b", "missing", record.groupURL("missing").path], at: fixture.root)
      details.setPreloadScope(in: record, including: [])
      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      await details.detailPreloadTask?.value
      #expect(details.state(for: resource)?.available == true)
      details.stop()
      await details.waitForReads()
    } catch {
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func cancelledFollowupReadKeepsTheResourceInvalidatedForVisibleStatusChecks() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let resource = Resource.repository("repo")
    let path = record.repositoryDirectoryURL("repo")
    let blocked = fixture.directory.appending(path: "followup-blocked")
    let started = fixture.directory.appending(path: "followup-started")
    let hook = fixture.directory.appending(path: "followup-fsmonitor")
    try Data(
      """
      #!/bin/sh
      if [ -e "\(blocked.path)" ]; then
          : > "\(started.path)"
          trap 'exit 143' TERM INT
          while [ -e "\(blocked.path)" ]; do sleep 0.02; done
      fi
      printf 'test-token\\000/\\000'
      """.utf8
    ).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    try await fixture.service.git.configureFSMonitor(hook, at: path)
    let defaults = try fixture.makeDefaults()
    let clock = RepositoryReadClock()
    let history = SchedulingHistoryReader(git: fixture.service.git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: history.read, now: { clock.now })
    do {
      details.refresh(resource, in: record)
      try await history.waitForBothReads()
      try #require(await history.started == 2)
      try Data("new change".utf8).write(to: path.appending(path: "new.txt"))
      try Data().write(to: blocked)
      details.refresh(resource, in: record)
      await history.release()
      try await eventually { PathSafety.exists(started) }
      #expect(details.state(for: resource)?.dirty == false)
      details.refresh(nil, in: record)
      await details.waitForReads()
      try FileManager.default.removeItem(at: blocked)

      details.setPreloadScope(in: record, including: [resource])
      details.drainPreload()
      let retry = try #require(details.detailPreloadTask)
      await retry.value
      #expect(details.state(for: resource)?.dirty == true)
      details.drainPreload()
      #expect(details.detailPreloadTask == nil)
      details.stop()
      await details.waitForReads()
    } catch {
      await history.release()
      try? FileManager.default.removeItem(at: blocked)
      details.stop()
      await details.waitForReads()
      throw error
    }
  }

  @Test func unrelatedRegistrationChangesKeepCurrentReadsAndCompleteDetails() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    let history = SchedulingHistoryReader(git: fixture.service.git)
    let details = GitBrowserModel(
      service: fixture.service, defaults: defaults,
      readCommits: history.read)
    details.refresh(.repository("repo"), in: record)
    let reading = try #require(details.detailTask)
    do {
      try await history.waitForBothReads()
      #expect(await history.started == 2)
      try await fixture.prepareEmptyGroup("unrelated")
      let updated = try fixture.service.store.load(fixture.root)
      #expect(!details.applyWorkspace(updated))
      #expect(!reading.isCancelled)
      await history.release()
      await reading.value
      let head = try #require(details.detail.summary?.headOID)
      details.invalidate(resources: [.group("unrelated")])
      details.refresh(nil, in: updated)
      details.refresh(.repository("repo"), in: updated)
      #expect(details.detail.summary?.headOID == head && details.detail.uniqueCommits != nil)
      await details.detailTask?.value
      details.stop()
      await details.waitForReads()
    } catch {
      await history.release()
      details.stop()
      await details.waitForReads()
      throw error
    }
  }
}

private actor SchedulingHistoryReader {
  let git: Git
  private var blocked = true
  private(set) var started = 0
  private var activePaths: [String: Int] = [:]
  private(set) var maximumConcurrentResources = 0

  init(git: Git) { self.git = git }

  func waitForBothReads() async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while started < 2, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func release() { blocked = false }
  @Sendable func read(at path: URL, head: String, base: String) async throws -> [GitCommit] {
    started += 1
    activePaths[path.path, default: 0] += 1
    maximumConcurrentResources = max(maximumConcurrentResources, activePaths.count)
    defer {
      if activePaths[path.path] == 1 {
        activePaths.removeValue(forKey: path.path)
      } else {
        activePaths[path.path, default: 0] -= 1
      }
    }
    while blocked { try await Task.sleep(for: .milliseconds(10)) }
    return try await git.commits(at: path, head: head, base: base, limit: nil)
  }
}
