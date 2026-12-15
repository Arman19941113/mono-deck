import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class SetupModel {
  private let model: AppModel
  private var initialCheckCompleted = false
  private var checkedWorkspace: String?
  private var selectionWorkspace: String?
  var isPreparedForCurrentWorkspace: Bool {
    initialCheckCompleted && checkedWorkspace == model.defaults.savedWorkspacePath
  }
  var canSelectWorkspace: Bool {
    (!working || cliActivity == .checking) && !settingUp && model.canChangeWorkspace
  }
  var canContinueSetup: Bool {
    canSelectWorkspace && cliReady && cliActivity == nil && !working && selectedWorkspace != nil
      && selectionWorkspace == model.defaults.savedWorkspacePath
  }
  private var cliInstallation: CLIInstallation?
  var cliReady: Bool { cliInstallation?.available == true }
  var cliMessage: String { cliInstallation?.message ?? "" }
  var cliUserMessage: UserMessage? { cliInstallation?.userMessage }
  private(set) var cliPreviouslyInstalled = false
  private(set) var selectedWorkspace: URL?
  private(set) var working = false
  private(set) var cliActivity: CLIActivity? = .checking
  private(set) var settingUp = false
  private(set) var error: String?
  private(set) var errorDetails: String?
  private(set) var workflowSkillUnavailable = false

  init(model: AppModel) {
    self.model = model
    selectionWorkspace = model.defaults.savedWorkspacePath
    cliPreviouslyInstalled =
      model.hasSavedWorkspace || PathSafety.exists(model.installer.commandLink)
    if let check = model.startupCLIInstallation {
      cliInstallation = check
      cliActivity = nil
    }
  }

  func check() async {
    guard !working, !isPreparedForCurrentWorkspace, !model.presentation.quitPending else { return }
    initialCheckCompleted = false
    working = true
    defer {
      cliActivity = nil
      working = false
    }
    while !Task.isCancelled {
      let workspace = model.defaults.savedWorkspacePath
      synchronizeSelection()
      cliActivity = .checking
      cliInstallation = nil
      let check: CLIInstallation
      if let startup = model.takeStartupCLIInstallation() {
        check = startup
      } else {
        check = await model.installer.checkCLI()
      }
      guard !Task.isCancelled, !model.presentation.quitPending else { return }
      cliInstallation = check
      cliPreviouslyInstalled =
        model.hasSavedWorkspace || PathSafety.exists(model.installer.commandLink)
      guard workspace == model.defaults.savedWorkspacePath else { continue }
      checkedWorkspace = workspace
      initialCheckCompleted = true
      return
    }
  }

  func windowClosed() { initialCheckCompleted = false }

  func install() {
    guard !working, cliActivity == nil, !model.busy, !model.presentation.quitPending,
      model.presentation.result == nil
    else { return }
    working = true
    cliActivity = .installing
    cliInstallation = nil
    model.runSetupOperation { [self] in
      var outcome = OperationResult(command: "cli.install", workspace: nil)
      defer {
        cliPreviouslyInstalled =
          cliPreviouslyInstalled || PathSafety.exists(model.installer.commandLink)
        cliActivity = nil
        working = false
      }
      do {
        let check = try await model.installer.installCLI()
        cliInstallation = check
        outcome.status = check.available ? .success : .failed
        outcome.message = check.message
        outcome.userMessage = check.userMessage
        cliActivity = nil
        if check.available { synchronizeSelection() }
      } catch {
        var failure = CLIInstallation.unavailable(error)
        failure.message = Git.sanitize(failure.message)
        cliInstallation = failure
        outcome.status = Task.isCancelled ? .cancelled : .failed
        outcome.message = error.localizedDescription
        outcome.userMessage = failure.userMessage
      }
      if PathSafety.exists(model.installer.commandLink) {
        var item = ItemResult(.cli(path: model.installer.commandLink.path), status: outcome.status)
        item.effects = [
          .init(
            "install-cli", model.installer.commandLink.path, state: cliReady ? "applied" : "unknown"
          )
        ]
        outcome.items = [item]
      }
      return outcome
    }
  }
  func selectWorkspace(_ url: URL) {
    guard canSelectWorkspace else { return }
    synchronizeSelection()
    selectedWorkspace = url.standardizedFileURL
    clearWorkspaceError()
  }
  func continueSetup(
    confirmedTerminalPaths: Set<String> = [], onReady: @escaping @MainActor () -> Void
  ) {
    guard canContinueSetup, let root = selectedWorkspace else { return }
    do {
      try model.authorizeWorkspaceSwitch(to: root, confirmedTerminalPaths: confirmedTerminalPaths)
    } catch {
      presentError(error)
      return
    }
    working = true
    settingUp = true
    error = nil
    errorDetails = nil
    model.runSetupOperation { [self] in
      let opened = await model.workspace.openWorkspace(
        root, recoverUnregisteredResources: true, installWorkflowSkill: !workflowSkillUnavailable)
      var outcome = opened.result
      defer {
        settingUp = false
        working = false
      }
      if outcome.status != .success {
        let text = model.presentation.text
        var messages = [text.message(outcome)]
        for item in outcome.items {
          messages.append(text.message(item))
          messages += text.effectSummaries(item, workspace: outcome.workspace)
        }
        error = messages.filter { !$0.isEmpty }.joined(separator: "\n")
        errorDetails = text.resultDiagnostics(outcome)
        return outcome
      }
      if Task.isCancelled {
        outcome.status = .cancelled
        return outcome
      }
      if let error = opened.skillError {
        presentError(error)
        workflowSkillUnavailable = true
        return outcome
      }
      guard !model.presentation.quitPending else { return outcome }
      do {
        try await model.completeSetup(
          root, loaded: opened.record, confirmedTerminalPaths: confirmedTerminalPaths)
        onReady()
      } catch {
        presentError(error)
        outcome.items.append(
          ItemResult(.workspace(path: root.path), status: .failed, error: .wrap(error)))
        outcome.summarize()
      }
      return outcome
    }
  }

  private func synchronizeSelection() {
    let workspace = model.defaults.savedWorkspacePath
    if selectionWorkspace != workspace {
      selectionWorkspace = workspace
      selectedWorkspace = nil
      clearWorkspaceError()
    }
    guard selectedWorkspace == nil, let path = workspace else { return }
    selectedWorkspace = URL(fileURLWithPath: path).standardizedFileURL
  }

  private func clearWorkspaceError() {
    error = nil
    errorDetails = nil
    workflowSkillUnavailable = false
  }

  private func presentError(_ failure: Error) {
    error = model.text.message(failure)
    errorDetails = Git.sanitize(failure.localizedDescription)
  }

  enum CLIActivity { case checking, installing }
}
