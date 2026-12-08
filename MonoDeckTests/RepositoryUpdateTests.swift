import Foundation
import Testing

@testable import MonoDeckCore

struct RepositoryUpdateTests {
  @Test(arguments: [
    "origin-mismatch", "missing-origin", "invalid-index", "unreadable-head", "missing",
  ])
  func preflightRejectsWithoutFetching(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let reason: String
    switch scenario {
    case "origin-mismatch":
      _ = try await f.service.git.run(
        ["config", "remote.origin.url", "https://mono-deck-test.invalid/other.git"], at: path)
      reason = "origin-mismatch"
    case "missing-origin":
      _ = try await f.service.git.run(["remote", "remove", "origin"], at: path)
      reason = "remote-unavailable"
    case "invalid-index":
      try Data("invalid index".utf8).write(to: path.appending(path: ".git/index"))
      reason = "git-failed"
    case "unreadable-head":
      try Data((String(repeating: "1", count: 40) + "\n").utf8).write(
        to: path.appending(path: ".git/refs/heads/main"))
      reason = "git-failed"
    default:
      try FileManager.default.removeItem(at: path)
      reason = "resource-missing"
    }
    let (service, trace) = tracedService(f)
    let result = await service.updateRepositories(at: f.root)
    #expect(result.items.first?.reasonCode == reason)
    #expect(result.items.first?.effects.isEmpty == true)
    let commands = (try? String(contentsOf: trace, encoding: .utf8)) ?? ""
    #expect(!commands.contains(" fetch ") && !commands.contains("ls-remote"))
  }

  @Test(arguments: ["replaced", "cleared", "restored"])
  func checksFirstFetchURLAfterLastEmptyURL(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let git = f.service.git
    let original = try #require(await git.oid("HEAD", at: path))
    let target = try await advanceRemote(f)
    let alternate = f.directory.appending(path: "alternate.git").path
    let urls: [String]
    switch scenario {
    case "replaced": urls = [f.remoteURL, "", alternate, f.remoteURL]
    case "cleared": urls = [f.remoteURL, alternate, ""]
    default: urls = [alternate, "", f.remoteURL, alternate]
    }
    _ = try await git.run(["config", "--unset-all", "remote.origin.url"], at: path)
    for url in urls {
      _ = try await git.run(["config", "--add", "remote.origin.url", url], at: path)
    }
    let (service, trace) = tracedService(f)
    let item = try #require(await service.updateRepositories(at: f.root).items.first)
    if scenario == "restored" {
      #expect(item.status == .success && item.data?["disposition"] == "updated", "\(item)")
      #expect(try await git.oid("HEAD", at: path) == target)
    } else {
      #expect(item.reasonCode == "origin-mismatch" && item.effects.isEmpty, "\(item)")
      let commands = try String(contentsOf: trace, encoding: .utf8)
      #expect(!commands.contains(" fetch ") && !commands.contains("ls-remote --symref"))
      #expect(try await git.oid("HEAD", at: path) == original)
    }
  }

  @Test(arguments: ["dirty", "staged", "untracked"])
  func fetchesRemoteChangesButPreservesDirtyDefaultCheckout(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let before = try #require(await f.service.git.oid("HEAD", at: path))
    let target = try await advanceRemote(f)
    let file = scenario == "untracked" ? "new" : "README"
    try Data("local".utf8).write(to: path.appending(path: file))
    if scenario == "staged" { _ = try await f.service.git.run(["add", file], at: path) }
    let item = try #require(await f.service.updateRepositories(at: f.root).items.first)
    #expect(item.status == .skipped && item.reasonCode == "working-tree-dirty")
    #expect(item.effects == [.init("update-refs", path.path)])
    #expect(try await f.service.git.oid("origin/main", at: path) == target)
    #expect(try await f.service.git.oid("HEAD", at: path) == before)
    #expect(try Data(contentsOf: path.appending(path: file)) == Data("local".utf8))
  }

