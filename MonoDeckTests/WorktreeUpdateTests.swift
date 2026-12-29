import Foundation
import Testing

@testable import MonoDeckCore

struct WorktreeUpdateTests {
  @Test(
    arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch], [false, true])
  func groupRootRequiresOriginEvenWhenWorkspaceBranchHasAdvanced(
    _ action: BranchUpdateCommand, _ hasFetchRefspec: Bool
  ) async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("feature")
    var git = fixture.service.git
    let group = fixture.root.appending(path: "worktrees/feature")
    let before = try #require(await git.oid("HEAD", at: group))
    _ = try await writeCommit("notes", content: "workspace-only commit", at: fixture.root, git: git)
    if hasFetchRefspec {
      _ = try await git.run(
        ["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], at: fixture.root)
    }
    let trace = fixture.directory.appending(path: "git-trace")
    git.runner.environment["GIT_TRACE"] = trace.path
    let service = WorkspaceService(store: fixture.service.store, git: git)

    let result = await service.updateBranches(at: fixture.root, command: action, scope: .worktrees)
    let item = try #require(result.items.first)
    #expect(item.status == .skipped && item.reasonCode == "remote-unavailable", "\(item)")
    #expect(item.effects.isEmpty)
    #expect(try await git.oid("HEAD", at: group) == before)
    let commands = try String(contentsOf: trace, encoding: .utf8)
    #expect(
      !commands.contains("built-in: git fetch ") && !commands.contains("built-in: git ls-remote "))
  }

  @Test(arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch])
  func groupRootUsesTheSelectedRemoteBranch(_ action: BranchUpdateCommand) async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("feature")
    let git = fixture.service.git
    let root = fixture.root
    let group = root.appending(path: "worktrees/feature")
    let defaultTip = try await commit(at: root, git: git)
    try await publishWorkspaceDefault(fixture, branch: "trunk", tip: defaultTip)
    let taskTip = try await writeCommit("notes", content: "remote task notes", at: root, git: git)
    _ = try await git.run(["push", "origin", "HEAD:refs/heads/feature"], at: root)
    let trackingRef = "refs/remotes/origin/feature"
    _ = try await git.run(["update-ref", "-d", trackingRef], at: root)
    try #require(await git.oid(trackingRef, at: root) == nil)
    let localTip = try await writeCommit(
      "notes", content: "workspace-only notes", at: root, git: git)

    let result = await fixture.service.updateBranches(at: root, command: action, scope: .worktrees)
    let item = try #require(result.items.first)
    #expect(item.status == .success && item.effects.contains { $0.action == "fast-forward" })
    #expect(
      item.data?["base"] == (action == .fromDefaultBranch ? "origin/trunk" : "origin/feature"))
    #expect(
      try await git.oid("HEAD", at: group) == (action == .fromDefaultBranch ? defaultTip : taskTip))
    #expect(
      try await git.oid(trackingRef, at: root)
        == (action == .fromMatchingRemoteBranch ? taskTip : nil))
    #expect(try await git.oid("HEAD", at: root) == localTip)
    let repeated = await fixture.service.updateBranches(
      at: root, command: action, scope: .worktrees)
    #expect(repeated.status == .success && !repeated.hasEffects)
    #expect(repeated.items.first?.data?["disposition"] == "up-to-date")
  }

  @Test(arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch])
  func updatesOnlyTheRequestedGroupAndItsMembers(_ action: BranchUpdateCommand) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", branchName: "topic", repositoryIDs: ["repo"])
    try await fixture.prepareGroup("feature-2", repositoryIDs: ["repo"])
    let git = fixture.service.git
    let record = try fixture.service.store.load(fixture.root)
    let other = record.memberURL("feature-2", "repo")
    let before = try #require(await git.oid("HEAD", at: other))
    let source = fixture.directory.appending(path: "source")
    let incoming = try await writeCommit("README", content: "new tip", at: source, git: git)
    let branches = action == .fromMatchingRemoteBranch ? ["topic", "feature-2"] : ["main"]
    _ = try await git.run(
      ["push", fixture.remoteURL] + branches.map { "HEAD:refs/heads/\($0)" }, at: source)

    let missing = await fixture.service.updateBranches(
      at: fixture.root, command: action, scope: .group("missing"))
    #expect(missing.status == .failed && missing.reasonCode == "target-not-configured")
    let result = await fixture.service.updateBranches(
      at: fixture.root, command: action, scope: .group("feature"))
    #expect(
      result.items.map(\.resource) == [
        .group("feature"), .member(groupName: "feature", repositoryID: "repo"),
      ])
    #expect(try await git.oid("HEAD", at: record.memberURL("feature", "repo")) == incoming)
    #expect(try await git.oid("HEAD", at: other) == before)
  }

  @Test func aSingleGroupRootAndMemberNeverExpandToTheWholeGroup() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("task", branchName: "topic", repositoryIDs: ["repo"])
    let git = f.service.git
    let record = try f.service.store.load(f.root)
    let member = record.memberURL("task", "repo")
    let original = try #require(await git.oid("HEAD", at: member))
    let groupTip = try await commit(at: f.root, git: git)
    try await publishWorkspaceDefault(f, tip: groupTip)
    let source = f.directory.appending(path: "source")
    let incoming = try await commit(at: source, git: git)
    _ = try await git.run(["push", f.remoteURL, "\(incoming):refs/heads/main"], at: source)

    let rootOnly = await f.service.updateBranches(
      at: f.root, command: .fromDefaultBranch, scope: .single(.group("task")),
      expectedBranch: "topic", expectedSource: "origin/main", expectedRecord: record)
    #expect(rootOnly.items.map(\.resource) == [.group("task")])
    #expect(try await git.oid("HEAD", at: record.groupURL("task")) == groupTip)
    #expect(try await git.oid("HEAD", at: member) == original)

    let missing = Resource.member(groupName: "other", repositoryID: "repo")
    let invalid = await f.service.updateBranches(
      at: f.root, command: .fromDefaultBranch, scope: .single(missing))
    #expect(invalid.status == .failed && invalid.reasonCode == "target-not-configured")
    #expect(invalid.items.map(\.resource) == [missing] && !invalid.hasEffects)
    let resource = Resource.member(groupName: "task", repositoryID: "repo")
    var staleRecord = record
    staleRecord.groups["task"]?.createdAt = "previous"
    let stale = await f.service.updateBranches(
      at: f.root, command: .fromDefaultBranch, scope: .single(resource), expectedRecord: staleRecord
    )
    #expect(stale.items.first?.reasonCode == "worktree-changed" && !stale.hasEffects)
    #expect(try await git.oid("HEAD", at: member) == original)
    let memberOnly = await f.service.updateBranches(
      at: f.root, command: .fromDefaultBranch, scope: .single(resource),
      expectedBranch: "topic", expectedSource: "origin/main", expectedRecord: record)
    #expect(memberOnly.items.map(\.resource) == [resource])
    #expect(try await git.oid("HEAD", at: member) == incoming)
    #expect(try await git.oid("HEAD", at: record.repositoryDirectoryURL("repo")) == original)
  }

  @Test(arguments: ["dirty", "staged", "untracked", "detached", "operation", "invalid-index"])
  func unsafeMemberIsNotModified(_ scenario: String) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let git = fixture.service.git
    let member = record.memberURL("feature", "repo")
    let original = try #require(await git.oid("HEAD", at: member))
    let gitDirectory = URL(
      fileURLWithPath: try await git.run(["rev-parse", "--absolute-git-dir"], at: member).text)
    switch scenario {
    case "dirty", "staged", "untracked":
      let file = scenario == "untracked" ? "new" : "README"
      try Data("local edit\n".utf8).write(to: member.appending(path: file))
      if scenario == "staged" { _ = try await git.run(["add", file], at: member) }
    case "detached": _ = try await git.run(["switch", "--detach"], at: member)
    case "operation":
      try Data("\(original)\n".utf8).write(to: gitDirectory.appending(path: "MERGE_HEAD"))
    default: try Data("invalid index".utf8).write(to: gitDirectory.appending(path: "index"))
    }
    let source = fixture.directory.appending(path: "source")
    let base = try await commit(at: source, git: git)
    _ = try await git.run(["push", fixture.remoteURL, "\(base):refs/heads/main"], at: source)

    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromDefaultBranch, scope: .worktrees)
    let item = try #require(
      result.items.first { $0.resource == .member(groupName: "feature", repositoryID: "repo") })
    let reasons = [
      "dirty": "working-tree-dirty", "staged": "working-tree-dirty",
      "untracked": "working-tree-dirty",
      "detached": "detached-head", "operation": "git-operation-in-progress",
      "invalid-index": "git-failed",
    ]
    #expect(item.reasonCode == reasons[scenario], "\(item)")
    #expect(try await git.oid("HEAD", at: member) == original)
    if ["dirty", "staged", "untracked"].contains(scenario) {
      let file = member.appending(path: scenario == "untracked" ? "new" : "README")
      #expect(try String(contentsOf: file, encoding: .utf8) == "local edit\n")
    }
  }

  @Test(arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch])
  func replaysTwoCommitsAndAllowsOrdinaryPush(_ action: BranchUpdateCommand) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("task", repositoryIDs: ["repo"])
    try await fixture.prepareGroup("sibling", repositoryIDs: ["repo"])
    let git = fixture.service.git
    let record = try fixture.service.store.load(fixture.root)
    let main = record.repositoryDirectoryURL("repo")
    let dev = record.memberURL("task", "repo")
    let sibling = record.memberURL("sibling", "repo")
    let source = fixture.directory.appending(path: "source")
    let original = try #require(await git.oid("HEAD", at: main))
    _ = try await git.run(["switch", "-c", "dev"], at: dev)
    let team = fixture.directory.appending(path: "team.git")
    _ = try await git.run(["init", "--bare", "-b", "trunk", team.path], at: dev)
    _ = try await git.run(["remote", "add", "team", team.path], at: dev)
    try await track("dev", remote: "team", branch: "tasks/shared", at: dev, git: git)
    _ = try await git.run(["push", "origin", "HEAD:refs/heads/dev"], at: dev)
    let first = try await writeCommit("first", content: "first local commit", at: dev, git: git)
    _ = try await git.run(["branch", "keep-first", first], at: dev)
    _ = try await git.run(["config", "rebase.updateRefs", "true"], at: dev)
    _ = try await git.run(["config", "branch.sibling.mergeOptions", "--squash"], at: sibling)
    let before = try await writeCommit("second", content: "second local commit", at: dev, git: git)
    let incoming = try await writeCommit("README", content: "server change", at: source, git: git)
    _ = try await git.run(["push", "team", "\(first):refs/heads/tasks/shared"], at: dev)
    let fetchBranch = action == .fromMatchingRemoteBranch ? "dev" : "main"
    _ = try await git.run(
      ["push", fixture.remoteURL, "HEAD:refs/heads/\(fetchBranch)"], at: source)
    if action == .fromMatchingRemoteBranch {
      _ = try await git.run(["push", fixture.remoteURL, "HEAD:refs/heads/sibling"], at: source)
    } else {
      // The default branch can fast-forward sibling even when its remote task branch has diverged.
      _ = try await git.run(["push", "origin", "\(first):refs/heads/sibling"], at: dev)
    }
    let trace = fixture.directory.appending(path: "worktree-update-trace")
    var tracedGit = git
    tracedGit.runner.environment["GIT_TRACE"] = trace.path
    let service = WorkspaceService(store: fixture.service.store, git: tracedGit)

    let result = await service.updateBranches(at: fixture.root, command: action, scope: .worktrees)
    let updated = try #require(
      result.items.first { $0.resource == .member(groupName: "task", repositoryID: "repo") })
    #expect(updated.status == .success && updated.data?["disposition"] == "rebased", "\(updated)")
    #expect(updated.data?["branch"] == "dev" && updated.data?["base"] == "origin/\(fetchBranch)")
    let after = try #require(await git.oid("HEAD", at: dev))
    #expect(after != before)
    #expect(try await git.oid("HEAD~2", at: dev) == incoming)
    #expect(try await git.oid("@{upstream}", at: dev) == first)
    #expect(try await git.oid("refs/heads/keep-first", at: dev) == first)
    #expect(try await git.oid("HEAD", at: sibling) == incoming)
    #expect(try await git.changes(at: sibling).isEmpty)
    #expect(try await git.oid("HEAD", at: main) == original)
    #expect(
      try String(contentsOf: dev.appending(path: "README"), encoding: .utf8) == "server change")
    #expect(
      try String(contentsOf: dev.appending(path: "first"), encoding: .utf8) == "first local commit")
    #expect(
      try String(contentsOf: dev.appending(path: "second"), encoding: .utf8)
        == "second local commit")
    let commands = try String(contentsOf: trace, encoding: .utf8)
    let fetches = commands.split(separator: "\n").filter {
      $0.contains("built-in: git fetch ") && $0.contains("refs/heads/\(fetchBranch):")
    }
    #expect(fetches.count == 1, "\(fetches)")
    if action == .fromDefaultBranch {
      let queriedSibling = commands.split(separator: "\n").contains {
        ($0.contains("built-in: git ls-remote ") || $0.contains("built-in: git fetch "))
          && $0.contains("refs/heads/sibling")
      }
      #expect(!queriedSibling)
    }
    let repeated = await service.updateBranches(
      at: fixture.root, command: action, scope: .worktrees)
    let members = repeated.items.filter { $0.resource.kind == .member }
    #expect(members.count == 2)
    #expect(
      Set(members.map(\.resource)) == [
        updated.resource, .member(groupName: "sibling", repositoryID: "repo"),
      ])
    #expect(
      members.allSatisfy {
        $0.data?["disposition"] == "up-to-date" && $0.effects.isEmpty
      })
    #expect(try await git.oid("HEAD", at: dev) == after)
    let advertised = try await git.run(["ls-remote", "origin", "refs/heads/dev"], at: dev)
    #expect(
      advertised.text.hasPrefix((action == .fromMatchingRemoteBranch ? incoming : original) + "\t"))
    _ = try await git.run(["push", "origin", "HEAD:refs/heads/dev"], at: dev)
    #expect(
      try await git.run(["ls-remote", "origin", "refs/heads/dev"], at: dev).text.hasPrefix(
        after + "\t"))
  }

  @Test(arguments: [false, true])
  func updateFromDefaultChecksOnlyTheMatchingBranchForForcePushRisk(_ sameNamePublished: Bool)
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("dev", repositoryIDs: ["repo"])
    let git = fixture.service.git
    let dev = fixture.root.appending(path: "worktrees/dev/repo")
    let source = fixture.directory.appending(path: "source")
    let original = try #require(await git.oid("HEAD", at: dev))
    let published = try await writeCommit("published", content: "published", at: dev, git: git)
    try await track("dev", remote: "origin", branch: "tasks/shared", at: dev, git: git)
    if sameNamePublished {
      _ = try await git.run(
        ["push", "origin", "\(original):refs/heads/tasks/shared", "HEAD:refs/heads/dev"], at: dev)
    } else {
      _ = try await git.run(["push", "origin", "HEAD:refs/heads/tasks/shared"], at: dev)
    }
    let before = try await writeCommit("unpublished", content: "still local", at: dev, git: git)
    let incoming = try await writeCommit(
      "README", content: "new default branch commit", at: source, git: git)
    _ = try await git.run(["push", fixture.remoteURL, "HEAD:refs/heads/main"], at: source)

    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromDefaultBranch, scope: .worktrees)
    let item = try #require(result.items.first { $0.resource.kind == .member })
    if sameNamePublished {
      #expect(item.status == .skipped && item.reasonCode == "require-force-push", "\(item)")
      #expect(try await git.oid("HEAD", at: dev) == before)
      #expect(
        try await git.oid("refs/heads/dev", at: fixture.directory.appending(path: "repo.git"))
          == published)
    } else {
      #expect(item.status == .success && item.data?["disposition"] == "rebased", "\(item)")
      #expect(try await git.oid("HEAD~2", at: dev) == incoming)
      #expect(try await git.oid("@{upstream}", at: dev) == published)
      _ = try await git.run(["push", "origin", "HEAD:refs/heads/dev"], at: dev)
    }
    #expect(try await git.oid("REBASE_HEAD", at: dev) == nil)
  }

  @Test(arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch])
  func leavesConflictedRebaseForManualResolutionAndUpdatesOtherWorktrees(
    _ action: BranchUpdateCommand
  )
    async throws
  {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("a", repositoryIDs: ["repo"])
    try await fixture.prepareGroup("b", repositoryIDs: ["repo"])
    let git = fixture.service.git
    let record = try fixture.service.store.load(fixture.root)
    let member = record.memberURL("a", "repo")
    let before = try await writeCommit(
      "README", content: "conflicting local change\n", at: member, git: git)
    let source = fixture.directory.appending(path: "source")
    let incoming = try await writeCommit(
      "README", content: "conflicting upstream change\n", at: source, git: git)
    let branches = action == .fromMatchingRemoteBranch ? ["a", "b"] : ["main"]
    _ = try await git.run(
      ["push", fixture.remoteURL] + branches.map { "HEAD:refs/heads/\($0)" }, at: source)

    let result = await fixture.service.updateBranches(
      at: fixture.root, command: action, scope: .worktrees)
    let conflict = try #require(
      result.items.first { $0.resource == .member(groupName: "a", repositoryID: "repo") })
    #expect(conflict.reasonCode == "rebase-conflict", "\(conflict)")
    #expect(
      conflict.data?["branch"] == "a"
        && conflict.data?["base"]
          == (action == .fromMatchingRemoteBranch ? "origin/a" : "origin/main")
    )
    #expect(
      try await git.run(["diff", "--name-only", "--diff-filter=U"], at: member).text == "README")
    #expect(try await git.oid("REBASE_HEAD", at: member) == before)
    #expect(try await git.oid("HEAD", at: record.memberURL("b", "repo")) == incoming)
    for repeatedAction in [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch] {
      let repeated = await fixture.service.updateBranches(
        at: fixture.root, command: repeatedAction, scope: .worktrees)
      #expect(
        repeated.items.first { $0.resource == conflict.resource }?.reasonCode
          == "git-operation-in-progress")
      #expect(try await git.oid("REBASE_HEAD", at: member) == before)
    }
    _ = try await git.run(["rebase", "--abort"], at: member)
    #expect(try await git.oid("HEAD", at: member) == before)
  }

  @Test(arguments: [false, true])
  func distinguishesDeletedTaskBranchFromUnreachableOrigin(_ offline: Bool) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("dev", repositoryIDs: ["repo"])
    try await publishWorkspaceDefault(fixture)
    let git = fixture.service.git
    let group = fixture.root.appending(path: "worktrees/dev")
    let member = group.appending(path: "repo")
    let groupHEAD = try #require(await git.oid("HEAD", at: group))
    let original = try #require(await git.oid("HEAD", at: member))
    let remote = fixture.directory.appending(path: "repo.git")
    let trackingRef = "refs/remotes/origin/dev"
    let published = try await commit(at: member, git: git)
    if offline {
      try FileManager.default.moveItem(
        at: remote, to: fixture.directory.appending(path: "offline.git"))
    } else {
      _ = try await git.run(["push", "origin", "\(published):refs/heads/dev"], at: member)
      _ = try await git.run(["update-ref", "-d", "refs/heads/dev"], at: remote)
      try #require(await git.oid(trackingRef, at: member) == published)
    }
    let resource = Resource.member(groupName: "dev", repositoryID: "repo")
    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromMatchingRemoteBranch, scope: .single(resource))
    let item = try #require(result.items.first)
    #expect(result.items.count == 1 && item.resource == resource)
    #expect(item.data?["base"] == "origin/dev")
    if offline {
      #expect(item.status == .failed && item.reasonCode == "git-failed", "\(item)")
      #expect(item.effects.isEmpty)
    } else {
      #expect(item.status == .skipped && item.reasonCode == "remote-branch-missing")
      #expect(
        item.effects == [
          .init("update-refs", fixture.root.appending(path: "repositories/repo").path)
        ])
      #expect(try await git.oid(trackingRef, at: member) == nil)
    }
    #expect(try await git.oid("HEAD", at: group) == groupHEAD)
    #expect(try await git.oid("HEAD", at: member) == original)
  }

  @Test func limitsConcurrencyAndKeepsCompletedFastForwardsWhenCancelled() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let git = fixture.service.git
    var record = try fixture.service.store.load(fixture.root)
    let ids = (0..<7).map { "repo\($0)" }
    for id in ids {
      let repository = Repository(url: "https://mono-deck-test.invalid/\(id).git")
      let path = record.repositoryDirectoryURL(id)
      try FileManager.default.copyItem(at: record.repositoryDirectoryURL("repo"), to: path)
      _ = try await git.run(["config", "remote.origin.url", repository.url], at: path)
      _ = try await git.run(
        [
          "config", "url.\(fixture.directory.appending(path: "repo.git").path).insteadOf",
          repository.url,
        ],
        at: path)
      record.repositories.append(repository)
    }
    try fixture.service.store.save(record)
    _ = try await git.ensureIgnore(ids, at: fixture.root)
    try await fixture.commitWorkspace()
    try await fixture.prepareGroup("a", repositoryIDs: ids)
    try await fixture.prepareGroup("b", repositoryIDs: [ids[0]])
    _ = try await git.run(["commit", "--allow-empty", "-m", "workspace update"], at: fixture.root)
    try await publishWorkspaceDefault(fixture)
    let source = fixture.directory.appending(path: "source")
    let base = try await commit(at: source, git: git)
    _ = try await git.run(["push", fixture.remoteURL, "\(base):refs/heads/main"], at: source)
    let gate = try WorktreeUpdateGate(fixture)
    let operation = Task {
      await gate.service.updateBranches(
        at: fixture.root, command: .fromDefaultBranch, scope: .worktrees
      ) { progress in
        if progress.completed == 0 {
          #expect(progress.activeResources.count == 6)
        } else if progress.completed == 1 {
          let finished = Resource.member(groupName: "a", repositoryID: "repo1")
          #expect(!progress.activeResources.contains(finished))
          #expect(progress.activeResources.contains(.member(groupName: "a", repositoryID: "repo5")))
        } else if progress.completed == 7 {
          #expect(progress.activeResources.isEmpty)
        }
      }
    }
    do {
      try await gate.waitFor("a_repo4")
      for name in ["a", "a_repo0", "a_repo1", "a_repo2", "a_repo3"] { try await gate.waitFor(name) }
      #expect(try gate.started() == Set(["a"] + ids.prefix(5).map { "a_\($0)" }))
      #expect(throws: MonoDeckError.self) { try fixture.service.store.tryLock(fixture.root) }
      try gate.release("a_repo1")
      try await gate.waitFor("a_repo5")
      #expect(try !gate.started().contains("b_repo0"))
      operation.cancel()
      try gate.releaseAll()
      let result = await operation.value
      let expected: [Resource] =
        [.group("a")] + ids.map { .member(groupName: "a", repositoryID: $0) }
        + [.group("b"), .member(groupName: "b", repositoryID: ids[0])]
      #expect(result.status == .cancelled)
      #expect(result.items.map(\.resource) == expected)
      #expect(
        result.items.prefix(7).allSatisfy {
          $0.status == .success
            && $0.effects.contains { $0.action == "fast-forward" && $0.state == "applied" }
        })
      #expect(
        result.items.suffix(3).allSatisfy { $0.reasonCode == "not-processed" && $0.effects.isEmpty }
      )
      #expect(try gate.started().count == 7)
    } catch {
      operation.cancel()
      try? gate.releaseAll()
      let result = await operation.value
      Issue.record("Worktree update results at failure: \(result.items)")
      throw error
    }
  }

  @Test func branchChangedDuringFinalCheckIsSkipped() async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    try await fixture.prepareEmptyGroup("feature")
    let root = fixture.root
    let git = fixture.service.git
    let group = root.appending(path: "worktrees/feature")
    let original = try #require(await git.oid("HEAD", at: group))
    _ = try await git.run(["branch", "replacement", original], at: root)
    _ = try await git.run(["commit", "--allow-empty", "-m", "workspace update"], at: root)
    try await publishWorkspaceDefault(fixture)
    let first = fixture.directory.appending(path: "first-status")
    let gate = try WorktreeUpdateGate(
      fixture,
      fsmonitorPreamble: """
        if [ ! -e "\(first.path)" ]; then
            : > "\(first.path)"
            printf 'first\\000/\\000'
            exit 0
        fi
        """)
    let operation = Task {
      await gate.service.updateBranches(at: root, command: .fromDefaultBranch, scope: .worktrees)
    }
    do {
      try await gate.waitFor("feature")
      _ = try await git.run(["symbolic-ref", "HEAD", "refs/heads/replacement"], at: group)
      try gate.release("feature")
      let result = await operation.value
      #expect(result.items.first?.reasonCode == "worktree-changed", "\(result.items)")
      #expect(result.items.first?.effects.isEmpty == true)
      #expect(try await git.oid("HEAD", at: group) == original)
      #expect(try await git.oid("refs/heads/feature", at: group) == original)
    } catch {
      operation.cancel()
      try? gate.releaseAll()
      _ = await operation.value
      throw error
    }
  }

  @Test(arguments: ["reserved-member-path", "ignored-file"])
  func preservesFilesWhenBaseWouldOverwriteThem(_ scenario: String) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let git = fixture.service.git
    let main = record.repositoryDirectoryURL("repo")
    let member = record.memberURL("feature", "repo")
    let group = record.groupURL("feature")
    let isRoot = scenario == "reserved-member-path"
    let target = isRoot ? group : member
    let baseCheckout = isRoot ? fixture.root : main
    let path = isRoot ? "repo/README" : "local.txt"
    let original = try #require(await git.oid("HEAD", at: target))
    if isRoot {
      try FileManager.default.createDirectory(
        at: baseCheckout.appending(path: "repo"), withIntermediateDirectories: false)
    } else {
      let exclude = main.appending(path: ".git/info/exclude")
      try Data("/local.txt\n".utf8).write(to: exclude)
      try Data("keep local\n".utf8).write(to: member.appending(path: path))
    }
    let localFile = target.appending(path: path)
    let localData = try Data(contentsOf: localFile)
    try Data("base content\n".utf8).write(to: baseCheckout.appending(path: path))
    _ = try await git.run(["add", "--force", "--", path], at: baseCheckout)
    _ = try await git.run(["commit", "-m", "add file in base"], at: baseCheckout)
    if isRoot {
      try await publishWorkspaceDefault(fixture)
    } else {
      _ = try await git.run(["push", fixture.remoteURL, "HEAD:refs/heads/main"], at: main)
    }

    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromDefaultBranch, scope: .worktrees)
    let item = try #require(isRoot ? result.items.first : result.items.last)
    #expect(
      item.status == .failed && item.reasonCode == (isRoot ? "path-conflict" : "git-failed"),
      "\(item)")
    #expect(try await git.oid("HEAD", at: target) == original)
    #expect(try Data(contentsOf: localFile) == localData)
  }

  @Test(arguments: ["unrelated-histories", "require-force-push", "rebase-merges"])
  func skipsHistoriesThatCannotBeReplayedAutomatically(_ reason: String) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("dev", repositoryIDs: ["repo"])
    let git = fixture.service.git
    let member = fixture.root.appending(path: "worktrees/dev/repo")
    let source = fixture.directory.appending(path: "source")
    let incoming: String
    if reason == "unrelated-histories" {
      incoming = try await git.run(
        ["commit-tree", "HEAD^{tree}", "-m", "unrelated root"], at: source
      ).text
    } else {
      let side = try await commit(at: member, git: git)
      _ = try await writeCommit("task", content: "local work", at: member, git: git)
      _ = try await git.run(["merge", "--no-ff", "-m", "task merge", side], at: member)
      if reason == "require-force-push" {
        _ = try await git.run(["push", "origin", "HEAD:refs/heads/dev"], at: member)
      }
      incoming = try await writeCommit("README", content: "incoming", at: source, git: git)
    }
    _ = try await git.run(["push", fixture.remoteURL, "+\(incoming):refs/heads/main"], at: source)
    let before = try #require(await git.oid("HEAD", at: member))
    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromDefaultBranch, scope: .worktrees)
    let item = try #require(result.items.first { $0.resource.kind == .member })
    #expect(item.status == .skipped && item.reasonCode == reason, "\(item)")
    #expect(try await git.oid("HEAD", at: member) == before)
    #expect(try await git.oid("REBASE_HEAD", at: member) == nil)
  }

  @Test func rebaseChecksReplayedGroupCommitsEvenIfFinalIgnoreRulesAreValid() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let git = fixture.service.git
    let group = record.groupURL("feature")
    let member = record.memberURL("feature", "repo")
    let contents = try String(contentsOf: group.appending(path: ".gitignore"), encoding: .utf8)
    let memberBefore = try #require(await git.oid("HEAD", at: member))
    _ = try await writeCommit(".gitignore", content: "", at: group, git: git)
    let before = try await writeCommit(".gitignore", content: contents, at: group, git: git)
    _ = try await writeCommit("notes", content: "new workspace commit", at: fixture.root, git: git)
    try await publishWorkspaceDefault(fixture)

    let result = await fixture.service.updateBranches(
      at: fixture.root, command: .fromDefaultBranch, scope: .worktrees)
    let item = try #require(result.items.first { $0.resource == .group("feature") })
    #expect(item.status == .skipped && item.reasonCode == "path-conflict", "\(item)")
    #expect(try await git.oid("HEAD", at: group) == before)
    #expect(try await git.oid("REBASE_HEAD", at: group) == nil)
    #expect(try await git.oid("HEAD", at: member) == memberBefore)
    #expect(
      try String(contentsOf: group.appending(path: ".gitignore"), encoding: .utf8) == contents)
  }

  private func publishWorkspaceDefault(
    _ fixture: Fixture, branch: String = "main", tip: String = "HEAD"
  ) async throws {
    let git = fixture.service.git
    let remote = fixture.directory.appending(path: "workspace.git")
    _ = try await git.run(["init", "--bare", "-b", branch, remote.path], at: fixture.root)
    _ = try await git.run(["remote", "add", "origin", remote.path], at: fixture.root)
    _ = try await git.run(["push", "origin", "\(tip):refs/heads/\(branch)"], at: fixture.root)
    _ = try await git.run(["remote", "set-head", "origin", branch], at: fixture.root)
  }

  private func commit(at path: URL, git: Git) async throws -> String {
    try await git.run(
      ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "remote update"], at: path
    ).text
  }

  @discardableResult
  private func writeCommit(_ file: String, content: String, at path: URL, git: Git) async throws
    -> String
  {
    try Data(content.utf8).write(to: path.appending(path: file))
    _ = try await git.run(["add", "--", file], at: path)
    _ = try await git.run(["commit", "-m", "Update \(file)"], at: path)
    return try #require(await git.oid("HEAD", at: path))
  }

  private func track(
    _ local: String, remote: String, branch: String, at path: URL, git: Git
  ) async throws {
    _ = try await git.run(["config", "branch.\(local).remote", remote], at: path)
    _ = try await git.run(["config", "branch.\(local).merge", "refs/heads/\(branch)"], at: path)
  }
}

