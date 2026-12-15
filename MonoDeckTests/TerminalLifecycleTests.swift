import AppKit
import Foundation
import SwiftUI
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct TerminalLifecycleTests {
  @Test func switchingBetweenOpenSessionsKeepsTheSelectedTerminalAttached() async throws {
    try await withModel(groups: ["feature", "other"]) { model, fixture in
      let first = try await startSession(in: fixture, model: model)
      let second = try await startSession(in: fixture, model: model, group: "other")
      first.showsSidebarActivity = true
      model.workspace.selectTerminal(.group("feature"))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1024, height: 720),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.contentView = NSHostingView(rootView: ContentView(model: model))
      window.isReleasedWhenClosed = false
      // An offscreen layout alone doesn't exercise SwiftUI's removal of the old panel.
      window.alphaValue = 0
      window.orderBack(nil)
      defer { window.close() }

      @MainActor func waitForAttachment(_ process: TerminalProcessStub) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while process.view.window !== window, ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(20))
        }
        try #require(process.view.window === window)
      }

      try await waitForAttachment(first)
      model.workspace.selectSidebarRow(.group("other"))
      try await waitForAttachment(second)
      #expect(first.view.window == nil)
      model.workspace.selectTerminal(.group("feature"))
      try await waitForAttachment(first)
      #expect(second.view.window == nil)
      try await model.terminal.endSessions()
    }
  }

  @Test func workspaceSwitchEndsOnlyTheOldWorkspacesSessions() async throws {
    try await withModel { model, fixture in
      let next = try await Fixture(template: .emptyWorkspace)
      defer { next.remove() }
      try await next.prepareEmptyGroup("feature")
      let original = try await startSession(in: fixture, model: model)
      let other = try await startSession(in: next, model: model)

      #expect(!model.changeWorkspace(next.root))
      #expect(
        original.stopCount == 0
          && model.workspace.record?.root == PathSafety.canonical(fixture.root).path)
      let paths = model.terminalPathsForWorkspaceChange(to: next.root)
      #expect(paths == ["worktrees/feature"])
      try #require(model.changeWorkspace(next.root, confirmedTerminalPaths: Set(paths)))
      await model.operation?.value

      #expect(model.workspace.record?.root == PathSafety.canonical(next.root).path)
      #expect(original.stopCount == 1 && other.stopCount == 0)
      #expect(model.terminal.activePaths(in: fixture.root).isEmpty)
      #expect(model.terminal.activePaths(in: next.root) == paths)
      await model.workspace.stopReads()
    }
  }

  @Test func failedWorkspaceSwitchKeepsTheOriginalSession() async throws {
    try await withModel { model, fixture in
      let original = try await startSession(in: fixture, model: model)
      let missing = fixture.directory.appending(path: "missing-workspace")
      let paths = model.terminalPathsForWorkspaceChange(to: missing)
      try #require(
        model.changeWorkspace(
          missing, requireExistingRecord: true, confirmedTerminalPaths: Set(paths)))
      await model.operation?.value

      #expect(model.presentation.result?.status == .failed)
      #expect(model.workspace.record?.root == PathSafety.canonical(fixture.root).path)
      #expect(original.stopCount == 0)
      #expect(model.terminal.activePaths(in: fixture.root) == paths)
    }
  }

  @Test func setupRequiresAuthorizationBeforeSwitchingWorkspaces() async throws {
    try await withModel { model, fixture in
      let next = try await Fixture(template: .emptyWorkspace)
      defer { next.remove() }
      let original = try await startSession(in: fixture, model: model)
      let currentRoot = model.workspace.record?.root
      let record = try next.service.store.load(next.root)

      await #expect(throws: MonoDeckError.self) {
        try await model.completeSetup(next.root, loaded: record)
      }
      #expect(model.workspace.record?.root == currentRoot)
      #expect(original.stopCount == 0)

      let setup = SetupModel(model: model)
      await setup.check()
      setup.selectWorkspace(next.root)
      try #require(setup.canContinueSetup)
      var ready = false
      setup.continueSetup { ready = true }
      #expect(!ready && model.operation == nil && setup.error != nil)
      #expect(model.workspace.record?.root == currentRoot)
      #expect(original.stopCount == 0)

      let paths = model.terminalPathsForWorkspaceChange(to: next.root)
      setup.continueSetup(confirmedTerminalPaths: Set(paths)) { ready = true }
      await (try #require(model.operation)).value
      #expect(ready && model.workspace.record?.root == record.root)
      #expect(original.stopCount == 1)
    }
  }

  @Test func deletionWaitsForTheTargetSessionToEnd() async throws {
    try await withModel { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      process.stopError = TerminalProcessStopError.timedOut

      model.management.prepareDelete(.group("feature"))
      await model.management.deletePreviewTask?.value
      #expect(model.management.deletionPresentation.terminalPaths == ["worktrees/feature"])
      try #require(model.management.canConfirmDelete)
      model.management.confirmDelete()
      await model.operation?.value

      #expect(process.stopCount == 1)
      #expect(model.management.formError != nil)
      #expect(PathSafety.exists(fixture.root.appending(path: "worktrees/feature")))
      #expect(model.terminal.activePaths(in: fixture.root) == ["worktrees/feature"])
    }
  }

  @Test(arguments: [false, true])
  func interruptedDeletionReportsEndedSessionsAndRemainingWorktrees(_ cancel: Bool) async throws {
    try await withModel { model, fixture in
      let resource = Resource.group("feature")
      model.workspace.selection = resource
      let context = model.workspace.contextID
      let process = try await startSession(in: fixture, model: model)
      process.holdStop = true
      defer { process.releaseStop() }
      model.management.prepareDelete(.group("feature"))
      await model.management.deletePreviewTask?.value
      try #require(model.management.canConfirmDelete)
      model.management.confirmDelete()
      let operation = try #require(model.operation)
      try await process.waitForStop()

      let worktree = fixture.root.appending(path: "worktrees/feature")
      if cancel {
        model.operations.cancel()
      } else {
        _ = try await fixture.service.git.run(["switch", "-c", "changed-branch"], at: worktree)
      }
      process.releaseStop()
      await operation.value

      #expect(model.presentation.result?.status == (cancel ? .cancelled : .failed))
      if !cancel { #expect(model.presentation.result?.reasonCode == "confirmation-changed") }
      let interruption = try #require(model.presentation.deletionInterruption)
      #expect(interruption.endedTerminalPaths == ["worktrees/feature"])
      #expect(interruption.remainingWorktreePaths == ["worktrees/feature"])
      #expect(model.terminal.activePaths(in: fixture.root).isEmpty)
      #expect(PathSafety.exists(worktree))
      #expect(model.management.sheet == nil)

      model.presentation.dismissResult()
      #expect(model.workspace.contextID == context && model.workspace.selection == resource)
      #expect(model.terminal.session(in: fixture.root, for: resource) == nil)
      let reopened = try await model.terminal.open(
        in: model.workspace.toolDirectory(), workspace: fixture.root, resource: resource)
      #expect(reopened.process !== process && reopened.isRunning)
      try await model.terminal.endSessions()
    }
  }

  @Test func quitClosesIdleTerminalWithoutConfirmation() async throws {
    try await withModel { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      process.holdStop = true
      defer { process.releaseStop() }
      let quit = TerminalQuitProbe()
      let delegate = quit.attach(to: model)

      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      let termination = try #require(delegate.terminationTask)
      try await process.waitForStop()
      #expect(quit.promptedPaths.isEmpty)
      #expect(quit.replies.isEmpty)

      process.releaseStop()
      await termination.value

      #expect(quit.replies == [.terminateNow])
      #expect(model.terminal.activePaths().isEmpty)
    }
  }

  @Test func failedQuitRestoresAnInterruptedDeletionPreview() async throws {
    try await withModel { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      process.stopError = TerminalProcessStopError.timedOut
      let quit = TerminalQuitProbe()
      let delegate = quit.attach(to: model)
      model.management.prepareDelete(.group("feature"))
      let preview = try #require(model.management.deletePreviewTask)

      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      await (try #require(delegate.terminationTask)).value
      #expect(preview.isCancelled && process.stopCount == 1)
      #expect(quit.replies.isEmpty && !model.presentation.quitPending)
      await model.management.deletePreviewTask?.value
      #expect(model.management.canConfirmDelete)
      #expect(model.management.deletionPresentation.terminalPaths == ["worktrees/feature"])
    }
  }

  @Test func quitOnlyPromptsForTerminalSessionsWithForegroundTasks() async throws {
    try await withModel(groups: ["feature", "idle"]) { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      process.hasForegroundTask = true
      let idle = try await startSession(in: fixture, model: model, group: "idle")
      let quit = TerminalQuitProbe()
      let delegate = quit.attach(to: model)

      model.management.prepareDelete(.group("feature"))
      let preview = try #require(model.management.deletePreviewTask)
      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      await (try #require(delegate.terminationTask)).value
      #expect(quit.promptedPaths == [["worktrees/feature"]])
      #expect(process.stopCount == 0 && idle.stopCount == 0 && !model.presentation.quitPending)
      #expect(quit.replies.isEmpty)
      await preview.value
      #expect(!preview.isCancelled && model.management.canConfirmDelete)
      model.management.sheet = nil

      quit.confirmed = true
      process.holdStop = true
      defer { process.releaseStop() }
      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      let termination = try #require(delegate.terminationTask)
      try await process.waitForStop()
      #expect(process.stopCount == 1 && model.presentation.quitPending)
      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      #expect(quit.replies.isEmpty)
      process.releaseStop()
      await termination.value

      #expect(quit.promptedPaths == [["worktrees/feature"], ["worktrees/feature"]])
      #expect(quit.replies == [.terminateNow])
      #expect(idle.stopCount == 1)
      #expect(process.stopScope == .foregroundOnly && idle.stopScope == .foregroundOnly)
      #expect(model.terminal.activePaths().isEmpty)
    }
  }

  private func withModel(
    groups: [String] = ["feature"], _ body: (AppModel, Fixture) async throws -> Void
  ) async throws {
    let fixture = try await Fixture(template: .emptyWorkspace)
    defer { fixture.remove() }
    for group in groups { try await fixture.prepareEmptyGroup(group) }
    let defaults = try fixture.makeDefaults()
    let model = AppModel(
      defaults: defaults, service: fixture.service, installer: try fixture.makeCLIInstaller(),
      terminal: TerminalModel(makeProcess: { TerminalProcessStub() }))
    model.workspace.setActive(false)
    model.workspace.record = try fixture.service.store.load(fixture.root)
    do {
      try await body(model, fixture)
      await model.workspace.stopReads()
    } catch {
      await model.workspace.stopReads()
      throw error
    }
  }

  private func startSession(
    in fixture: Fixture, model: AppModel, group: String = "feature"
  ) async throws -> TerminalProcessStub {
    let resource = Resource.group(group)
    let session = try await model.terminal.open(
      in: fixture.root.appending(path: resource.path), workspace: fixture.root, resource: resource)
    return try #require(session.process as? TerminalProcessStub)
  }
}

@MainActor private final class TerminalQuitProbe {
  var confirmed = false
  var promptedPaths: [[String]] = []
  private(set) var replies: [NSApplication.TerminateReply] = []
  private weak var delegate: AppDelegate?

  func attach(to model: AppModel) -> AppDelegate {
    let delegate = AppDelegate(
      confirmTerminalTermination: { _, paths, _ in
        self.promptedPaths.append(paths)
        return self.confirmed
      }, terminate: request)
    self.delegate = delegate
    delegate.model = model
    return delegate
  }

  private func request(_ sender: NSApplication) {
    if let delegate { replies.append(delegate.applicationShouldTerminate(sender)) }
  }
}
