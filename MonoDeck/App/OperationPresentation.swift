import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class OperationPresentation {
  private let preferences: AppPreferences
  private let operations: OperationLifecycle
  private let terminate: () -> Void
  var result: OperationResult? {
    didSet {
      isMaintenanceFailure = false
      deletionInterruption = nil
    }
  }
  var resultHost = ResultHost.main
  private(set) var isMaintenanceFailure = false
  private(set) var deletionInterruption: DeletionInterruption?
  var mainSheetVisible = false
  var message: String? { didSet { if message == nil { presentedActionMessage = nil } } }
  var messageTitle: String?
  var messageHost = ResultHost.main
  var quitPending = false
  private(set) var updateCompletion: String?
  @ObservationIgnored private var updateCompletionTask: Task<Void, Never>?
  private(set) var actionMessages: [ActionMessage] = []
  private var presentedActionMessage: ActionMessage?
  var text: InterfaceText { preferences.text }
  private var progress: OperationProgress? { operations.progress }
  private var cancelling: Bool { operations.cancelling }
  private var openingWorkspace: Bool { operations.kind == .workspace }

  init(preferences: AppPreferences, operations: OperationLifecycle, terminate: @escaping () -> Void)
  {
    self.preferences = preferences
    self.operations = operations
    self.terminate = terminate
  }

  func dismissResult() {
    result = nil
    resultHost = .main
    if quitPending { terminate() }
  }

  func presentUpdateResult(_ outcome: OperationResult, noChangesMessage: LocalizedStringResource) {
    resultHost = .main
    guard outcome.status == .success, outcome.message == nil,
      text.resultDisplayItems(outcome).isEmpty
    else {
      result = outcome
      return
    }
    result = nil
    guard !quitPending else { return }
    clearUpdateCompletion()
    updateCompletion = text.string(noChangesMessage)
    updateCompletionTask = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(3))
        try Task.checkCancellation()
      } catch { return }
      self?.clearUpdateCompletion()
    }
  }

  func clearUpdateCompletion() {
    updateCompletionTask?.cancel()
    updateCompletionTask = nil
    updateCompletion = nil
  }

  func presentMaintenanceFailure(_ result: OperationResult) {
    self.result = result
    resultHost = .main
    isMaintenanceFailure = true
  }

  func presentInterruptedDeletion(_ result: OperationResult, interruption: DeletionInterruption) {
    self.result = result
    resultHost = .main
    deletionInterruption = interruption
  }

  func presentMessage(_ message: String, title: String, host: ResultHost = .main) {
    presentedActionMessage = nil
    messageTitle = title
    messageHost = host
    self.message = message
  }

  func presentMessage(_ error: Error, title: String, host: ResultHost = .main) {
    presentMessage(
      text.string(
        .uiMessageWithDetails(text.message(error), Git.sanitize(error.localizedDescription))),
      title: title, host: host)
  }

  func enqueueActionError(_ error: Error, title: String, contextID: UUID, target: String? = nil) {
    var body = text.message(error)
    if !(error is WorkspaceActionIssue) {
      let diagnostic = Git.sanitize(error.localizedDescription)
      if !diagnostic.isEmpty, diagnostic != body {
        body = text.string(.uiMessageWithDetails(body, diagnostic))
      }
    }
    if let target { body = target + "\n\n" + body }
    let allowsDuringQuit: Bool
    if case .quitting? = error as? WorkspaceActionIssue {
      allowsDuringQuit = true
    } else {
      allowsDuringQuit = false
    }
    let value = ActionMessage(
      title: title, body: body, contextID: contextID, allowsDuringQuit: allowsDuringQuit)
    guard value != presentedActionMessage, !actionMessages.contains(value) else { return }
    actionMessages.append(value)
  }

  func discardActionMessages(outside contextID: UUID) {
    actionMessages.removeAll { $0.contextID != contextID }
    if let presentedActionMessage, presentedActionMessage.contextID != contextID { message = nil }
  }

  func presentNextActionMessage(in contextID: UUID) {
    discardActionMessages(outside: contextID)
    guard message == nil, result == nil, !mainSheetVisible,
      let value = nextActionMessage(in: contextID)
    else { return }
    actionMessages.removeAll { $0.id == value.id }
    presentMessage(value.body, title: value.title)
    presentedActionMessage = value
  }

  func nextActionMessage(in contextID: UUID) -> ActionMessage? {
    actionMessages.first { $0.contextID == contextID && (!quitPending || $0.allowsDuringQuit) }
  }

  func finishQuitIfPossible() {
    if quitPending, result == nil { terminate() }
  }

  func operationProgressPhaseText(for progress: OperationProgress?) -> String {
    if cancelling {
      if progress?.cancellable == false {
        return text.string(.uiFinishingCurrentItemBeforeCancellation)
      }
      return text.string(.uiCancelling)
    }
    return progress.map { text.phaseText($0.phase) } ?? text.string(.uiWorking)
  }

  func operationProgressSummaryText(for progress: OperationProgress?) -> String? {
    guard let progress, progress.total > 0 else { return nil }
    var parts = [text.string(.uiOfProcessed(progress.completed, progress.total))]
    if let counts = progress.counts {
      if counts.skipped > 0 { parts.append(text.string(.uiSkipped(text.number(counts.skipped)))) }
      if counts.failed > 0 { parts.append(text.string(.uiFailed(text.number(counts.failed)))) }
    }
    return parts.joined(separator: " · ")
  }

  var mainOperationProgressText: String {
    let title: String
    if cancelling {
      title = text.string(.uiCancelling)
    } else if openingWorkspace {
      title = text.string(.uiReloadingWorkspace)
    } else if let phase = progress?.phase {
      title = text.phaseText(phase)
    } else {
      title = text.string(.uiUpdatingRepositories)
    }
    guard let progress, progress.total > 0 else { return title }
    return "\(title) · \(text.number(progress.completed))/\(text.number(progress.total))"
  }

}

struct DeletionInterruption {
  struct TerminalCleanup: Equatable {
    let path: String
    let closed: Int
    let remaining: Int
  }

  let terminalCleanup: [TerminalCleanup]
  let remainingWorktreePaths: [String]
}

struct ActionMessage: Equatable {
  let id = UUID()
  let title: String
  let body: String
  let contextID: UUID
  let allowsDuringQuit: Bool

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.title == rhs.title && lhs.body == rhs.body && lhs.contextID == rhs.contextID
  }
}

enum ResultHost { case main, settings, setup }
