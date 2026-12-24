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
      let delegate = AppDelegate()
      delegate.model = model
      delegate.observeMainWindow(window)
      window.contentView = NSHostingView(rootView: ContentView(model: model))
      window.isReleasedWhenClosed = false
      // An offscreen layout alone doesn't exercise SwiftUI's removal of the old panel.
      window.alphaValue = 0
      window.orderBack(nil)
      defer { window.close() }

      @MainActor func waitForFocus(_ process: TerminalProcessStub) async throws {
        try await eventually(diagnostics: "Expected focus on \(process.startDirectories)") {
          process.view.window === window && window.firstResponder === process.view
        }
      }

      let commandD = try commandKey("d", code: 2, in: window)
      let shiftCommandD = try commandKey("D", code: 2, in: window, shift: true)
      let commandW = try commandKey("w", code: 13, in: window)
      try await waitForFocus(first)
      let originalWidth = first.view.bounds.width
      let tab = try #require(model.terminal.tab(in: fixture.root, for: .group("feature")))
      try #require(window.performKeyEquivalent(with: commandD))
      let split = try #require(tab.layout?.focused.process as? TerminalProcessStub)
      try await waitForFocus(split)
      #expect(first.view.window === window && first.view.bounds.width < originalWidth)
      try #require(window.performKeyEquivalent(with: shiftCommandD))
      let bottom = try #require(tab.layout?.focused.process as? TerminalProcessStub)
      try await waitForFocus(bottom)
      #expect(tab.sessions.count == 3 && split.view.bounds.height < first.view.bounds.height)
      bottom.reportExit(.exited(0))
      try await waitForFocus(split)
      model.workspace.selectSidebarRow(.group("other"))
      try await waitForFocus(second)
      #expect(first.view.window == nil)
      model.workspace.selectTerminal(.group("feature"))
      try await waitForFocus(split)
      #expect(first.view.window === window && second.view.window == nil)
      window.close()
      window.contentView = nil
      #expect(!delegate.mainWindowIsOpen && tab.sessions.count == 2)
      #expect(first.shellIsRunning && split.shellIsRunning && second.shellIsRunning)
      window.contentView = NSHostingView(rootView: ContentView(model: model))
      window.orderBack(nil)
      try await waitForFocus(split)
      try #require(window.performKeyEquivalent(with: commandW))
      try await waitForFocus(first)
      #expect(split.view.window == nil && first.view.bounds.width == originalWidth)
      #expect(!window.performKeyEquivalent(with: commandW))
      #expect(first.shellIsRunning && split.stopCount == 1)
      try await model.terminal.endSessions()
    }
  }

  @Test func splitShortcutsAndMenuRequireRoomForBothPanes() async throws {
    let model = TerminalModel(makeProcess: { TerminalProcessStub() })
    let root = TestEnvironment.temporaryDirectory
    let session = try await model.open(in: root, workspace: root, resource: .group("feature"))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
      styleMask: [.titled], backing: .buffered, defer: false)
    let host = TerminalProcessView.HostView()
    let text = InterfaceText(locale: .english)
    var splitCount = 0
    host.pane = TerminalProcessView(
      session: session, text: text, isFocused: true, hasSplit: true, enabled: true,
      split: { _ in splitCount += 1 }, close: {})
    window.contentView?.addSubview(host)
    defer { host.detach() }
    session.process.focus()

    let right = (try commandKey("d", code: 2, in: window), text.string(.terminalSplitRight))
    let down = (
      try commandKey("D", code: 2, in: window, shift: true), text.string(.terminalSplitDown)
    )
    for (width, height, (key, title), allowed) in [
      (361, 99, right, false), (361, 100, right, true),
      (179, 201, down, false), (180, 201, down, true),
    ] {
      host.setFrameSize(NSSize(width: width, height: height))
      let item = try #require(host.menu(for: key)?.item(withTitle: title))
      #expect(item.isEnabled == allowed, "\(title) at \(host.bounds.size)")
      splitCount = 0
      try #require(window.performKeyEquivalent(with: key))
      #expect(splitCount == (allowed ? 1 : 0), "\(title) at \(host.bounds.size)")
    }
    try await model.endSessions()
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
      #expect(model.terminal.activePaths(in: fixture.root) == ["worktrees/feature"])
      try #require(model.management.canConfirmDelete)
      model.management.confirmDelete()
      await model.operation?.value

      #expect(process.stopCount == 1)
      #expect(model.management.formError != nil)
      #expect(PathSafety.exists(fixture.root.appending(path: "worktrees/feature")))
      #expect(model.terminal.activePaths(in: fixture.root) == ["worktrees/feature"])
    }
  }

  @Test func partialPaneCleanupReportsBothOutcomesForOneWorktree() async throws {
    try await withModel { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      let session = try #require(model.terminal.session(in: fixture.root, for: .group("feature")))
      let split = try model.terminal.split(session, toward: .right)
      process.stopError = TerminalProcessStopError.timedOut
      model.management.prepareDelete(.group("feature"))
      await model.management.deletePreviewTask?.value
      try #require(model.management.canConfirmDelete)
      model.management.confirmDelete()
      await model.operation?.value
      let interruption = try #require(model.presentation.deletionInterruption)
      #expect(
        interruption.terminalCleanup == [.init(path: "worktrees/feature", closed: 1, remaining: 1)])
      #expect(interruption.remainingWorktreePaths == ["worktrees/feature"])
      #expect(session.isRunning && !split.isRunning)
      process.stopError = nil
      try await model.terminal.endSessions()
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
      #expect(
        interruption.terminalCleanup == [.init(path: "worktrees/feature", closed: 1, remaining: 0)])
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
      let quit = QuitProbe()
      let delegate = quit.attach(to: model)

      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      let termination = try #require(delegate.terminationTask)
      try await process.waitForStop()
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
      let session = try #require(model.terminal.session(in: fixture.root, for: .group("feature")))
      let split = try model.terminal.split(session, toward: .right)
      process.stopError = TerminalProcessStopError.timedOut
      let quit = QuitProbe()
      let delegate = quit.attach(to: model)
      model.management.prepareDelete(.group("feature"))
      let preview = try #require(model.management.deletePreviewTask)

      #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
      await (try #require(delegate.terminationTask)).value
      #expect(preview.isCancelled && process.stopCount == 1)
      #expect(quit.replies.isEmpty && !model.presentation.quitPending && !process.inputSuspended)
      #expect(!split.isRunning && session.isRunning)
      #expect(
        model.presentation.message?.contains(model.text.string(.terminalCleanupSummary("1", "1")))
          == true)
      await model.management.deletePreviewTask?.value
      #expect(model.management.canConfirmDelete)
      #expect(model.terminal.activePaths(in: fixture.root) == ["worktrees/feature"])
      process.stopError = nil
      try await model.terminal.endSessions()
    }
  }

  @Test func quittingStopsAllPanesAndWaitsForPendingCleanup() async throws {
    try await withModel(groups: ["feature", "idle"]) { model, fixture in
      let process = try await startSession(in: fixture, model: model)
      process.showsSidebarActivity = true
      let session = try #require(model.terminal.session(in: fixture.root, for: .group("feature")))
      let split = try model.terminal.split(session, toward: .right)
      let splitProcess = try #require(split.process as? TerminalProcessStub)
      let idle = try await startSession(in: fixture, model: model, group: "idle")
      let quit = QuitProbe()
      let delegate = quit.attach(to: model)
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

      #expect(quit.replies == [.terminateNow])
      #expect(idle.stopCount == 1 && splitProcess.stopCount == 1 && process.stopCount == 1)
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