  @Test(arguments: ["feature", "detached", "dirty", "missing", "occupied", "rebase"])
  func updatesOnlyTheUnoccupiedDefaultBranch(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let git = f.service.git
    let original = try #require(await git.oid("HEAD", at: path))
    let target = try await advanceRemote(f)
    _ = try await git.run(
      scenario == "detached" ? ["switch", "--detach"] : ["switch", "-c", "feature"], at: path)
    if scenario == "dirty" {
      try Data("local".utf8).write(to: path.appending(path: "README"))
      _ = try await git.run(["add", "README"], at: path)
    }
    let other = f.directory.appending(path: "other-checkout")
    switch scenario {
    case "missing":
      _ = try await git.run(["branch", "-d", "main"], at: path)
    case "occupied", "rebase":
      _ = try await git.run(["worktree", "add", other.path, "main"], at: path)
      if scenario == "rebase" {
        _ = try await git.run(["switch", "--detach"], at: other)
        let metadata = try await git.run(["rev-parse", "--absolute-git-dir"], at: other).text
        let rebase = URL(fileURLWithPath: metadata).appending(path: "rebase-merge")
        try FileManager.default.createDirectory(at: rebase, withIntermediateDirectories: false)
        try Data("refs/heads/main\n".utf8).write(to: rebase.appending(path: "head-name"))
      }
    default: break
    }
    let index = path.appending(path: ".git/index")
    let beforeIndex = try Data(contentsOf: index)
    let beforeFiles = try Data(contentsOf: path.appending(path: "README"))
    let beforeBranch = try await git.checkedOutLocalBranchRef(at: path)
    let item = try #require(await f.service.updateRepositories(at: f.root).items.first)
    switch scenario {
    case "missing":
      #expect(item.reasonCode == "local-branch-missing" && item.status == .skipped)
      #expect(try await git.oid("refs/heads/main", at: path) == nil)
    case "occupied", "rebase":
      #expect(item.reasonCode == "branch-in-use" && item.status == .skipped)
      let owner = URL(fileURLWithPath: try #require(item.data?["worktree-path"]))
      #expect(PathSafety.identity(owner) == PathSafety.identity(other))
      #expect(try await git.oid("refs/heads/main", at: path) == original)
    default:
      #expect(item.data?["disposition"] == "updated", "\(item)")
      #expect(try await git.oid("refs/heads/main", at: path) == target)
    }
    #expect(try await git.oid("origin/main", at: path) == target)
    #expect(try await git.checkedOutLocalBranchRef(at: path) == beforeBranch)
    #expect(try await git.oid("HEAD", at: path) == original)
    #expect(try Data(contentsOf: index) == beforeIndex)
    #expect(try Data(contentsOf: path.appending(path: "README")) == beforeFiles)
  }

  @Test(arguments: ["advanced", "squash", "same-tip"])
  func discoversNewDefaultAndLeavesLinkedWorktreeUntouched(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    try await f.prepareGroup("feature", repositoryIDs: ["repo"])
    let path = f.root.appending(path: "repositories/repo")
    let source = f.directory.appending(path: "source")
    let member = f.root.appending(path: "worktrees/feature/repo")
    let original = try #require(await f.service.git.oid("HEAD", at: path))
    _ = try await f.service.git.run(["branch", "-m", "trunk"], at: path)
    _ = try await f.service.git.run(
      ["update-ref", "refs/remotes/origin/trunk", original], at: path)
    _ = try await f.service.git.run(["config", "pull.rebase", "true"], at: path)
    if scenario == "squash" {
      _ = try await f.service.git.run(
        ["config", "branch.trunk.mergeOptions", "--squash"], at: path)
    }
    _ = try await f.service.git.run(["switch", "-c", "trunk"], at: source)
    if scenario == "same-tip" {
      // Git fetches from the first URL even when origin has multiple destinations.
      let alternate = f.directory.appending(path: "alternate.git")
      _ = try await f.service.git.run(
        ["init", "--bare", "-b", "other", alternate.path], at: f.directory)
      _ = try await f.service.git.run(
        ["config", "--add", "remote.origin.url", alternate.path], at: path)
    } else {
      try Data("upstream\n".utf8).write(to: source.appending(path: "README"))
      _ = try await f.service.git.run(["commit", "-am", "update trunk"], at: source)
    }
    let target = try #require(await f.service.git.oid("HEAD", at: source))
    _ = try await f.service.git.run(
      ["push", f.directory.appending(path: "repo.git").path, "trunk"], at: source)
    _ = try await f.service.git.run(
      ["symbolic-ref", "HEAD", "refs/heads/trunk"], at: f.directory.appending(path: "repo.git"))
    let (service, trace) = tracedService(f)
    let updated = await service.updateRepositories(at: f.root)
    let item = try #require(updated.items.first)
    #expect(
      item.data?["disposition"] == (scenario == "same-tip" ? "up-to-date" : "updated"), "\(item)")
    #expect(item.data?["base"] == "origin/trunk")
    if scenario == "same-tip" {
      #expect(item.effects == [.init("update-default-branch", "origin/trunk")])
    }
    #expect(updated.items.first?.data?["previous-base"] == "origin/main")
    #expect(
      updated.items.first?.effects.contains(.init("update-default-branch", "origin/trunk")) == true)
    #expect(try await f.service.git.oid("HEAD", at: path) == target)
    #expect(try await f.service.git.changes(at: path).isEmpty)
    let expectedContents = scenario == "same-tip" ? "hello\n" : "upstream\n"
    #expect(
      try String(contentsOf: path.appending(path: "README"), encoding: .utf8) == expectedContents)
    #expect(try await f.service.git.oid("HEAD", at: member) == original)
    #expect(try String(contentsOf: member.appending(path: "README"), encoding: .utf8) == "hello\n")
    #expect(try await f.service.git.oid("refs/remotes/origin/main", at: path) == original)
    #expect(
      try await f.service.git.run(["symbolic-ref", "refs/remotes/origin/HEAD"], at: path).text
        == "refs/remotes/origin/trunk")
    let commands = try String(contentsOf: trace, encoding: .utf8)
    #expect(
      commands.components(separatedBy: "\n").filter { $0.contains("built-in: git fetch ") }.count
        == 1)
    #expect(commands.contains("ls-remote"))
    #expect(
      await service.updateRepositories(at: f.root).items.first?.data?["disposition"] == "up-to-date"
    )
  }

  @Test(arguments: [false, true])
  func localHistoryIsPreservedWhenRemoteIsBehindOrDiverged(_ diverged: Bool) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let source = f.directory.appending(path: "source")
    _ = try await f.service.git.run(["commit", "--allow-empty", "-m", "local"], at: path)
    let original = try #require(await f.service.git.oid("HEAD", at: path))
    if diverged {
      _ = try await f.service.git.run(["commit", "--allow-empty", "-m", "remote"], at: source)
      _ = try await f.service.git.run(
        ["push", f.directory.appending(path: "repo.git").path, "main"], at: source)
    }
    let result = await f.service.updateRepositories(at: f.root)
    #expect(result.status == (diverged ? .skipped : .success))
    if diverged {
      #expect(result.items.first?.reasonCode == "not-fast-forward")
      #expect(result.items.first?.effects.first?.state == "applied")
      #expect(result.items.first?.data?["actual-head"] == original)
      #expect(result.items.first?.data?["working-tree"] == "clean")
    } else {
      #expect(result.items.first?.data?["disposition"] == "up-to-date")
      #expect(try await f.service.git.changes(at: path).isEmpty)
    }
    #expect(try await f.service.git.oid("HEAD", at: path) == original)
  }

  @Test func headChangedAfterMergeIsNotReportedAsUpToDate() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let original = try #require(await f.service.git.oid("HEAD", at: path))
    _ = try await advanceRemote(f)
    let hooks = f.directory.appending(path: "hooks")
    try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: false)
    let hook = hooks.appending(path: "post-merge")
    try Data("#!/bin/sh\n/usr/bin/git update-ref HEAD \(original)\n".utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
    _ = try await f.service.git.run(["config", "core.hooksPath", hooks.path], at: path)

    let result = await f.service.updateRepositories(at: f.root)

    let item = try #require(result.items.first)
    #expect(result.status == .failed && item.reasonCode == "repository-changed")
    #expect(item.data?["disposition"] == nil)
    #expect(item.data?["actual-head"] == original && item.data?["working-tree"] == "dirty")
    #expect(item.effects.last?.action == "fast-forward" && item.effects.last?.state == "unknown")
  }

  @Test(arguments: ["(detached)", "(null)", "outside-heads"])
  func ambiguousStatusBranchNamesKeepFullReferenceChecks(_ scenario: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let head = try #require(await f.service.git.oid("HEAD", at: path))
    let branch = scenario == "outside-heads" ? "(null)" : scenario
    if scenario == "outside-heads" {
      _ = try await f.service.git.run(["update-ref", "refs/custom/current", head], at: path)
      _ = try await f.service.git.run(["symbolic-ref", "HEAD", "refs/custom/current"], at: path)
    } else {
      _ = try await f.service.git.run(["branch", "-m", branch], at: path)
    }
    _ = try await f.service.git.run(
      ["push", f.directory.appending(path: "repo.git").path, "HEAD:refs/heads/\(branch)"], at: path)
    _ = try await f.service.git.run(
      ["update-ref", "refs/remotes/origin/\(branch)", head], at: path)
    _ = try await f.service.git.run(
      ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/\(branch)"], at: path)
    _ = try await f.service.git.run(
      ["symbolic-ref", "HEAD", "refs/heads/\(branch)"], at: f.directory.appending(path: "repo.git"))

    let result = await f.service.updateRepositories(at: f.root)

    let item = try #require(result.items.first)
    if scenario == "outside-heads" {
      #expect(item.status == .skipped && item.reasonCode == "local-branch-missing")
      #expect(item.effects.isEmpty)
    } else {
      #expect(
        item.status == .success && item.data?["disposition"] == "up-to-date", "\(result.items)")
    }
    #expect(try await f.service.git.oid("HEAD", at: path) == head)
  }

  @Test func repositoryReplacedDuringFetchIsNotMergedIntoItsReplacement() async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let remoteHead = try await advanceRemote(f)
    let replacement = try await replacementRepository(f)
    let trace = f.directory.appending(path: "replaced-update-trace")
    let gate = try UpdateGate(f, trace: trace)
    try await gate.configure(path)
    let operation = Task { await gate.service.updateRepositories(at: f.root) }
    do {
      try await gate.waitForStarts(1)
      let removed = await f.service.deleteConfirmed(.repository("repo"), at: f.root)
      try #require(removed.status == .success)
      let trash = try #require(removed.items.first?.trashPath)
      try #require(await f.service.addRepository(replacement, at: f.root).status == .success)
      let original = try #require(await f.service.git.oid("HEAD", at: path))
      let main = try #require(await f.service.git.oid("refs/remotes/origin/main", at: path))
      #expect(main != original)
      #expect(
        try await f.service.git.run(["symbolic-ref", "--short", "HEAD"], at: path).text == "release"
      )
      #expect(
        try await f.service.git.run(["symbolic-ref", "refs/remotes/origin/HEAD"], at: path).text
          == "refs/remotes/origin/release")
      try gate.release("repo")

      let result = await operation.value

      let item = try #require(result.items.first)
      #expect(result.status == .failed && item.reasonCode == "repository-changed")
      #expect(item.effects.contains { $0.action == "update-refs" && $0.state == "unknown" })
      #expect(!item.effects.contains { $0.action == "fast-forward" })
      #expect(item.data?["actual-head"] == original && item.data?["working-tree"] == "clean")
      #expect(try await f.service.git.oid("HEAD", at: path) == original)
      #expect(
        try await f.service.git.run(["symbolic-ref", "--short", "HEAD"], at: path).text == "release"
      )
      #expect(
        try String(contentsOf: path.appending(path: "README"), encoding: .utf8)
          == "replacement release\n")
      #expect(try f.service.store.load(f.root).repositories == [replacement])
      #expect(
        try await f.service.git.oid("refs/remotes/origin/main", at: URL(fileURLWithPath: trash))
          == remoteHead)
      let commands = try String(contentsOf: trace, encoding: .utf8)
      #expect(!commands.contains("built-in: git merge "))
    } catch {
      operation.cancel()
      try? gate.releaseAll()
      _ = await operation.value
      throw error
    }
  }

  @Test(arguments: ["origin", "branch", "base", "head", "dirty", "unoccupied-target"])
  func repositoryContextChangesDuringFetchAreRejectedBeforeMerge(_ change: String) async throws {
    let f = try await Fixture(template: .singleRepository)
    defer { f.remove() }
    let path = f.root.appending(path: "repositories/repo")
    let original = try #require(await f.service.git.oid("HEAD", at: path))
    let remoteHead = try await advanceRemote(f)
    let trace = f.directory.appending(path: "changed-update-trace")
    let gate = try UpdateGate(f, trace: trace)
    try await gate.configure(path)
    if change == "unoccupied-target" {
      _ = try await f.service.git.run(["switch", "-c", "feature"], at: path)
    }
    let operation = Task { await gate.service.updateRepositories(at: f.root) }
    do {
      try await gate.waitForStarts(1)
      var expectedHead = original
      var expectedWorkingTree = "clean"
      switch change {
      case "origin":
        _ = try await f.service.git.run(
          ["config", "remote.origin.url", "https://mono-deck-test.invalid/changed.git"], at: path)
      case "branch": _ = try await f.service.git.run(["switch", "-c", "feature"], at: path)
      case "head":
        _ = try await f.service.git.run(
          ["commit", "--allow-empty", "-m", "local commit during fetch"], at: path)
        expectedHead = try #require(await f.service.git.oid("HEAD", at: path))
      case "unoccupied-target":
        let concurrent = try await f.service.git.run(
          ["commit-tree", "HEAD^{tree}", "-p", original, "-m", "concurrent local branch update"],
          at: path
        ).text
        _ = try await f.service.git.run(
          ["update-ref", "refs/heads/main", concurrent, original], at: path)
      case "dirty":
        try Data("local edit during fetch\n".utf8).write(to: path.appending(path: "README"))
        expectedWorkingTree = "dirty"
      default:
        _ = try await f.service.git.run(
          ["update-ref", "refs/remotes/origin/other", original], at: path)
        _ = try await f.service.git.run(
          ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/other"], at: path)
      }
      try gate.release("repo")

      let result = await operation.value

      let item = try #require(result.items.first)
      #expect(result.status == .failed && item.reasonCode == "repository-changed")
      #expect(item.effects.contains { $0.action == "update-refs" && $0.state == "applied" })
      #expect(!item.effects.contains { $0.action == "fast-forward" })
      #expect(
        item.data?["actual-head"] == expectedHead
          && item.data?["working-tree"] == expectedWorkingTree)
      #expect(try await f.service.git.oid("HEAD", at: path) == expectedHead)
      #expect(try await f.service.git.oid("refs/remotes/origin/main", at: path) == remoteHead)
      let commands = try String(contentsOf: trace, encoding: .utf8)
      #expect(!commands.contains("built-in: git merge "))
    } catch {
      operation.cancel()
      try? gate.releaseAll()
      _ = await operation.value
      throw error
    }
  }

  @Test func updatesAtMostSixAndRefillsSlotsWhileKeepingResultOrder() async throws {
    let batch = try await UpdateBatch()
    defer { batch.fixture.remove() }
    let operation = Task { await batch.service.updateRepositories(at: batch.fixture.root) }
    do {
      try await batch.waitForStarts(6)
      let lease = try batch.service.store.tryLock(batch.fixture.root)
      defer { lease.unlock() }
      try await Task.sleep(for: .milliseconds(150))
      #expect(try batch.started() == Set((0..<6).map { "repo\($0)" }))
      try Data().write(to: batch.probe.appending(path: "fail/repo3"))
      try batch.release(3)
      try await batch.waitForStarts(7)
      try batch.release(6)
      try await batch.waitForStarts(8)
      for index in 0..<8 { try batch.release(index) }
      let result = await operation.value
      #expect(result.status == .partialSuccess)
      try #require(result.items.map(\.resource.repositoryID) == (0..<8).map { "repo\($0)" })
      #expect(result.items[3].status == .failed)
      #expect(
        result.items.enumerated().allSatisfy {
          $0.offset == 3 || $0.element.data?["disposition"] == "up-to-date"
        })
    } catch {
      operation.cancel()
      _ = await operation.value
      throw error
    }
  }

  @Test func cancellationStopsAllActiveRepositoriesAndDoesNotStartQueuedOnes() async throws {
    let batch = try await UpdateBatch()
    defer { batch.fixture.remove() }
    let lease = try batch.service.store.tryLock(batch.fixture.root)
    defer { lease.unlock() }
    let operation = Task { await batch.service.updateRepositories(at: batch.fixture.root) }
    do {
      try await batch.waitForStarts(6)
      operation.cancel()
      let result = await operation.value
      #expect(result.status == .cancelled)
      #expect(try batch.started().count == 6)
      #expect(result.items.map(\.resource.repositoryID) == (0..<8).map { "repo\($0)" })
      #expect(
        result.items.prefix(6).allSatisfy {
          $0.status == .cancelled && $0.data?["working-tree"] == "clean"
        })
      #expect(
        result.items.suffix(2).allSatisfy { $0.reasonCode == "not-processed" && $0.effects.isEmpty }
      )
    } catch {
      operation.cancel()
      _ = await operation.value
      throw error
    }
  }

  private func tracedService(_ f: Fixture) -> (WorkspaceService, URL) {
    let trace = f.directory.appending(path: "update-trace")
    var runner = f.service.git.runner
    runner.environment["GIT_TRACE"] = trace.path
    return (WorkspaceService(store: f.service.store, git: Git(runner: runner)), trace)
  }

  private func advanceRemote(_ fixture: Fixture) async throws -> String {
    let source = fixture.directory.appending(path: "source")
    try Data("upstream update\n".utf8).write(to: source.appending(path: "README"))
    _ = try await fixture.service.git.run(["commit", "-am", "upstream update"], at: source)
    _ = try await fixture.service.git.run(
      ["push", fixture.directory.appending(path: "repo.git").path, "main"], at: source)
    return try #require(await fixture.service.git.oid("HEAD", at: source))
  }

  private func replacementRepository(_ fixture: Fixture) async throws -> Repository {
    let directory = fixture.directory.appending(path: "replacement-origin")
    let source = directory.appending(path: "source")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    _ = try await fixture.service.git.run(["init", "-b", "release"], at: source)
    try Data("replacement release\n".utf8).write(to: source.appending(path: "README"))
    _ = try await fixture.service.git.run(["add", "README"], at: source)
    _ = try await fixture.service.git.run(["commit", "-m", "replacement release"], at: source)
    _ = try await fixture.service.git.run(["switch", "-c", "main"], at: source)
    try Data("replacement main\n".utf8).write(to: source.appending(path: "README"))
    _ = try await fixture.service.git.run(["commit", "-am", "replacement main"], at: source)
    _ = try await fixture.service.git.run(["switch", "release"], at: source)
    let remote = directory.appending(path: "repo.git")
    _ = try await fixture.service.git.run(
      ["clone", "--bare", source.path, remote.path], at: directory)
    let repository = Repository(url: "https://replacement.invalid/repo.git")
    _ = try await fixture.service.git.run(
      ["config", "--global", "--add", "url.\(remote.path).insteadOf", repository.url],
      at: fixture.root)
    return repository
  }
}

