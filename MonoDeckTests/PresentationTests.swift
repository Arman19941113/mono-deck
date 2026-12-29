import Foundation
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct PresentationTests {
  @Test(arguments: [AppLocale.english, .simplifiedChinese])
  func workspaceOpeningTitlesDistinguishCancellationAndPartialCompletion(_ locale: AppLocale) {
    let text = InterfaceText(locale: locale)
    let cancelled = OperationResult(command: "workspace.open", workspace: nil, status: .cancelled)
    let partial = OperationResult(
      command: "workspace.open", workspace: nil, status: .partialSuccess)
    let failed = OperationResult(command: "workspace.open", workspace: nil, status: .failed)
    #expect(
      text.resultTitle(cancelled)
        == (locale == .english ? "Opening the workspace was cancelled" : "已取消打开工作区"))
    #expect(
      text.resultTitle(partial)
        == (locale == .english ? "Opening the workspace was partially completed" : "打开工作区的操作部分完成"))
    #expect(text.resultTitle(cancelled) != text.resultTitle(failed))
    #expect(text.resultTitle(partial) != text.resultTitle(failed))
    #expect(
      text.resultTitle(failed, isWorkspaceMaintenance: true)
        == text.string(.resultWorkspaceMaintenanceFailed))
    #expect(
      text.resultTitle(cancelled, isWorkspaceMaintenance: true)
        == text.string(.resultWorkspaceMaintenanceCancelled))
  }

  @Test(arguments: [AppLocale.english, .simplifiedChinese])
  func repositoryResultsDistinguishRetainedAdditionsFromCompletedSetup(_ locale: AppLocale) {
    let text = InterfaceText(locale: locale)
    var added = ItemResult(.repository("repo"), status: .failed)
    added.data = ["disposition": "added"]
    let retained = OperationResult(
      command: "repo.add", workspace: nil, status: .failed, items: [added])
    let failed = OperationResult(command: "repo.add", workspace: nil, status: .failed)
    #expect(
      text.resultTitle(retained)
        == (locale == .english ? "Repository added, but setup is incomplete" : "仓库已添加，但后续设置未完成"))
    #expect(text.resultTitle(retained) != text.resultTitle(failed))
    #expect(text.resultStatus(added) == text.resultTitle(retained))
    let batch = OperationResult(
      command: "repo.import", workspace: nil, status: .partialSuccess,
      items: [ItemResult(.repository("other")), added])
    #expect(text.resultDisplayItems(batch).map(\.resource) == batch.items.map(\.resource))
    #expect(text.resultSummaryText(batch) == nil)
    #expect(
      text.batchStatus(added)
        == (locale == .english ? "Added · Setup incomplete" : "已添加 · 设置未完成"))
  }

  @Test(arguments: ["workspace.configuration.import", "group.edit"])
  func interruptedBatchesKeepCompletedAndPendingWorktrees(_ command: String) {
    let text = InterfaceText(locale: .english)
    var created = ItemResult(.member(groupName: "task", repositoryID: "first"))
    created.effects = [.init("create-worktree", created.resource.path)]
    let pending = ItemResult.notProcessed(.member(groupName: "task", repositoryID: "second"))
    let result = OperationResult(
      command: command, workspace: nil, status: .cancelled, items: [created, pending])
    #expect(text.resultSummaryText(result) == nil)
    #expect(text.resultDisplayItems(result).map(text.batchStatus) == ["Created", "Not processed"])
  }

  @Test(arguments: [BranchUpdateCommand.fromDefaultBranch, .fromMatchingRemoteBranch])
  func branchUpdateFinishesSilentlyOnSuccessAndReportsInterruptedWork(
    _ command: BranchUpdateCommand
  )
    async throws
  {
    try await withModel { model in
      let resource = Resource.member(groupName: "feature", repositoryID: "repo")
      var current = ItemResult(.group("feature"))
      current.data = ["disposition": "up-to-date"]
      let unchanged = [current]
      model.management.run { _, root, _ in
        .init(command: command.rawValue, workspace: root.path, items: unchanged)
      }
      await (try #require(model.operation)).value
      #expect(model.presentation.result == nil && !model.busy)

      for status in [OperationStatus.success, .skipped, .failed, .cancelled] {
        var item = ItemResult(resource, status: status)
        if status == .success { item.data = ["disposition": "updated"] }
        let items = unchanged + [item]
        model.management.run { _, root, _ in
          var result = OperationResult(
            command: command.rawValue, workspace: root.path, items: items)
          result.summarize(cancelled: status == .cancelled)
          return result
        }
        await (try #require(model.operation)).value
        if status == .success {
          #expect(model.presentation.result == nil)
          continue
        }
        let result = try #require(model.presentation.result)
        let displayed = model.text.resultDisplayItems(result)
        #expect(displayed.map(\.resource) == [resource])
        #expect(displayed.first?.status == status)
        #expect(model.text.resultSummaryText(result) == nil)
        model.presentation.dismissResult()
      }

      model.management.run { _, root, _ in
        .init(
          command: command.rawValue, workspace: root.path, status: .failed,
          error: MonoDeckError("workspace-record-missing", "Workspace record missing"))
      }
      await (try #require(model.operation)).value
      #expect(model.presentation.result?.reasonCode == "workspace-record-missing")
    }
  }

  @Test(arguments: [AppLocale.english, .simplifiedChinese])
  func updatesShowRowStatusesAndKeepCancellationInTheTitle(_ locale: AppLocale) {
    let text = InterfaceText(locale: locale)
    var unchanged = ItemResult(.repository("current"))
    unchanged.data = ["disposition": "up-to-date"]
    let skipped = ItemResult(
      .repository("dirty"), status: .skipped,
      error: MonoDeckError("working-tree-dirty", .workingTreeHasChanges))
    var result = OperationResult(
      command: BranchUpdateCommand.fromDefaultBranch.rawValue, workspace: nil,
      status: .partialSuccess,
      items: [unchanged, skipped])
    #expect(text.resultTitle(result) == text.string(.uiUpdateFromDefaultBranch))
    #expect(text.resultSummaryText(result) == nil)
    #expect(text.resultDisplayItems(result).map(\.resource) == [skipped.resource])
    let pending = ItemResult.notProcessed(.repository("pending"))
    result.items += [ItemResult(.repository("updated")), pending]
    result.summarize(cancelled: true)
    #expect(text.resultSummaryText(result) == nil)
    #expect(text.resultTitle(result) == text.string(.resultUpdateFromDefaultBranchCancelled))
    #expect(
      text.resultDisplayItems(result).map(\.resource) == [
        skipped.resource, .repository("updated"), pending.resource,
      ])
    #expect(text.updateStatus(pending) == text.string(.uiNotProcessed))

    let interrupted = OperationResult(
      command: BranchUpdateCommand.fromMatchingRemoteBranch.rawValue, workspace: nil,
      status: .cancelled,
      items: [ItemResult(.repository("active"), status: .cancelled), pending])
    #expect(text.resultSummaryText(interrupted) == nil)
    #expect(
      text.resultTitle(interrupted) == text.string(.resultUpdateFromMatchingRemoteBranchCancelled))
    #expect(text.updateStatus(interrupted.items[0]) == text.string(.uiCancelled))
  }

  @Test(arguments: [AppLocale.english, .simplifiedChinese])
  func updateSkipGuidanceOnlyAppliesToRecognizedSkippedItems(_ locale: AppLocale) throws {
    let text = InterfaceText(locale: locale)
    let item = ItemResult(
      .member(groupName: "task", repositoryID: "repo"), status: .skipped,
      error: MonoDeckError("rebase-merges", .worktreeRebaseContainsMerges))
    #expect(
      text.updateStatus(item)
        == (locale == .english ? "Skipped · Merge commits" : "已跳过 · 包含合并提交"))
    #expect(text.resultStatus(item) == text.string(.uiSkipped2))
    let skip = try #require(text.updateSkip(item))
    #expect(text.string(skip.detail) == text.string(.uiUpdateSkipMergesDetail))
    #expect(text.string(skip.advice) == text.string(.uiUpdateSkipMergesAdvice))

    let missing = ItemResult(
      .repository("repo"), status: .skipped,
      error: MonoDeckError("remote-branch-missing", .remoteBranchMissing("origin/feature/pickup")))
    let missingSkip = try #require(text.updateSkip(missing))
    #expect(text.string(missingSkip.detail).contains("origin/feature/pickup"))

    let protectedPaths = ItemResult(
      .group("task"), status: .skipped,
      error: MonoDeckError("path-conflict", .worktreeRebaseProtectedPaths))
    let reservedPath = ItemResult(
      .group("task"), status: .failed,
      error: MonoDeckError("path-conflict", .groupCommitTracksReservedResourcePath))
    #expect(text.updateSkip(protectedPaths) != nil)
    #expect(text.updateSkip(reservedPath) == nil)
    #expect(text.updateStatus(reservedPath) == text.string(.uiFailed2))

    let unknown = ItemResult(
      item.resource, status: .skipped, error: MonoDeckError("unknown", "Unknown"))
    #expect(text.updateSkip(unknown) == nil)
    #expect(text.updateStatus(unknown) == text.string(.uiSkipped2))
  }

  @Test(arguments: [AppLocale.english, .simplifiedChinese])
  func updatesReportNewDefaultBranchesAndConflictedRebases(_ locale: AppLocale) {
    let text = InterfaceText(locale: locale)
    var current = ItemResult(.repository("repo"))
    current.data = [
      "disposition": "up-to-date", "previous-base": "origin/old", "base": "origin/new",
    ]
    current.effects = [.init("update-default-branch", "origin/new")]
    let update = OperationResult(
      command: BranchUpdateCommand.fromDefaultBranch.rawValue, workspace: nil, items: [current])
    #expect(text.resultDisplayItems(update).map(\.resource) == [current.resource])
    #expect(text.resultStatus(current) == text.string(.uiUpdatedDefaultBranch))

    let conflict = ItemResult(
      .member(groupName: "task", repositoryID: "repo"), status: .failed,
      error: MonoDeckError("rebase-conflict", .worktreeRebaseConflict))
    #expect(text.resultStatus(conflict) == text.string(.uiRebaseConflictNeedsAttention))
    #expect(
      text.resultMessage(conflict, overallMessage: nil)
        == text.string(.messageWorktreeRebaseConflict))
  }

  @Test func repositoryAdditionFailureKeepsFormAndClearsDetailsWithTheError() async throws {
    try await withModel { model in
      let record = model.workspace.record
      model.management.sheet = .add
      let raw = "Git ls-remote failed (128). ERROR: Repository not found."
      model.management.run { _, root, _ in
        .init(
          command: "repo.add", workspace: root.path, status: .failed,
          items: [
            ItemResult(
              .repository("missing"), status: .failed, error: MonoDeckError("git-failed", raw))
          ])
      }
      await (try #require(model.operation)).value
      #expect(model.management.sheet == .add && model.presentation.result == nil && !model.busy)
      #expect(model.management.formError != nil && model.management.formErrorDetails == raw)
      #expect(model.workspace.record == record)
      model.management.formError = nil
      #expect(model.management.formErrorDetails == nil)
    }
  }

  @Test func successfulCreationPreservesWarningsAndTheirEffects() async throws {
    try await withModel { model in
      model.management.sheet = .create
      var item = ItemResult(.member(groupName: "feature", repositoryID: "repo"))
      item.effects = [.init("create-worktree", item.resource.path)]
      item.data = [
        "warning-code": "branch-behind-base", "reused-branch": "feature",
        "comparison-base": "origin/main", "behind-count": "1",
      ]
      let warning = UserMessage.branchReuseBehind("feature", 1, "origin/main", isWorkspace: false)
      item.userMessage = warning
      item.message = warning.englishDescription
      let outcome = OperationResult(
        command: "group.create", workspace: try #require(model.workspace.record).root, items: [item]
      )
      model.management.run { _, _, _ in outcome }
      await (try #require(model.operation)).value
      #expect(model.management.sheet == nil && !model.busy)
      let result = try #require(model.presentation.result)
      #expect(result.status == .success && result.exitCode == 0)
      let displayed = try #require(result.items.first)
      #expect(displayed.data == item.data && displayed.message == item.message)
      #expect(displayed.effects == item.effects)
      let decoded = try JSONDecoder().decode(ItemResult.self, from: JSONEncoder().encode(displayed))
      let text = InterfaceText(locale: .simplifiedChinese)
      #expect(displayed.userMessage == warning && decoded.userMessage == nil)
      #expect(text.resultMessage(displayed, overallMessage: nil) == text.message(warning))
      #expect(text.resultMessage(decoded, overallMessage: nil) == text.message(warning))
    }
  }

  @Test func cancellingDeletionPreservesContentAndCleansUpAfterDismissal() async throws {
    let fixture = try await Fixture(template: .singleRepository)
    defer { fixture.remove() }
    try await fixture.prepareGroup("feature", repositoryIDs: ["repo"])
    let record = try fixture.service.store.load(fixture.root)
    let defaults = try fixture.makeDefaults()
    defaults.set(record.root, forKey: "workspace")
    let model = AppModel(defaults: defaults, service: fixture.service)
    model.workspace.record = record
    for editing in [false, true] {
      if editing {
        model.management.sheet = .edit
        model.management.edit("feature", members: [])
        await model.management.editPreviewTask?.value
      } else {
        model.management.prepareDelete(.repository("repo"))
        await model.management.deletePreviewTask?.value
      }
      try #require(model.management.canConfirmDelete)
      let progressTitle = model.text.string(model.management.deletionPresentation.progressTitle)
      #expect(
        progressTitle
          == model.text.string(editing ? .uiEditingWorktreeGroup : .dialogDeletingRepository))
      model.management.sheet = nil
      #expect(!model.management.canConfirmDelete)
      #expect(!model.busy && model.operation == nil && model.management.progressPresentation == nil)
      model.management.finishDismissal()
      #expect(
        model.management.deleteRequest == nil && model.management.pendingEdit == nil
          && model.management.deletion.isEmpty && model.management.deletionResources.isEmpty)
      model.management.confirmDelete()
      #expect(model.operation == nil && model.workspace.record == record)
      #expect(try fixture.service.store.load(fixture.root) == record)
      #expect(
        PathSafety.exists(record.repositoryDirectoryURL("repo"))
          && PathSafety.exists(record.groupURL("feature"))
          && PathSafety.exists(record.memberURL("feature", "repo")))
    }
  }

  @Test(arguments: ["partial-success", "cancelled"])
  func repositoryImportRetainsCompletedEffectsAndUnprocessedItems(_ status: String) async throws {
    try await withModel { model in
      model.management.sheet = .add
      model.management.run { _, root, _ in
        var added = ItemResult(.repository("added"))
        added.effects = [.init("update-ignore", root.appending(path: ".gitignore").path)]
        let remaining =
          status == "cancelled"
          ? ItemResult.notProcessed(.repository("remaining"))
          : ItemResult(.repository("remaining"), status: .failed)
        return OperationResult(
          command: "repo.import", workspace: root.path, status: OperationStatus(rawValue: status)!,
          items: [added, remaining])
      }
      await (try #require(model.operation)).value
      let result = try #require(model.presentation.result)
      #expect(!model.busy && model.management.sheet == nil && result.status.rawValue == status)
      #expect(result.items.map(\.resource) == [.repository("added"), .repository("remaining")])
      #expect(result.items.first?.effects.count == 1)
      #expect(result.items.last?.status.rawValue == (status == "cancelled" ? "skipped" : "failed"))
      #expect(result.items.last?.reasonCode == (status == "cancelled" ? "not-processed" : nil))
      #expect(model.management.progressPresentation != nil)
    }
  }

  @Test func settingsImportShowsSuccessAndDismissesCancellationWithoutEffects() async throws {
    try await withModel { model in
      for (status, effects, quitting, presentsResult) in [
        ("success", true, false, true), ("success", false, false, true),
        ("skipped", false, false, true), ("failed", false, false, true),
        ("partial-success", true, false, true),
        ("cancelled", false, false, false), ("cancelled", true, false, true),
        ("success", true, true, true),
      ] {
        model.presentation.quitPending = false
        model.presentation.resultHost = .settings
        model.management.run { _, root, _ in
          var item = ItemResult(.repository("repo"), status: OperationStatus(rawValue: status)!)
          if effects {
            item.effects = [.init("update-ignore", root.appending(path: ".gitignore").path)]
          }
          if status == "success", !effects {
            item.status = .skipped
            item.reasonCode = "already-exists"
            item.data = ["disposition": "already-exists"]
          }
          return OperationResult(
            command: "workspace.configuration.import", workspace: root.path,
            status: OperationStatus(rawValue: status)!, items: [item])
        }
        #expect(model.busy && model.presentation.resultHost == .settings)
        model.presentation.quitPending = quitting
        let operation = try #require(model.operation)
        await operation.value
        #expect(!model.busy)
        #expect((model.presentation.result != nil) == presentsResult)
        #expect(model.presentation.resultHost == (presentsResult ? .settings : .main))
        if status == "success", !effects {
          let result = try #require(model.presentation.result)
          #expect(
            model.text.resultTitle(result) == model.text.string(.resultWorkspaceImportUnchanged))
        } else if status == "skipped" {
          let result = try #require(model.presentation.result)
          #expect(
            model.text.resultTitle(result) == model.text.string(.resultWorkspaceImportSkipped))
        }
        model.presentation.quitPending = false
        model.presentation.dismissResult()
      }
    }
  }

  @Test(arguments: ["message", "sheet", "result", "sheet-dismissal", "background"])
  func detailFailuresWaitForPresentationWithoutOverwritingOtherUI(_ blocker: String) async throws {
    try await withModel { model in
      try await failMissingRepository(model)
      let failure = try #require(model.workspace.details.pendingFailure)
      switch blocker {
      case "message": model.presentation.presentMessage("Existing message", title: "Existing title")
      case "sheet": model.management.sheet = .add
      case "result":
        model.presentation.result = .init(
          command: BranchUpdateCommand.fromDefaultBranch.rawValue, workspace: failure.workspace)
      case "sheet-dismissal": model.presentation.mainSheetVisible = true
      default: model.workspace.setActive(false)
      }
      #expect(model.detailFailurePresentationID == nil)
      model.presentDetailFailureIfPossible()
      #expect(model.workspace.details.pendingFailure?.id == failure.id)
      #expect(model.presentation.message == (blocker == "message" ? "Existing message" : nil))
      switch blocker {
      case "message": model.dismissMessage()
      case "sheet": model.management.sheet = nil
      case "result": model.presentation.dismissResult()
      case "sheet-dismissal": model.presentation.mainSheetVisible = false
      default: model.workspace.setActive(true, refresh: false)
      }
      #expect(model.detailFailurePresentationID == failure.id)
      model.presentDetailFailureIfPossible()
      #expect(model.presentation.message != nil)
      #expect(
        model.presentation.messageHost == .main && model.workspace.details.pendingFailure == nil)
    }
  }

  @Test(arguments: ["selection", "workspace", "cancellation"])
  func delayedDetailFailureIsDiscardedWhenContextEnds(_ change: String) async throws {
    try await withModel { model in
      try await failMissingRepository(model)
      let failure = try #require(model.workspace.details.pendingFailure)
      model.presentation.presentMessage("Existing message", title: "Existing title")
      switch change {
      case "selection":
        model.workspace.selection = nil
        model.workspace.selection = failure.resource
      case "workspace":
        var record = try #require(model.workspace.record)
        record.root += "/other-workspace"
        model.workspace.record = record
        model.workspace.selection = failure.resource
      default: model.workspace.details.pause()
      }
      model.dismissMessage()
      model.presentDetailFailureIfPossible()
      #expect(model.workspace.details.pendingFailure == nil && model.presentation.message == nil)
      if change != "cancellation" {
        await model.workspace.details.detailTask?.value
        let next = try #require(model.workspace.details.pendingFailure)
        #expect(next.id != failure.id && next.generation != failure.generation)
        model.presentDetailFailureIfPossible()
        #expect(model.presentation.message != nil)
      }
    }
  }

  private func failMissingRepository(_ model: AppModel) async throws {
    var record = try #require(model.workspace.record)
    record.repositories = [Repository(url: "https://mono-deck-test.invalid/repo.git")]
    model.workspace.record = record
    model.workspace.selection = .repository("repo")
    await model.workspace.details.detailTask?.value
    #expect(model.workspace.details.failureForPresentation != nil)
  }

  private func withModel(_ body: (AppModel) async throws -> Void) async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(
      path: "mono-deck-presentation-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = directory.lastPathComponent
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { TestEnvironment.removePreferences(named: suite) }
    let service = WorkspaceService(store: .init(support: directory.appending(path: "support")))
    let record = WorkspaceRecord(root: PathSafety.canonical(directory).path)
    try service.store.save(record)
    let model = AppModel(defaults: defaults, service: service)
    model.workspace.record = record
    // Result handling needs no saved launch preference or Git reload; real operations are tested separately.
    do {
      try await body(model)
      await model.workspace.stopReads()
    } catch {
      await model.workspace.stopReads()
      throw error
    }
  }
}
