import AppKit
import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct WorkspaceActionTests {
  @Test(arguments: ["pending", "maintaining", "failed", "busy", "cancelling"])
  func managementRefusalsDoNotBlockExternalTools(_ state: String) async throws {
    try await withModel { model, fixture in
      let before = try Data(contentsOf: fixture.service.store.recordURL(fixture.root))
      var launched: [URL] = []
      let tool = try #require(ExternalTool.builtIn.first { $0.id == "terminal" })
      let tools = ExternalTools(
        applicationURL: { _ in fixture.directory.appending(path: "Tool.app") },
        openURL: { path, _ in launched.append(path) })
      var operationID: Int?
      switch state {
      case "pending": model.workspace.maintenanceState = .pending
      case "maintaining": model.workspace.maintenanceState = .maintaining
      case "failed": model.workspace.maintenanceState = .failed
      default:
        operationID = model.operations.begin(.management)
        if state == "cancelling" { model.operations.cancel() }
      }
      defer { if let operationID { model.operations.finish(operationID) } }
      let issue = try #require(model.workspace.managementIssue)
      model.management.requestForm(.addRepository)
      #expect(model.presentation.message == model.text.message(issue))
      #expect(model.management.sheet == nil && model.management.openingFormTask == nil)
      let opened = try makeModel(fixture, tools: tools)
      defer { TestEnvironment.removePreferences(named: opened.defaultsSuite) }
      opened.model.workspace.maintenanceState = model.workspace.maintenanceState
      let token = operationID == nil ? nil : opened.model.operations.begin(.management)
      if state == "cancelling" { opened.model.operations.cancel() }
      opened.model.openTool(tool)
      await opened.model.waitForPendingActions()
      #expect(
        launched.map(\.path) == [fixture.root.path]
          && opened.model.preferredToolIDs["Terminal"] == tool.id)
      if let token { opened.model.operations.finish(token) }
      await opened.model.workspace.stopReads()
      #expect(try Data(contentsOf: fixture.service.store.recordURL(fixture.root)) == before)
    }
  }

  @Test(arguments: [BranchUpdateScope.repositories, .worktrees])
  func updatesReportPreparationBeforeCheckingForTargets(_ scope: BranchUpdateScope) async throws {
    try await withModel(template: .emptyWorkspace) { model, _ in
      let preparing = model.text.message(WorkspaceActionIssue.preparing)
      let target = BranchUpdateTarget(scope, in: model.workspace)

      model.workspace.maintenanceState = .pending
      model.management.updateBranches(.fromDefaultBranch, target: target)
      #expect(model.presentation.message == preparing && !model.busy)
      model.dismissMessage()

      model.workspace.maintenanceState = .maintaining
      let maintenance = try #require(model.operations.begin(.workspace))
      model.management.updateBranches(.fromDefaultBranch, target: target)
      #expect(model.presentation.message == preparing && model.operations.isCurrent(maintenance))
      model.dismissMessage()
      model.operations.finish(maintenance)

      model.workspace.maintenanceState = .ready
      model.management.updateBranches(.fromDefaultBranch, target: target)
      let emptyMessage = model.text.string(
        scope == .repositories ? .uiNoRepositoriesToUpdate : .uiNoWorktreesToUpdate)
      #expect(model.presentation.message == emptyMessage && !model.busy)
    }
  }

  @Test func batchProgressStaysOnItsScopeUntilCancellationFinishes() async throws {
    try await withModel { model, fixture in
      try await fixture.prepareGroup("pickup", branchName: "feature", repositoryIDs: ["repo"])
      let workspace = model.workspace
      workspace.record = try fixture.service.store.load(fixture.root)
      let member = Resource.member(groupName: "pickup", repositoryID: "repo")
      let management = model.management
      let group = BranchUpdateScope.group("pickup")
      for scope in [group, .worktrees] {
        let update = BranchUpdate(
          command: .fromDefaultBranch, target: BranchUpdateTarget(scope, in: workspace))
        let id = try #require(model.operations.begin(.management, branchUpdate: update))
        #expect(management.sidebarUpdate(for: scope)?.total == 2)
        workspace.selection = member
        model.operations.report(
          .init("", update.command.phase, completed: 1, total: 2, activeResources: [member]),
          for: id)
        model.operations.report(update.initialProgress, for: id)
        #expect(management.sidebarUpdate(for: scope)?.completed == 1)
        #expect(management.sidebarUpdate(for: scope == group ? .worktrees : group) == nil)
        #expect(management.sidebarUpdate(for: .single(member)) == nil)
        let summary = GitSummary(head: "feature", headOID: "abc1234", base: "origin/main")
        model.operations.report(
          .init(member.path, update.command.phase, completed: 2, total: 2), for: id)
        #expect(management.isUpdating(member, from: "origin/main", summary: summary))
        management.cancelBranchUpdate()
        #expect(
          model.cancelling && !management.canCancelBranchUpdate && !model.showsMainOperationProgress
        )
        model.operations.finish(id)
        #expect(management.sidebarUpdate(for: scope) == nil)
        #expect(!management.isUpdating(member, from: "origin/main", summary: summary))
      }
    }
  }

  @Test(arguments: [true, false])
  func updateProgressStaysVisibleUntilTheComparisonIsRefreshed(_ selected: Bool) async throws {
    try await withModel { model, fixture in
      let workspace = model.workspace
      let repository = Resource.repository("repo")
      let git = fixture.service.git
      let source = fixture.directory.appending(path: "source")
      _ = try await git.run(["commit", "--allow-empty", "-m", "incoming"], at: source)
      _ = try await git.run(["push", fixture.remoteURL, "HEAD:main"], at: source)
      workspace.selection = repository
      workspace.setActive(true)
      workspace.refreshDetail(trigger: .manual)
      await workspace.details.detailTask?.value
      let summary = try #require(workspace.detail.summary)
      #expect(workspace.detail.behindCommits?.count == 1)
      #expect(workspace.details.behindStatus(for: repository)?.count == 1)

      // Hold the follow-up read so the gap between the write and comparison is deterministic.
      workspace.setActive(false)
      workspace.setVisibleResources([repository], in: fixture.root.path)
      if !selected { workspace.selection = nil }
      model.management.updateBranches(
        .fromDefaultBranch,
        target: BranchUpdateTarget(.single(repository), in: workspace, displayed: summary))
      await model.operation?.value
      #expect(!model.busy && !model.management.canCancelBranchUpdate)
      #expect(workspace.details.refreshingSidebarAfterUpdate(for: repository))
      #expect(workspace.details.behindStatus(for: repository) == nil)
      if selected {
        #expect(workspace.detail.behindCommits?.count == 1)
        workspace.selection = nil
        workspace.selection = repository
        #expect(model.management.isUpdating(repository, from: "origin/main", summary: summary))
      }
      workspace.setActive(true)
      if selected {
        await workspace.details.waitForDetail()
        #expect(workspace.detail.behindCommits?.isEmpty == true)
      } else {
        let record = try #require(workspace.record)
        await workspace.details.activateAndWaitForPreload(in: record, including: [repository])
      }
      #expect(!workspace.details.refreshingSidebarAfterUpdate(for: repository))
      #expect(workspace.details.behindStatus(for: repository) == nil)
      #expect(!model.management.isUpdating(repository, from: "origin/main", summary: summary))
    }
  }

  @Test(arguments: [false, true])
  func branchUpdateRechecksBehindRowsAfterExternalChanges(_ pruned: Bool) async throws {
    try await withModel { model, fixture in
      let workspace = model.workspace
      let repository = Resource.repository("repo")
      let git = fixture.service.git
      let source = fixture.directory.appending(path: "source")
      let record = try #require(workspace.record)
      let path = record.repositoryDirectoryURL("repo")
      _ = try await git.run(["switch", "-c", "topic"], at: path)
      _ = try await git.run(["commit", "--allow-empty", "-m", "incoming"], at: source)
      _ = try await git.run(["push", fixture.remoteURL, "HEAD:refs/heads/topic"], at: source)
      _ = try await git.run(["fetch", "origin"], at: path)
      workspace.selection = nil
      workspace.setActive(true)
      workspace.setVisibleResources([repository], in: fixture.root.path)
      try await eventually { workspace.details.behindStatus(for: repository)?.count == 1 }
      if pruned {
        _ = try await git.run(["push", fixture.remoteURL, "--delete", "topic"], at: source)
        _ = try await git.run(["fetch", "--prune", "origin"], at: path)
        try #require(await git.oid("refs/remotes/origin/topic", at: path) == nil)
      } else {
        _ = try await git.run(["merge", "--ff-only", "origin/topic"], at: path)
      }
      let scope: BranchUpdateScope = pruned ? .single(repository) : .repositories
      model.management.updateBranches(
        .fromMatchingRemoteBranch, target: BranchUpdateTarget(scope, in: workspace))
      await model.operation?.value
      if pruned {
        let item = try #require(model.presentation.result?.items.first)
        #expect(item.reasonCode == "remote-branch-missing" && item.effects.isEmpty)
      }
      #expect(!workspace.details.refreshingSidebarAfterUpdate(for: repository))
      try await eventually { workspace.details.behindStatus(for: repository) == nil }
      let head = try #require(await git.oid("HEAD", at: path))
      #expect(workspace.details.branchSummary(for: repository)?.headOID == head)
    }
  }

  @Test func batchUpdateRefreshesMenuAfterSwitchingBranchesAtTheSameCommit() async throws {
    try await withModel { model, fixture in
      let workspace = model.workspace
      let repository = Resource.repository("repo")
      let path = try #require(workspace.record?.repositoryDirectoryURL("repo"))
      workspace.selection = nil
      workspace.setActive(true)
      workspace.setVisibleResources([repository], in: fixture.root.path)
      try await eventually { workspace.details.branchSummary(for: repository)?.head == "main" }
      #expect(workspace.details.behindStatus(for: repository) == nil)
      #expect(!BranchUpdateTarget(.repositories, in: workspace).hasDistinctRemote(in: workspace))

      _ = try await fixture.service.git.run(["switch", "-c", "topic"], at: path)
      model.management.updateBranches(
        .fromDefaultBranch, target: BranchUpdateTarget(.repositories, in: workspace))
      await model.operation?.value
      try await eventually { workspace.details.branchSummary(for: repository)?.head == "topic" }
      let menu = BranchUpdateTarget(.single(repository), in: workspace)
      #expect(menu.source(for: .fromMatchingRemoteBranch) == "origin/topic")
      #expect(BranchUpdateTarget(.repositories, in: workspace).hasDistinctRemote(in: workspace))

      _ = try await fixture.service.git.run(["switch", "--detach"], at: path)
      model.management.updateBranches(
        .fromDefaultBranch, target: BranchUpdateTarget(.repositories, in: workspace))
      await model.operation?.value
      #expect(model.presentation.result?.items.first?.reasonCode == "detached-head")
      try await eventually {
        workspace.details.branchSummary(for: repository)?.detachedHeadShortOID != nil
      }
      #expect(
        BranchUpdateTarget(.single(repository), in: workspace).source(
          for: .fromMatchingRemoteBranch) == nil
      )
    }
  }

  @Test func noOpUpdateRefreshesRenamedDefaultOnLinkedWorktrees() async throws {
    try await withModel { model, fixture in
      try await fixture.prepareGroup("task", repositoryIDs: ["repo"])
      let record = try fixture.service.store.load(fixture.root)
      let workspace = model.workspace
      workspace.record = record
      workspace.selection = nil
      workspace.setActive(true)
      let repository = Resource.repository("repo")
      let member = Resource.member(groupName: "task", repositoryID: "repo")
      let rows: Set<Resource> = [repository, member]
      workspace.setVisibleResources(rows, in: record.root)
      try await eventually {
        rows.allSatisfy { workspace.details.branchSummary(for: $0)?.base == "origin/main" }
      }

      // Move both default pointers before the update without changing any commit IDs.
      let git = fixture.service.git
      let remote = fixture.directory.appending(path: "repo.git")
      let main = record.repositoryDirectoryURL("repo")
      _ = try await git.run(["branch", "trunk", "main"], at: remote)
      _ = try await git.run(["symbolic-ref", "HEAD", "refs/heads/trunk"], at: remote)
      _ = try await git.run(["fetch", "origin"], at: main)
      _ = try await git.run(["remote", "set-head", "origin", "trunk"], at: main)
      model.management.updateBranches(
        .fromDefaultBranch, target: BranchUpdateTarget(.repositories, in: workspace))
      await model.operation?.value
      try await eventually {
        rows.allSatisfy { workspace.details.branchSummary(for: $0)?.base == "origin/trunk" }
      }
      let menu = BranchUpdateTarget(.single(repository), in: workspace)
      #expect(menu.hasDistinctRemote(in: workspace))
      #expect(menu.source(for: .fromMatchingRemoteBranch) == "origin/main")
    }
  }

  @Test func missingMainWorktreeKeepsFileActionsForExistingMember() async throws {
    try await withModel { model, fixture in
      try await fixture.prepareGroup("task", repositoryIDs: ["repo"])
      let workspace = model.workspace
      let record = try fixture.service.store.load(fixture.root)
      workspace.record = record
      let repository = Resource.repository("repo")
      let member = Resource.member(groupName: "task", repositoryID: "repo")
      try FileManager.default.moveItem(
        at: record.repositoryDirectoryURL("repo"), to: fixture.directory.appending(path: "moved"))
      workspace.setActive(true)
      workspace.setVisibleResources([repository, member], in: record.root)
      try await eventually {
        workspace.state(for: repository)?.available == false
          && workspace.state(for: member)?.available == false
      }
      #expect(workspace.isActionDirectoryUnavailable(repository))
      #expect(!workspace.isActionDirectoryUnavailable(member))
      #expect(
        workspace.actionDirectory(member, in: workspace.contextID, title: .uiCopyPath)?.path
          == record.memberURL("task", "repo").path)
    }
  }

  @Test func updateMenuUsesTheClickedCheckoutWithoutReadingGitOrChangingSelection() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("pickup", branchName: "feature/store", repositoryIDs: ["repo"])
    let trace = fixture.directory.appending(path: "menu-trace")
    var git = fixture.service.git
    git.runner.environment["GIT_TRACE"] = trace.path
    let service = WorkspaceService(store: fixture.service.store, git: git)
    let model = AppModel(defaults: try fixture.makeDefaults(), service: service)
    let workspace = model.workspace
    let record = try service.store.load(fixture.root)
    let member = Resource.member(groupName: "pickup", repositoryID: "repo")
    let repository = Resource.repository("repo")
    let source = fixture.directory.appending(path: "source")
    let main = record.repositoryDirectoryURL("repo")
    let before = try #require(await git.oid("HEAD", at: main))
    _ = try await git.run(["commit", "--allow-empty", "-m", "published"], at: source)
    _ = try await git.run(["push", fixture.remoteURL, "HEAD:refs/heads/feature/store"], at: source)
    let published = try #require(await git.oid("HEAD", at: source))

    workspace.record = record
    workspace.expandedGroups = []
    let cold = BranchUpdateTarget(.worktrees, in: workspace)
    #expect(cold.hasDistinctRemote(in: workspace))
    workspace.selection = member
    await workspace.details.waitForDetail()
    workspace.selection = repository
    await workspace.details.waitForDetail()
    let commands = try Data(contentsOf: trace)
    let menu = BranchUpdateTarget(.init(row: member), in: workspace)
    #expect(menu.source(for: .fromDefaultBranch) == "origin/main")
    #expect(menu.source(for: .fromMatchingRemoteBranch) == "origin/feature/store")
    #expect(menu.hasDistinctRemote(in: workspace))
    #expect(!BranchUpdateTarget(.repositories, in: workspace).hasDistinctRemote(in: workspace))
    #expect(try Data(contentsOf: trace) == commands)
    #expect(!workspace.hasActiveReads)

    model.management.updateBranches(.fromMatchingRemoteBranch, target: menu)
    #expect(model.busy && !model.showsMainOperationProgress)
    #expect(model.management.sidebarUpdate(for: .single(member))?.total == 1)
    #expect(model.management.sidebarUpdate(for: .group("pickup")) == nil)
    let summary = try #require(menu.summary)
    #expect(model.management.isUpdating(member, from: "origin/feature/store", summary: summary))
    #expect(!model.management.isUpdating(member, from: "origin/main", summary: summary))
    #expect(
      !model.management.isUpdating(repository, from: "origin/feature/store", summary: summary))
    await model.operation?.value
    #expect(model.operations.branchUpdate == nil)
    await workspace.stopReads()
    #expect(workspace.selection == repository)
    #expect(try await git.oid("HEAD", at: main) == before)
    #expect(try await git.oid("HEAD", at: record.memberURL("pickup", "repo")) == published)
  }

  @Test func entryRequestsCoalesceReplaceAndRecheckOperationOwnership() async throws {
    try await withModel { model, _ in
      model.management.requestForm(.addRepository)
      let first = model.management.openingFormTask
      model.management.requestForm(.createGroup)
      #expect(first?.isCancelled == true)
      await model.management.openingFormTask?.value
      #expect(model.management.sheet == .create)
      let formID = model.management.formSession?.id
      model.management.requestForm(.createGroup)
      model.management.requestForm(.addRepository)
      #expect(model.management.sheet == .create && model.management.formSession?.id == formID)

      model.management.sheet = nil
      model.management.finishDismissal()
      model.management.requestForm(.addRepository)
      let operation = try #require(model.operations.begin(.management))
      await model.management.openingFormTask?.value
      #expect(model.management.sheet == nil && model.operations.isCurrent(operation))
      #expect(model.presentation.message == model.text.message(WorkspaceActionIssue.busy))
      model.operations.finish(operation)
    }
  }

  @Test(arguments: ["empty", "record", "directory", "git"])
  func entryValidationIsReadOnlyAndReportsInvalidWorkspaces(_ failure: String) async throws {
    try await withModel { model, fixture in
      let record = try #require(model.workspace.record)
      switch failure {
      case "empty":
        var empty = record
        empty.repositories = []
        try fixture.service.store.save(empty)
      case "record":
        try Data("invalid".utf8).write(to: fixture.service.store.recordURL(fixture.root))
      case "directory": try FileManager.default.removeItem(at: fixture.root)
      default: try FileManager.default.removeItem(at: fixture.root.appending(path: ".git"))
      }
      model.management.requestForm(.createGroup)
      await model.management.openingFormTask?.value
      #expect(model.management.sheet == nil && !model.busy && model.presentation.message != nil)
      #expect(model.workspace.record == record)
      if failure == "empty" {
        #expect(
          model.presentation.message == model.text.message(WorkspaceActionIssue.noRepositories))
      }
      if failure == "record" {
        #expect(
          try String(contentsOf: fixture.service.store.recordURL(fixture.root), encoding: .utf8)
            == "invalid")
      }
      if failure == "git" { #expect(!PathSafety.exists(fixture.root.appending(path: ".git"))) }
    }
  }

  @Test(arguments: ["switch-back", "removed", "replaced", "disk-only"])
  func submissionsKeepTheirWorkspaceAndFullMemberSelection(_ change: String) async throws {
    try await withModel { model, fixture in
      model.management.requestForm(.createGroup)
      await model.management.openingFormTask?.value
      try #require(model.management.sheet == .create)
      let original = try #require(model.workspace.record)
      let context = model.workspace.contextID
      var changed = original
      if change == "switch-back" {
        var other = original
        other.root = fixture.directory.appending(path: "other").path
        model.workspace.record = other
        model.workspace.record = original
        #expect(model.workspace.contextID != context)
      } else {
        if change == "replaced" {
          changed.repositories = [.init(url: "https://example.invalid/other/repo.git")]
        } else {
          changed.repositories = []
        }
        try fixture.service.store.save(changed)
        if change != "disk-only" { model.workspace.record = changed }
        #expect(model.workspace.contextID == context)
      }
      #expect(model.management.creationRepositories.map(\.id) == ["repo"])
      model.management.create("feature", members: ["repo"])
      await model.operation?.value
      let expectedMessage =
        change == "switch-back"
        ? model.text.message(WorkspaceActionIssue.workspaceChanged)
        : model.text.message(UserMessage.selectedRepositoriesChanged)
      #expect(model.management.formError == expectedMessage)
      #expect(
        model.management.sheet == .create && model.presentation.message == nil
          && model.presentation.result == nil)
      #expect(!model.busy && model.management.progressPresentation == nil)
      #expect(try fixture.service.store.load(fixture.root).groups["feature"] == nil)
      #expect(!PathSafety.exists(original.groupURL("feature")))
    }
  }

  @Test func submissionUsesTheValidatedRecordBeforeTheSidebarCatchesUp() async throws {
    try await withModel { model, fixture in
      let actual = try #require(model.workspace.record)
      var stale = actual
      stale.repositories = []
      model.workspace.record = stale
      model.management.requestForm(.createGroup)
      await model.management.openingFormTask?.value
      #expect(model.workspace.sortedRepositories.isEmpty)
      #expect(model.management.creationRepositories.map(\.id) == ["repo"])
      model.management.create("feature", members: ["repo"])
      await model.operation?.value
      #expect(model.management.formError == nil && model.management.sheet == nil)
      #expect(
        try fixture.service.store.load(fixture.root).groups["feature"]?.repositoryIDs == ["repo"])
    }
  }

  @Test(arguments: [
    ManagementSheet.add, .importRepositories, .create, .edit, .delete,
  ])
  func workspaceChangesWaitForManagementFormsToClose(_ sheet: ManagementSheet) async throws {
    try await withModel(template: .emptyWorkspace) { model, fixture in
      let original = try #require(model.workspace.record)
      let next = fixture.directory.appending(path: "next-workspace")
      try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
      model.management.sheet = sheet
      let setup = SetupModel(model: model)
      #expect(!setup.canSelectWorkspace)
      setup.selectWorkspace(next)
      #expect(setup.selectedWorkspace == nil)

      let accepted = model.changeWorkspace(next)
      await model.operation?.value
      #expect(!accepted && model.workspace.record == original)
      #expect(model.management.sheet == sheet && !model.busy)
      #expect(!PathSafety.exists(next.appending(path: ".git")))
      #expect(!PathSafety.exists(fixture.service.store.recordURL(next)))

      model.management.sheet = nil
      model.management.finishDismissal()
      #expect(setup.canSelectWorkspace)
      try #require(model.changeWorkspace(next))
      await model.operation?.value
      #expect(model.workspace.record?.root == PathSafety.canonical(next).path)
      #expect(model.presentation.result == nil && !model.busy)
    }
  }

  @Test(arguments: ["write", "switch", "quit"])
  func cancelledDeletionPreviewFinishesBeforeTheNextAction(_ action: String) async throws {
    try await withModel { model, fixture in
      let started = fixture.directory.appending(path: "preview-started")
      let stopped = fixture.directory.appending(path: "preview-stopped")
      let monitor = fixture.directory.appending(path: "preview-fsmonitor")
      // Keep a Git helper alive during cancellation so a premature write is observable.
      try Data(
        """
        #!/bin/sh
        if [ ! -e "\(started.path)" ]; then
          trap 'sleep 0.25; : > "\(stopped.path)"; exit 143' TERM INT
          : > "\(started.path)"
          while [ -e "\(started.path)" ]; do sleep 0.02; done
        fi
        printf 'test-token\\000/\\000'
        """.utf8
      ).write(to: monitor)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: monitor.path)
      let record = try #require(model.workspace.record)
      try await fixture.service.git.configureFSMonitor(
        monitor, at: record.repositoryDirectoryURL("repo"))
      model.management.prepareDelete(.repository("repo"))
      let preview = try #require(model.management.deletePreviewTask)
      do {
        try await eventually { PathSafety.exists(started) }
        model.management.sheet = nil
        model.management.finishDismissal()
        #expect(preview.isCancelled && !model.management.canConfirmDelete)
        #expect(model.management.hasPendingPreviews)
        switch action {
        case "write":
          model.management.run { service, root, progress in
            #expect(PathSafety.exists(stopped))
            return await service.createGroup(
              "next", repositoryIDs: ["repo"], at: root, progress: progress)
          }
          await (try #require(model.operation)).value
        case "switch":
          let next = fixture.directory.appending(path: "next")
          try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
          try await model.switchTo(next, loaded: WorkspaceRecord(root: next.path))
          #expect(model.workspace.record?.root == next.path)
          #expect(PathSafety.exists(stopped))
        default:
          let quit = QuitProbe()
          let delegate = AppDelegate(terminate: quit.request)
          quit.delegate = delegate
          delegate.model = model
          #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
          await delegate.terminationTask?.value
          #expect(quit.replies == [.terminateNow])
          #expect(PathSafety.exists(stopped))
        }
        await preview.value
        #expect(!model.management.hasPendingPreviews)
        let saved = try fixture.service.store.load(fixture.root)
        #expect(saved.repositories == record.repositories)
        #expect(saved.groups["next"]?.repositoryIDs == (action == "write" ? ["repo"] : nil))
      } catch {
        model.management.sheet = nil
        await preview.value
        throw error
      }
    }
  }

  @Test func workspaceContextChangesInvalidateGroupEdits() async throws {
    let other = try await Fixture(template: .singleRepository)
    defer { other.remove() }
    try await other.prepareEmptyGroup("task")
    let next = try other.service.store.load(other.root)

    try await withModel { model, fixture in
      try await fixture.prepareEmptyGroup("task")
      model.workspace.record = try fixture.service.store.load(fixture.root)
      model.management.beginEditingGroup("task")
      #expect(model.workspace.selection == .group("task") && model.management.sheet == .edit)
      try fixture.service.store.save(next)

      try await model.switchTo(other.root, loaded: next)
      #expect(model.management.sheet == nil)
      model.management.edit("task", members: ["repo"])
      await model.management.editPreviewTask?.value
      await model.operation?.value

      let original = try fixture.service.store.load(fixture.root)
      let actual = try fixture.service.store.load(other.root)
      #expect(original.groups["task"]?.repositoryIDs == [])
      #expect(actual.groups["task"]?.repositoryIDs == [])
      #expect(!PathSafety.exists(actual.memberURL("task", "repo")))
      #expect(!model.busy)
    }
  }

  @Test(arguments: [
    "missing", "file", "unreadable", "unsearchable", "symlink", "git", "uninstalled", "launch",
  ])
  func externalToolFailuresAreReportedWithoutStartingManagement(_ failure: String) async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    let target = fixture.root.appending(path: "repositories/target")
    var launches = 0
    let tools = ExternalTools(
      git: fixture.service.git,
      applicationURL: { _ in
        failure == "uninstalled" ? nil : fixture.directory.appending(path: "Tool.app")
      },
      openURL: { _, _ in
        launches += 1
        throw MonoDeckError("launch-failed", "Test launch failure")
      })
    let value = try makeModel(fixture, tools: tools)
    let model = value.model
    defer { TestEnvironment.removePreferences(named: value.defaultsSuite) }
    do {
      switch failure {
      case "missing": break
      case "file": try Data().write(to: target)
      case "symlink":
        try FileManager.default.createSymbolicLink(
          at: target, withDestinationURL: fixture.directory.appending(path: "source"))
      default:
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
      }
      let changesPermissions = failure == "unreadable" || failure == "unsearchable"
      if changesPermissions {
        try FileManager.default.setAttributes(
          [.posixPermissions: failure == "unreadable" ? 0o000 : 0o400], ofItemAtPath: target.path)
      }
      defer {
        if changesPermissions {
          try? FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: target.path)
        }
      }
      model.workspace.selection = .repository("target")
      let tool = try #require(
        ExternalTool.builtIn.first { $0.id == (failure == "git" ? "fork" : "terminal") })
      model.openTool(tool)
      await model.waitForPendingActions()
      #expect(model.presentation.message != nil && model.presentation.messageHost == .main)
      #expect(model.presentation.messageTitle == model.text.string(.uiCanTOpen(tool.name)))
      #expect(launches == (failure == "launch" ? 1 : 0))
      #expect(!model.busy && !model.hasPendingActions && model.preferredToolIDs.isEmpty)
      await model.workspace.stopReads()
    } catch {
      await model.workspace.stopReads()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func groupCreationChecksExpectedMembersAfterAcquiringTheLock(_ dryRun: Bool) async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let gate = ActionGate()
    let store = WorkspaceStore(
      support: fixture.service.store.support, waitForLockRetry: { await gate.wait() })
    let service = WorkspaceService(store: store, git: fixture.service.git)
    let original = try store.load(fixture.root)
    let lease = try store.tryLock(fixture.root)
    defer {
      lease.unlock()
      gate.release()
    }
    let creation = Task {
      await service.createGroup(
        "feature", repositoryIDs: ["repo"], at: fixture.root,
        expectedRepositories: original.repositories, dryRun: dryRun)
    }
    do {
      if !dryRun { try await gate.waitUntilStarted() }
      var changed = original
      changed.repositories = [.init(url: "https://example.invalid/replaced/repo.git")]
      try store.save(changed)
      lease.unlock()
      gate.release()
      let result = await creation.value
      #expect(result.status == .failed && result.reasonCode == "repository-selection-changed")
      #expect(result.dryRun == dryRun && result.items.allSatisfy { $0.effects.isEmpty })
      #expect(try store.load(fixture.root) == changed)
      #expect(!PathSafety.exists(original.groupURL("feature")))
    } catch {
      creation.cancel()
      lease.unlock()
      gate.release()
      _ = await creation.value
      throw error
    }
  }

  @Test func toolLaunchesCoalesceAndKeepTheClickedTarget() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    let gate = ActionGate()
    var targets: [URL] = []
    let tools = ExternalTools(
      applicationURL: { _ in fixture.directory.appending(path: "Tool.app") },
      openURL: { path, _ in
        targets.append(path)
        await gate.wait()
      })
    let value = try makeModel(fixture, tools: tools)
    let model = value.model
    defer {
      gate.release()
      TestEnvironment.removePreferences(named: value.defaultsSuite)
    }
    let tool = try #require(ExternalTool.builtIn.first { $0.id == "terminal" })
    do {
      model.openTool(tool)
      model.openTool(tool)
      model.workspace.selection = .repository("repo")
      try await gate.waitUntilStarted()
      #expect(
        targets.map(\.path) == [fixture.root.path] && !model.busy && model.workspace.canManage)
      gate.release()
      await model.waitForPendingActions()
      #expect(!model.hasPendingActions && model.preferredToolIDs["Terminal"] == tool.id)
      model.openTool(tool)
      await model.waitForPendingActions()
      #expect(
        targets.map(\.path) == [
          fixture.root.path, fixture.root.appending(path: "repositories/repo").path,
        ])
      await model.workspace.stopReads()
    } catch {
      gate.release()
      model.cancelPendingActions()
      await model.waitForPendingActions()
      await model.workspace.stopReads()
      throw error
    }
  }

  @Test(arguments: ["existing-message", "form", "result", "switch"])
  func actionFailuresWaitWithoutOverwritingPresentation(_ blocker: String) async throws {
    try await withModel { model, _ in
      switch blocker {
      case "existing-message": model.presentation.presentMessage("Existing", title: "Existing")
      case "form", "switch": model.management.sheet = .add
      default:
        model.presentation.result = .init(
          command: BranchUpdateCommand.fromDefaultBranch.rawValue,
          workspace: model.workspace.record?.root)
      }
      let tool = try #require(ExternalTool.builtIn.first { $0.id == "codex" })
      // The injected adapter has no applications, matching an app uninstalled after discovery.
      model.openTool(tool)
      await model.waitForPendingActions()
      #expect(model.presentation.actionMessages.count == 1)
      #expect(model.presentation.message == (blocker == "existing-message" ? "Existing" : nil))
      if blocker == "switch" {
        var other = try #require(model.workspace.record)
        other.root += "-other"
        model.workspace.record = other
      }
      model.management.sheet = nil
      model.presentation.result = nil
      model.dismissMessage()
      model.presentActionFailureIfPossible()
      #expect(model.presentation.actionMessages.isEmpty)
      #expect((model.presentation.message != nil) == (blocker != "switch"))
      if blocker != "switch" {
        model.openTool(tool)
        await model.waitForPendingActions()
        #expect(model.presentation.actionMessages.isEmpty)
      }
    }
  }

  @Test(arguments: ["workspace", "quit"], [false, true])
  func toolTasksDrainWithoutPublishingIntoTheirSuccessor(_ ending: String, _ fails: Bool)
    async throws
  {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    let gate = ActionGate()
    let tools = ExternalTools(
      applicationURL: { _ in fixture.directory.appending(path: "Tool.app") },
      openURL: { _, _ in
        await gate.wait()
        if fails { throw MonoDeckError("launch-failed", "Old error") }
      })
    let value = try makeModel(fixture, tools: tools)
    let model = value.model
    defer {
      gate.release()
      TestEnvironment.removePreferences(named: value.defaultsSuite)
    }
    let tool = try #require(ExternalTool.builtIn.first { $0.id == "terminal" })
    do {
      model.openTool(tool)
      try await gate.waitUntilStarted()
      if ending == "workspace" {
        let root = fixture.directory.appending(path: "next")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try #require(model.changeWorkspace(root))
        let switching = try #require(model.operation)
        await Task.yield()
        #expect(!PathSafety.exists(root.appending(path: ".git")))
        gate.release()
        await switching.value
        #expect(model.workspace.record?.root == PathSafety.canonical(root).path)
      } else {
        var requests = 0
        let delegate = AppDelegate(terminate: { _ in requests += 1 })
        delegate.model = model
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
        let termination = try #require(delegate.terminationTask)
        #expect(model.presentation.quitPending && requests == 0)
        model.management.requestForm(.addRepository)
        #expect(model.presentation.message == model.text.message(WorkspaceActionIssue.quitting))
        #expect(model.management.sheet == nil)
        model.dismissMessage()
        gate.release()
        await termination.value
        #expect(requests == 1 && delegate.terminationTask == nil)
      }
      #expect(!model.hasPendingActions && model.preferredToolIDs.isEmpty)
      #expect(model.presentation.message == nil && model.presentation.actionMessages.isEmpty)
      await model.workspace.stopReads()
    } catch {
      gate.release()
      model.cancelPendingActions()
      await model.waitForPendingActions()
      await model.workspace.stopReads()
      throw error
    }
  }

  private func withModel(
    template: FixtureTemplate = .singleRepository, _ body: (AppModel, Fixture) async throws -> Void
  ) async throws {
    let fixture = try await Fixture(template: template)
    defer { fixture.remove() }
    let value = try makeModel(fixture)
    defer { TestEnvironment.removePreferences(named: value.defaultsSuite) }
    do {
      try await body(value.model, fixture)
      await value.model.workspace.stopReads()
    } catch {
      value.model.cancelPendingActions()
      await value.model.waitForPendingActions()
      await value.model.workspace.stopReads()
      throw error
    }
  }

  private func makeModel(_ fixture: Fixture, tools: ExternalTools? = nil) throws -> (
    model: AppModel, defaultsSuite: String
  ) {
    let suite = "WorkspaceActionTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let tools = tools ?? ExternalTools(applicationURL: { _ in nil }, openURL: { _, _ in })
    let model = AppModel(defaults: defaults, service: fixture.service, toolService: tools)
    model.workspace.setActive(false)
    model.workspace.record = try fixture.service.store.load(fixture.root)
    return (model, suite)
  }
}

@MainActor private final class ActionGate {
  private var released = false
  private var started = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    started = true
    if !released { await withCheckedContinuation { waiters.append($0) } }
  }

  func waitUntilStarted() async throws { try await eventually { started } }

  func release() {
    released = true
    let pending = waiters
    waiters = []
    for waiter in pending { waiter.resume() }
  }
}