private struct UpdateBatch {
  let fixture: Fixture
  private let gate: UpdateGate
  var service: WorkspaceService { gate.service }
  var probe: URL { gate.probe }

  init() async throws {
    let f = try await Fixture(template: .singleRepository)
    fixture = f
    let gate = try UpdateGate(f)
    self.gate = gate
    let config = f.directory.appending(path: "gitconfig")
    var contents = try String(contentsOf: config, encoding: .utf8)
    contents +=
      "\n[url \"\(f.directory.path)/\"]\n    insteadOf = https://mono-deck-test.invalid/\n"
    try Data(contents.utf8).write(to: config)
    var record = try await f.service.load(f.root)
    record.repositories = []
    for index in 0..<8 {
      let repository = Repository(url: "https://mono-deck-test.invalid/repo\(index).git")
      let path = record.repositoryDirectoryURL(repository.id)
      try FileManager.default.copyItem(at: record.repositoryDirectoryURL("repo"), to: path)
      try FileManager.default.copyItem(
        at: f.directory.appending(path: "repo.git"),
        to: f.directory.appending(path: "repo\(index).git"))
      _ = try await f.service.git.run(["config", "remote.origin.url", repository.url], at: path)
      try await gate.configure(path)
      record.repositories.append(repository)
    }
    try f.service.store.save(record)
  }