private struct WorktreeUpdateGate {
  let service: WorkspaceService
  private let directory: URL

  init(_ fixture: Fixture, fsmonitorPreamble: String? = nil) throws {
    directory = fixture.directory.appending(path: "update-gate")
    for name in ["started", "released"] {
      try FileManager.default.createDirectory(
        at: directory.appending(path: name), withIntermediateDirectories: true)
    }
    let hook = directory.appending(path: fsmonitorPreamble == nil ? "post-merge" : "fsmonitor")
    try Data(
      """
      #!/bin/sh
      \(fsmonitorPreamble ?? "")
      target=$(printf '%s' "${PWD#*/worktrees/}" | tr '/' '_')
      : > "\(directory.path)/started/$target"
      trap 'exit 143' TERM INT
      while [ ! -e "\(directory.path)/released/$target" ] && [ ! -e "\(directory.path)/released-all" ]; do
          sleep 0.02
      done
      \(fsmonitorPreamble == nil ? "" : "printf 'checked\\000/\\000'")
      """.utf8
    ).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    var git = fixture.service.git
    git.runner.environment["GIT_CONFIG_COUNT"] = fsmonitorPreamble == nil ? "1" : "2"
    git.runner.environment["GIT_CONFIG_KEY_0"] =
      fsmonitorPreamble == nil ? "core.hooksPath" : "core.fsmonitor"
    git.runner.environment["GIT_CONFIG_VALUE_0"] =
      fsmonitorPreamble == nil ? directory.path : hook.path
    git.runner.environment["GIT_CONFIG_KEY_1"] = "core.fsmonitorHookVersion"
    git.runner.environment["GIT_CONFIG_VALUE_1"] = "2"
    service = WorkspaceService(store: fixture.service.store, git: git)
  }

  func started() throws -> Set<String> {
    Set(
      try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "started").path)
    )
  }

  func waitFor(_ target: String) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if try started().contains(target) { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw MonoDeckError("test-timeout", "Waiting for \(target), started \(try started()).")
  }

  func release(_ target: String) throws {
    try Data().write(to: directory.appending(path: "released/\(target)"))
  }

  func releaseAll() throws { try Data().write(to: directory.appending(path: "released-all")) }
}
