import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class ManagementModel {
  private let service: WorkspaceService
  private let session: WorkspaceModel
  private let operations: OperationLifecycle
  private let presentation: OperationPresentation
  private let terminal: TerminalModel
  // SwiftUI can still render the closed sheet; reset its progress when the next sheet opens.
  private(set) var progressPresentation: ManagementProgressPresentation?
  var repositoryImport: RepositoryImportSelection?
  var importFileName: String?
  var formError: String? { didSet { formErrorDetails = nil } }
  var formErrorDetails: String?
  private(set) var formSession: ManagementFormSession?
  private(set) var openingFormTask: Task<Void, Never>?
  private var openingFormAction: ManagementFormAction?
  private var openingFormID = UUID()
  var sheet: ManagementSheet? {
    didSet {
      if sheet != oldValue, let action = ManagementFormAction(sheet: sheet),
        !(sheet == .add && oldValue == .importRepositories), let record = session.record
      {
        formSession = makeFormSession(action, record: record)
      }
      if sheet != .add, progressPresentation?.scanningRepositories == true { operations.cancel() }
      if sheet == nil, oldValue == .delete {
        dismissedDeletion = deletionPresentation
      }
      if let sheet, sheet != oldValue {
        progressPresentation = nil
        dismissedDeletion = nil
        // Back to Edit keeps the pending selection; newly opened forms start fresh.
        if sheet != .delete && (sheet != .edit || oldValue != .delete) {
          deleteRequest = nil
          pendingEdit = nil
          deletion = []
        }
      }
      if oldValue == .delete && sheet != .delete { cancelDeletePreview() }
      if oldValue == .edit && sheet != .edit { cancelEditPreview() }
      if oldValue == .importRepositories && sheet != .importRepositories { repositoryImport = nil }
    }
  }
  private(set) var deletion: [DeletionTarget] = []
  private(set) var deletionLoading = false
  private(set) var deletePreviewTask: Task<Void, Never>?
  private(set) var editPreviewTask: Task<Void, Never>?
  private(set) var deleteRequest: DeleteRequest?
  private(set) var pendingEdit: (groupName: String, repositoryIDs: [String])?
  // The dismissed view must not depend on deletion authorization cleared by onDismiss.
  private var dismissedDeletion: DeletionPresentation?
  private var lastMutationID: Int?
  private var deletePreviewGeneration = 0
  private var editPreviewGeneration = 0
  private var busy: Bool { operations.busy }
  private var text: InterfaceText { presentation.text }

  init(
    service: WorkspaceService, session: WorkspaceModel, operations: OperationLifecycle,
    presentation: OperationPresentation, terminal: TerminalModel
  ) {
    self.service = service
    self.session = session
    self.operations = operations
    self.presentation = presentation
    self.terminal = terminal
  }

  func contextChanged(rootChanged: Bool) {
    cancelEditPreview()
    if rootChanged {
      cancelOpeningForm()
      if let formSession, formSession.contextID != session.contextID,
        sheet == .add || sheet == .create
      {
        formError = text.message(WorkspaceActionIssue.workspaceChanged)
      }
    }
    if rootChanged, progressPresentation?.scanningRepositories == true { operations.cancel() }
    if rootChanged, sheet == .edit || sheet == .delete || sheet == .importRepositories {
      sheet = nil
    }
  }

  func finishDismissal() {
    guard sheet == nil, !busy else { return }
    formSession = nil
    deleteRequest = nil
    pendingEdit = nil
    deletion = []
  }

  var canPresentMainDialog: Bool {
    sheet == nil && presentation.result == nil && presentation.message == nil
      && !presentation.mainSheetVisible
  }

  func requestForm(_ action: ManagementFormAction) {
    guard canPresentMainDialog else { return }
    if openingFormAction == action, openingFormTask?.isCancelled == false { return }
    cancelOpeningForm()
    if let issue = session.managementIssue {
      presentEntryError(issue, title: action.failureTitle, contextID: session.contextID)
      return
    }
    guard let root = session.record?.rootURL else { return }
    let contextID = session.contextID
    let previous = openingFormTask
    let id = UUID()
    openingFormID = id
    openingFormAction = action
    openingFormTask = Task {
      defer {
        if openingFormID == id {
          openingFormTask = nil
          openingFormAction = nil
        }
      }
      await previous?.value
      do {
        try Task.checkCancellation()
        let record = try await service.read(root)
        try checkActionDirectory(root)
        try await service.git.checkRepository(root, main: true)
        try Task.checkCancellation()
        guard session.contextID == contextID, canPresentMainDialog else { return }
        if let issue = session.managementIssue { throw issue }
        if action == .createGroup, record.repositories.isEmpty {
          throw WorkspaceActionIssue.noRepositories
        }
        formError = nil
        sheet = action.sheet
        formSession = makeFormSession(action, record: record)
      } catch {
        guard !Task.isCancelled, openingFormID == id, session.contextID == contextID,
          !presentation.quitPending, !(error is CancellationError),
          (error as? MonoDeckError)?.code != "cancelled"
        else { return }
        presentEntryError(error, title: action.failureTitle, contextID: contextID)
      }
    }
  }

  func cancelOpeningForm() { openingFormTask?.cancel() }

  var creationRepositories: [WorkspaceSidebarStructure.RepositoryItem] {
    formSession?.repositories ?? session.sidebarStructure.repositories
  }

  private func makeFormSession(_ action: ManagementFormAction, record: WorkspaceRecord)
    -> ManagementFormSession
  {
    // The validated record can be newer than the sidebar when the form opens.
    let structure =
      action == .createGroup && record.repositories != session.record?.repositories
      ? WorkspaceSidebarStructure(record: record) : session.sidebarStructure
    return ManagementFormSession(
      action: action, contextID: session.contextID, record: record,
      repositories: structure.repositories)
  }

  private func presentEntryError(_ error: Error, title: LocalizedStringResource, contextID: UUID) {
    presentation.enqueueActionError(error, title: text.string(title), contextID: contextID)
    if sheet == nil { presentation.presentNextActionMessage(in: session.contextID) }
  }

  private func validateForm(_ form: ManagementFormSession) throws {
    guard session.contextID == form.contextID, formSession?.id == form.id,
      sheet == form.action.sheet || (form.action == .addRepository && sheet == .importRepositories)
    else {
      throw WorkspaceActionIssue.workspaceChanged
    }
  }

  func run(
    _ body: @escaping @Sendable (WorkspaceService, URL, ProgressHandler) async -> OperationResult,
    select: Resource? = nil,
    repositorySelection: (ids: [String], expected: [Repository])? = nil,
    branchUpdate: BranchUpdate? = nil,
    deletionTargets: [DeletionTarget] = []
  ) {
    let form = sheet == .add || sheet == .create || sheet == .importRepositories ? formSession : nil
    if let form {
      do {
        try validateForm(form)
        if let issue = session.managementIssue { throw issue }
      } catch {
        presentError(error)
        return
      }
    }
    guard let root = session.record?.rootURL, session.canManage else { return }
    let previews = cancelPreviews()
    progressPresentation = sheet == nil ? nil : .init(importFileName: importFileName)
    guard let operationID = operations.begin(.management, branchUpdate: branchUpdate) else {
      return
    }
    formError = nil
    session.invalidateReads()
    lastMutationID = operationID
    let contextID = session.contextID
    let deleting = Set(deletionTargets.map(\.resource))
    let report: ProgressHandler = { [self] progress in
      Task { @MainActor in
        guard self.operations.isCurrent(operationID), self.session.contextID == contextID
        else { return }
        self.operations.report(progress, for: operationID)
        self.progressPresentation?.progress = progress
        // Publish additions immediately; apply removals together in the final reload.
        if let snapshot = progress.snapshot, let workspace = self.session.record,
          workspace.root == snapshot.root,
          Set(workspace.registeredResources).isSubset(of: snapshot.registeredResources)
        {
          self.session.record = snapshot
        }
      }
    }
    let task = Task {
      for preview in previews { await preview.value }
      await session.waitForReadCancellation()
      if let form {
        do {
          try Task.checkCancellation()
          try validateForm(form)
          let actual = try await service.read(root)
          try Task.checkCancellation()
          try validateForm(form)
          if let repositorySelection {
            try service.validateRepositorySelection(
              repositorySelection.expected, repositoryIDs: repositorySelection.ids, record: actual)
          }
          if let issue = session.managementIssue(allowing: operationID) { throw issue }
        } catch {
          if formSession?.id == form.id {
            progressPresentation = nil
            if Task.isCancelled { sheet = nil } else { presentError(error) }
          }
          finishBeforeMutation(operationID)
          return
        }
      }
      var terminalCleanup: [DeletionInterruption.TerminalCleanup] = []
      if !deleting.isEmpty {
        let sessions = terminal.openSessions(in: root, resources: deleting)
        let cleanup = await Result {
          try await endTerminalsForDeletion(deleting, root: root, contextID: contextID)
        }
        let remaining = Set(terminal.openSessions(in: root, resources: deleting).map(\.id))
        terminalCleanup = Dictionary(grouping: sessions, by: \.resource.path).map { path, panes in
          let count = panes.count { remaining.contains($0.id) }
          return DeletionInterruption.TerminalCleanup(
            path: path, closed: panes.count - count, remaining: count)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        if case .failure(let error) = cleanup {
          guard operations.isCurrent(operationID) else { return }
          progressPresentation = nil
          let cancelled = error is CancellationError
          if let interruption = deletionInterruption(
            terminalCleanup, targets: deletionTargets, root: root)
          {
            let failure = MonoDeckError(
              "terminal-cleanup-failed", Git.sanitize(error.localizedDescription),
              userMessage: .terminalCannotEndSessions)
            let outcome = OperationResult(
              command: "terminal.cleanup", workspace: root.path,
              status: cancelled ? .cancelled : .failed, error: cancelled ? nil : failure)
            presentation.presentInterruptedDeletion(outcome, interruption: interruption)
            sheet = nil
          } else if cancelled {
            sheet = nil
          } else {
            formError = text.string(.terminalCannotEndSessions)
            formErrorDetails = Git.sanitize(error.localizedDescription)
          }
          finishBeforeMutation(operationID)
          return
        }
      }
      let outcome = await body(service, root, report)
      guard operations.isCurrent(operationID) else { return }
      let isBranchUpdate = outcome.branchUpdateCommand != nil
      if isBranchUpdate, session.contextID != contextID {
        operations.finish(operationID)
        return
      }
      if outcome.status == .failed, !outcome.hasEffects, terminalCleanup.isEmpty, sheet != nil,
        sheet != .delete,
        !presentation.quitPending
      {
        formError =
          outcome.message == nil
          ? outcome.items.filter { $0.message != nil }.map(text.message).joined(separator: "\n")
          : text.message(outcome)
        formErrorDetails = text.resultDiagnostics(outcome)
        progressPresentation = nil
        operations.finish(operationID)
        importFileName = nil
        session.startDetailPreload()
        return
      }
      session.invalidateResources(after: outcome)
      if let branchUpdate { session.details.finishBranchUpdate(branchUpdate, items: outcome.items) }
      pendingEdit = nil
      deletion = []
      if outcome.status != .success,
        let interruption = deletionInterruption(
          terminalCleanup, targets: deletionTargets, root: root)
      {
        presentation.presentInterruptedDeletion(outcome, interruption: interruption)
      } else if isBranchUpdate {
        presentation.presentUpdateResult(outcome)
      } else if outcome.status == .success && !presentation.quitPending {
        presentation.result =
          outcome.hasWarnings || outcome.command == "workspace.configuration.import" ? outcome : nil
      } else if outcome.status == .cancelled, !outcome.hasEffects, !presentation.quitPending {
        presentation.result = nil
      } else {
        presentation.result = outcome
      }
      if presentation.result == nil { presentation.resultHost = .main }
      sheet = nil
      operations.finish(operationID)
      importFileName = nil
      if presentation.quitPending, presentation.result == nil {
        presentation.finishQuitIfPossible()
        return
      }
      let selectionAtCompletion = session.selection
      // Completed effects still need a record refresh when the business task was cancelled.
      await Task { @MainActor [self] in
        await session.refreshRecord(
          refreshingSidebar: false,
          afterLoad: { [self] in
            guard lastMutationID == operationID, session.record?.rootURL == root,
              session.selection == selectionAtCompletion
            else { return }
            if let select, let workspace = session.record, workspace.contains(select) {
              session.selection = select
              if let group = select.groupName { session.expandedGroups.insert(group) }
            } else if let last = outcome.items.last(where: { $0.data?["disposition"] == "added" }),
              outcome.command == "repo.import"
            {
              session.selection = last.resource
            }
          })
      }.value
    }
    operations.attach(task, to: operationID)
  }

  private func finishBeforeMutation(_ operationID: Int) {
    operations.finish(operationID)
    session.startDetailPreload()
    presentation.finishQuitIfPossible()
  }

  func add(_ url: String, displayName: String) {
    guard formSession?.action == .addRepository, sheet == .add else {
      presentError(WorkspaceActionIssue.workspaceChanged)
      return
    }
    let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
    run(
      { service, root, progress in
        await service.addRepository(
          .init(url: url, displayNameOverride: displayName.isEmpty ? nil : displayName), at: root,
          progress: progress)
      }, select: try? Resource.repository(RepositoryIdentity(url).id))
  }
  func create(_ groupName: String, branchName: String? = nil, members repositoryIDs: [String]) {
    guard let formSession, formSession.action == .createGroup, sheet == .create else {
      presentError(WorkspaceActionIssue.workspaceChanged)
      return
    }
    let requested = Set(repositoryIDs)
    let expected = formSession.record.repositories.filter { requested.contains($0.id) }
    run(
      { service, root, progress in
        await service.createGroup(
          groupName, branchName: branchName, repositoryIDs: repositoryIDs, at: root,
          expectedRepositories: expected, progress: progress)
      }, select: .group(groupName), repositorySelection: (repositoryIDs, expected))
  }

  func beginEditingGroup(_ groupName: String) {
    session.selection = .group(groupName)
    pendingEdit = nil
    sheet = .edit
  }

  func editingRepositoryIDs(for groupName: String) -> Set<String> {
    if let pendingEdit, pendingEdit.groupName == groupName { return Set(pendingEdit.repositoryIDs) }
    return Set(session.record?.groups[groupName]?.repositoryIDs ?? [])
  }

  func edit(_ groupName: String, members repositoryIDs: [String]) {
    guard sheet == .edit, let root = session.record?.rootURL, session.canManage else { return }
    let previous = cancelEditPreview()
    editPreviewGeneration += 1
    let generation = editPreviewGeneration
    formError = nil
    editPreviewTask = Task {
      var isCurrent: Bool {
        !Task.isCancelled && editPreviewGeneration == generation && session.record?.rootURL == root
          && sheet == .edit && !busy
      }
      await previous?.value
      let preview =
        isCurrent
        ? await service.editGroupPreview(groupName, repositoryIDs: repositoryIDs, at: root)
        : nil
      // Changing sheets or starting the edit cancels any still-registered preview.
      if editPreviewGeneration == generation { editPreviewTask = nil }
      guard isCurrent, let preview else { return }
      if preview.status == .confirmationRequired {
        deletion = preview.plan?.deletions ?? []
        deleteRequest = nil
        pendingEdit = (groupName, repositoryIDs)
        sheet = .delete
      } else if preview.status == .failed {
        formError = text.message(preview)
        formErrorDetails = preview.message.map(Git.sanitize)
      } else {
        run({ service, root, progress in
          await service.editGroup(
            groupName, repositoryIDs: repositoryIDs, at: root, progress: progress)
        })
      }
    }
  }
  func prepareDelete(_ request: DeleteRequest) {
    guard let root = session.record?.rootURL, session.canManage else { return }
    let previews = cancelPreviews()
    deletePreviewGeneration += 1
    let generation = deletePreviewGeneration
    deletion = []
    formError = nil
    deleteRequest = request
    pendingEdit = nil
    sheet = .delete
    deletionLoading = true
    deletePreviewTask = Task {
      defer {
        if deletePreviewGeneration == generation { deletePreviewTask = nil }
      }
      for preview in previews { await preview.value }
      guard isCurrentDeletePreview(generation, in: root) else { return }
      let preview = await Result(catching: {
        try await service.previewDelete(request, at: root) { [self] target in
          await MainActor.run {
            guard isCurrentDeletePreview(generation, in: root) else { return }
            deletion.append(target)
          }
        }
      })
      guard isCurrentDeletePreview(generation, in: root) else { return }
      switch preview {
      case .success(let targets): deletion = targets
      case .failure(let error):
        deletion = []
        presentError(error)
      }
      deletionLoading = false
    }
  }

  private func isCurrentDeletePreview(_ generation: Int, in root: URL) -> Bool {
    !Task.isCancelled && deletePreviewGeneration == generation && session.record?.rootURL == root
      && sheet == .delete && !busy
  }

  private var hasCompleteDeletionPreview: Bool { !deletionLoading && !deletion.isEmpty }
  var deletionResources: [Resource] {
    if !hasCompleteDeletionPreview, let workspace = session.record, let deleteRequest,
      let resources = try? service.deleteResources(deleteRequest, record: workspace)
    {
      return resources
    }
    return deletion.map(\.resource)
  }
  var deletionPresentation: DeletionPresentation {
    dismissedDeletion
      ?? .init(
        request: deleteRequest, editingGroup: pendingEdit != nil, targets: deletion,
        resources: deletionResources)
  }
  var canConfirmDelete: Bool { sheet == .delete && !busy && hasCompleteDeletionPreview }
  func confirmDelete() {
    guard canConfirmDelete else { return }
    let authorization = deletion
    if let edit = pendingEdit {
      run(
        { service, root, progress in
          await service.editGroup(
            edit.groupName, repositoryIDs: edit.repositoryIDs, at: root,
            authorization: authorization,
            progress: progress)
        }, deletionTargets: authorization)
    } else if let request = deleteRequest {
      run(
        { service, root, progress in
          await service.delete(request, at: root, authorization: authorization, progress: progress)
        }, deletionTargets: authorization)
    }
  }

  private func deletionInterruption(
    _ terminalCleanup: [DeletionInterruption.TerminalCleanup], targets: [DeletionTarget], root: URL
  ) -> DeletionInterruption? {
    guard terminalCleanup.contains(where: { $0.closed > 0 }) else { return nil }
    let remainingWorktreePaths = targets.map(\.resource.path).filter {
      (try? PathSafety.child($0, of: root, allowMissing: false)) != nil
    }.sorted()
    return DeletionInterruption(
      terminalCleanup: terminalCleanup, remainingWorktreePaths: remainingWorktreePaths)
  }

  private func endTerminalsForDeletion(
    _ resources: Set<Resource>, root: URL, contextID: UUID
  ) async throws {
    try Task.checkCancellation()
    guard session.contextID == contextID, sheet == .delete, !presentation.quitPending else {
      throw CancellationError()
    }
    try await terminal.endSessions(in: root, resources: resources)
    try Task.checkCancellation()
    guard session.contextID == contextID, sheet == .delete, !presentation.quitPending else {
      throw CancellationError()
    }
  }

  func prepareRepositoryImport(_ text: String, filename: String) {
    guard let root = session.record?.rootURL, sheet == .add, session.canManage else { return }
    formError = nil
    do {
      var seen = Set<String>()
      let urls = try WorkspaceService.repositoryURLs(in: text).filter { seen.insert($0).inserted }
      guard !urls.isEmpty else {
        throw MonoDeckError("invalid-input", .noCompleteSupportedGitRepositoryURLsWereFound)
      }
      repositoryImport = .init(root: root, filename: filename, urls: urls, selectedURLs: Set(urls))
      sheet = .importRepositories
    } catch { presentError(error) }
  }
  func prepareLocalRepositoryImport(_ directories: [URL]) {
    guard let root = session.record?.rootURL, sheet == .add, session.canManage,
      !directories.isEmpty,
      let operationID = operations.begin(.management)
    else { return }
    formError = nil
    progressPresentation = .init(scanningRepositories: true)
    let report: ProgressHandler = { [self] progress in
      Task { @MainActor in
        guard operations.isCurrent(operationID), session.record?.rootURL == root, sheet == .add
        else { return }
        operations.report(progress, for: operationID)
        progressPresentation?.progress = progress
      }
    }
    let task = Task {
      await session.waitForReadCancellation()
      let outcome = await Result(catching: {
        try await service.scanLocalRepositories(in: directories, at: root, progress: report)
      })
      guard operations.isCurrent(operationID) else { return }
      operations.finish(operationID)
      progressPresentation = nil
      if presentation.quitPending {
        presentation.finishQuitIfPossible()
        return
      }
      guard !Task.isCancelled, session.record?.rootURL == root, sheet == .add else { return }
      switch outcome {
      case .success(let scan):
        if scan.urls.isEmpty {
          formError = text.string(.uiNoRepositoriesWithAccessibleRemoteAndValidDefault)
        } else {
          repositoryImport = .init(
            root: root, filename: text.string(.uiLocalRepositories), urls: scan.urls,
            selectedURLs: Set(scan.urls))
          sheet = .importRepositories
        }
      case .failure(let error):
        if MonoDeckError.wrap(error).code != "cancelled" { presentError(error) }
      }
    }
    operations.attach(task, to: operationID)
  }
  var canConfirmRepositoryImport: Bool {
    guard sheet == .importRepositories, session.canManage, let repositoryImport,
      repositoryImport.root == session.record?.rootURL
    else { return false }
    return repositoryImport.urls.contains { repositoryImport.selectedURLs.contains($0) }
  }
  func confirmRepositoryImport() {
    guard canConfirmRepositoryImport, let repositoryImport else { return }
    let urls = repositoryImport.urls.filter { repositoryImport.selectedURLs.contains($0) }
    importFileName = repositoryImport.filename
    run { service, root, progress in
      await service.importRepositories(urls, at: root, progress: progress)
    }
  }
  func importWorkspace(_ text: String, filename: String) {
    importFileName = filename
    run { service, root, progress in
      await service.importWorkspaceYAML(text, at: root, progress: progress)
    }
  }

  func updateBranches(_ command: BranchUpdateCommand, target: BranchUpdateTarget) {
    guard canPresentMainDialog else { return }
    if let issue = session.managementIssue {
      presentEntryError(issue, title: command.title, contextID: session.contextID)
      return
    }
    guard target.contextID == session.contextID else {
      presentEntryError(
        WorkspaceActionIssue.workspaceChanged, title: command.title, contextID: session.contextID)
      return
    }
    guard hasTargets(for: target.scope) else {
      let message: LocalizedStringResource =
        switch target.scope {
        case .repositories: .uiNoRepositoriesToUpdate
        case .worktrees: .uiNoWorktreesToUpdate
        case .single, .group: .actionTargetUnavailable
        }
      presentation.presentMessage(text.string(message), title: text.string(command.title))
      return
    }
    let source = target.source(for: command)
    let branch = target.summary?.head
    run(
      { service, root, progress in
        await service.updateBranches(
          at: root, command: command, scope: target.scope,
          expectedBranch: branch, expectedSource: source,
          expectedRecord: target.record, expectedIdentity: target.identity, progress: progress)
      }, branchUpdate: BranchUpdate(command: command, target: target))
  }

  func sidebarUpdate(for scope: BranchUpdateScope) -> OperationProgress? {
    guard let update = operations.branchUpdate, update.target.contextID == session.contextID,
      update.sidebarScope == scope
    else { return nil }
    return operations.progress
  }

  var hasBranchUpdate: Bool { operations.branchUpdate != nil }
  var canCancelBranchUpdate: Bool { hasBranchUpdate && operations.canCancel }

  func cancelBranchUpdate() {
    if canCancelBranchUpdate { operations.cancel() }
  }

  func isUpdating(_ resource: Resource, from source: String, summary: GitSummary) -> Bool {
    if let update = operations.branchUpdate, update.target.contextID == session.contextID,
      update.target.scope == .single(resource) || update.startedResources.contains(resource)
    {
      return update.source(in: summary) == source
    }
    return session.selection == resource && session.details.refreshingUpdateSource == source
  }

  func hasTargets(for scope: BranchUpdateScope) -> Bool {
    switch scope {
    case .repositories: !session.sidebarStructure.repositories.isEmpty
    case .worktrees: !session.sidebarStructure.groups.isEmpty
    case .group(let name): session.record?.groups[name] != nil
    case .single(let resource): session.record?.contains(resource) == true
    }
  }

  func presentError(_ error: Error) {
    formError = text.message(error)
    if !(error is WorkspaceActionIssue) {
      formErrorDetails = Git.sanitize(error.localizedDescription)
    }
  }

  var hasPendingPreviews: Bool { editPreviewTask != nil || deletePreviewTask != nil }

  func cancelPreviews() -> [Task<Void, Never>] {
    [cancelEditPreview(), cancelDeletePreview()].compactMap { $0 }
  }

  @discardableResult private func cancelDeletePreview() -> Task<Void, Never>? {
    if deletionLoading { deletion = [] }
    let task = deletePreviewTask
    task?.cancel()
    deletionLoading = false
    return task
  }

  @discardableResult private func cancelEditPreview() -> Task<Void, Never>? {
    let task = editPreviewTask
    task?.cancel()
    return task
  }

}

enum ManagementSheet: String, Identifiable {
  case add, importRepositories, create, edit, delete
  var id: String { rawValue }
}
enum ManagementFormAction {
  case addRepository, createGroup

  init?(sheet: ManagementSheet?) {
    switch sheet {
    case .add: self = .addRepository
    case .create: self = .createGroup
    default: return nil
    }
  }

  var sheet: ManagementSheet { self == .addRepository ? .add : .create }
  var failureTitle: LocalizedStringResource {
    self == .addRepository ? .uiCanTAddRepository : .actionCannotCreateGroup
  }
}
struct ManagementFormSession {
  let id = UUID()
  let action: ManagementFormAction
  let contextID: UUID
  let record: WorkspaceRecord
  let repositories: [WorkspaceSidebarStructure.RepositoryItem]
}
struct RepositoryImportSelection {
  let root: URL
  let filename: String
  let urls: [String]
  var selectedURLs: Set<String>
}
struct ManagementProgressPresentation {
  var progress: OperationProgress?
  var importFileName: String?
  var scanningRepositories = false
}
struct DeletionPresentation {
  struct Row: Identifiable {
    let resource: Resource
    let target: DeletionTarget?

    var id: Resource.ID { resource.id }
  }

  let request: DeleteRequest?
  let editingGroup: Bool
  let targets: [DeletionTarget]
  let resources: [Resource]

  var rows: [Row] {
    let ordered = resources.filter { $0.kind != .member } + resources.filter { $0.kind == .member }
    let targetsByResource = Dictionary(
      targets.map { ($0.resource, $0) }, uniquingKeysWith: { first, _ in first })
    return ordered.map { Row(resource: $0, target: targetsByResource[$0]) }
  }

  var confirmationTitle: LocalizedStringResource {
    switch request {
    case .repository: .uiDeleteRepository
    case .group: .uiDeleteWorktreeGroup
    default: memberCount > 1 ? .dialogDeleteMemberWorktrees(memberCount) : .uiDeleteMemberWorktree
    }
  }

  var progressTitle: LocalizedStringResource {
    if editingGroup { return .uiEditingWorktreeGroup }
    return switch request {
    case .repository: .dialogDeletingRepository
    case .group: .dialogDeletingWorktreeGroup
    default: memberCount > 1 ? .dialogDeletingMemberWorktrees : .dialogDeletingMemberWorktree
    }
  }

  private var memberCount: Int {
    switch request {
    case .member: 1
    case .members(_, let repositoryIDs): repositoryIDs.count
    default: resources.filter { $0.kind == .member }.count
    }
  }
}
extension Result where Failure == Error {
  init(catching body: () async throws -> Success) async {
    do { self = .success(try await body()) } catch { self = .failure(error) }
  }
}