  func started() throws -> Set<String> { try gate.started() }
  func release(_ index: Int) throws { try gate.release("repo\(index)") }
  func waitForStarts(_ count: Int) async throws { try await gate.waitForStarts(count) }
}

private struct UpdateGate {
  let service: WorkspaceService
  let probe: URL
  private let uploadPack: URL

  init(_ fixture: Fixture, trace: URL? = nil) throws {
    probe = fixture.directory.appending(path: "probe")
    for name in ["discovered", "started", "release", "fail"] {
      try FileManager.default.createDirectory(
        at: probe.appending(path: name), withIntermediateDirectories: true)
    }
    uploadPack = fixture.directory.appending(path: "upload-pack")
    try Data(
      """
      #!/bin/sh
      repo=$(basename "$1" .git)
      # Let ls-remote advertise HEAD before blocking the subsequent fetch.
      if mkdir "$MONO_DECK_UPDATE_PROBE/discovered/$repo" 2>/dev/null; then
        exec /usr/bin/git upload-pack "$@"
      fi
      : > "$MONO_DECK_UPDATE_PROBE/started/$repo"
      trap 'exit 143' TERM INT
      while [ ! -e "$MONO_DECK_UPDATE_PROBE/release/$repo" ]; do sleep 0.02; done
      if [ -e "$MONO_DECK_UPDATE_PROBE/fail/$repo" ]; then exit 1; fi
      exec /usr/bin/git upload-pack "$@"
      """.utf8
    ).write(to: uploadPack)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uploadPack.path)
    var runner = fixture.service.git.runner
    runner.environment["MONO_DECK_UPDATE_PROBE"] = probe.path
    if let trace { runner.environment["GIT_TRACE"] = trace.path }
    service = WorkspaceService(
      store: fixture.service.store, git: Git(runner: runner), trash: fixture.service.trashDirectory)
  }

  func configure(_ path: URL) async throws {
    _ = try await service.git.run(
      ["config", "remote.origin.uploadpack", "'\(uploadPack.path)'"], at: path)
  }
  func started() throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: probe.appending(path: "started").path))
  }
  func release(_ name: String) throws {
    try Data().write(to: probe.appending(path: "release/\(name)"))
  }
  func releaseAll() throws { for name in try started() { try release(name) } }
  func waitForStarts(_ count: Int) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline {
      if try started().count >= count { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw MonoDeckError(
      "test-timeout", "Expected \(count) concurrent update starts; got \(try started()).")
  }
}
