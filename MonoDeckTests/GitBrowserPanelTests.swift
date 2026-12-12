import Foundation
import MonoDeckCore
import Testing

@testable import MonoDeck

@MainActor struct GitBrowserPanelTests {
  @Test func refreshingInTerminalAndReturningToChangesReadsTheCurrentWorktree() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let resource = Resource.member(groupName: "feature", repositoryID: "repo")
    let worktree = record.memberURL("feature", "repo")
    let git = fixture.service.git
    _ = try await git.run(["commit", "--allow-empty", "-m", "Base advance"], at: worktree)
    _ = try await git.run(["update-ref", "refs/remotes/origin/main", "HEAD"], at: worktree)

    let defaults = try #require(UserDefaults(suiteName: fixture.directory.lastPathComponent))
    let details = GitBrowserModel(service: fixture.service, defaults: defaults)
    details.refresh(resource, in: record)
    details.selectTab(.terminal)
    await details.waitForDetail()
    let oldHead = try #require(details.detail.summary?.headOID)
    #expect(details.detail.summary?.head == "feature")
    #expect(details.detail.behindCommits?.isEmpty == true)

    _ = try await git.run(["switch", "-c", "other", "HEAD^"], at: worktree)
    details.refresh(resource, in: record, userInitiated: true)
    await details.waitForDetail()

    #expect(details.selectedTab == .terminal)
    #expect(details.detail.summary?.head == "other")
    #expect(details.detail.summary?.headOID != oldHead)
    #expect(details.detail.behindCommits?.map(\.id) == [oldHead])
    #expect(details.detail.commitsPanel(loading: false).count == 0)

    try Data("new file".utf8).write(to: worktree.appending(path: "from-terminal.txt"))
    details.selectTab(.changes)
    await details.waitForDetail()
    #expect(details.detail.changes?.map(\.path) == ["from-terminal.txt"])
    #expect(details.detail.changesPanel(loading: false).count == 1)
  }

  @Test func failedReadsDoNotLookLikeEmptyPanels() {
    let summary = GitSummary(head: "feature", headOID: "head", base: "origin/main", baseOID: "base")
    var detail = GitBrowserState(summary: summary, changes: [], uniqueCommits: [])
    detail.comparisonError = MonoDeckError("behind-failed", "Could not read behind commits.")
    guard case .empty = detail.changesPanel(loading: false),
      case .empty("origin/main") = detail.commitsPanel(loading: false)
    else {
      Issue.record("A failed behind read must not hide successful changes and ahead results.")
      return
    }

    detail.changesError = MonoDeckError("changes-failed", "Could not read changes.")
    detail.uniqueCommitsError = MonoDeckError("ahead-failed", "Could not read unique commits.")
    let changes = detail.changesPanel(loading: false)
    let commits = detail.commitsPanel(loading: false)
    guard case .unavailable(let changesError) = changes,
      case .unavailable(let commitsError) = commits
    else {
      Issue.record("Failed reads must take precedence over empty results.")
      return
    }
    #expect(changesError?.code == "changes-failed")
    #expect(commitsError?.code == "ahead-failed")
    #expect(changes.count == nil && commits.count == nil)
  }

  @Test func noRemoteDoesNotLookLikeAnEmptyCommitComparison() {
    let summary = GitSummary(head: "feature", headOID: "head", hasRemotes: false)
    let detail = GitBrowserState(summary: summary, uniqueCommits: [])
    let commits = detail.commitsPanel(loading: false)
    guard case .baseUnavailable(let actual) = commits else {
      Issue.record("A worktree without a base must show the base-unavailable state.")
      return
    }
    #expect(actual == summary)
    #expect(commits.count == nil)
  }
}
