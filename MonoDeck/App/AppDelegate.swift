import AppKit
import MonoDeckCore
import Observation
import SwiftUI

@MainActor @Observable final class AppDelegate: NSObject, NSApplicationDelegate {
  typealias ConfirmTerminalTermination =
    @MainActor (
      InterfaceText, [String], LocalizedStringResource
    ) -> Bool

  weak var model: AppModel?
  @ObservationIgnored private(set) weak var mainWindow: NSWindow?
  @ObservationIgnored weak var settingsWindow: NSWindow?
  @ObservationIgnored var startupSetupAnchor: AuxiliaryWindowPlacement.Anchor?
  private(set) var mainWindowIsOpen = false
  private(set) var startupTask: Task<Void, Never>?
  private(set) var terminationTask: Task<Void, Never>?
  private var terminationPrepared = false
  private let terminate: (NSApplication) -> Void
  private let confirmTerminalTermination: ConfirmTerminalTermination?
  var reopenWindow: (() -> Void)?

  override convenience init() {
    self.init(terminate: { $0.terminate(nil) })
  }

  init(
    confirmTerminalTermination: ConfirmTerminalTermination? = nil,
    terminate: @escaping (NSApplication) -> Void
  ) {
    self.terminate = terminate
    self.confirmTerminalTermination = confirmTerminalTermination
    super.init()
  }

  func start(
    model: AppModel, onReady: @escaping @MainActor () -> Void,
    onFinished: @escaping @MainActor (Bool) async -> Void
  ) {
    guard startupTask == nil, !model.started else { return }
    self.model = model
    model.globalShortcut.start { [weak self] in self?.toggleVisibility() }
    continueStartup {
      let needsCLISetup = await model.start(onReady: onReady)
      guard !Task.isCancelled else { return }
      await onFinished(needsCLISetup)
    }
  }

  func continueStartup(_ action: @escaping @MainActor () async -> Void) {
    guard startupTask == nil else { return }
    startupTask = Task {
      defer { startupTask = nil }
      await action()
    }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if !flag { reopenWindow?() }
    return false
  }
  func applicationWillTerminate(_ notification: Notification) {
    saveMainWindowFrame()
    if let mainWindow {
      NotificationCenter.default.removeObserver(self, name: nil, object: mainWindow)
    }
    model?.updates.cancel()
    model?.globalShortcut.stop()
    #if DEBUG
      if model?.relaunch.restartPending != true { model?.mockWorkspace?.remove() }
    #endif
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if terminationTask != nil { return .terminateCancel }
    model?.cancelPendingActions()
    if let model, model.busy {
      if model.updates.restartPending || model.relaunch.restartPending {
        model.presentation.quitPending = true
      }
      if model.workspace.isReloading && !model.operations.canCancel {
        model.presentation.quitPending = true
        return .terminateCancel
      }
      guard model.operations.canCancel || model.cancelling else { return .terminateCancel }
      model.presentation.quitPending = true
      model.cancel()
      return .terminateCancel
    }
    if model?.presentation.result != nil {
      model?.presentation.quitPending = true
      return .terminateCancel
    }
    if terminationPrepared { return .terminateNow }
    if startupTask != nil || model?.hasPendingActions == true
      || model?.management.hasPendingPreviews == true
      || model?.workspace.needsReadTermination == true
      || model?.updates.needsTerminationPreparation == true
      || model?.relaunch.restartPending == true
      || model?.terminal.activePaths().isEmpty == false
    {
      let model = model
      model?.presentation.quitPending = true
      model?.terminal.setInputSuspended(true)
      let startupTask = startupTask
      terminationTask = Task {
        defer { model?.terminal.setInputSuspended(false) }
        let canTerminate = await prepareTermination(model, startupTask: startupTask)
        terminationTask = nil
        guard canTerminate else { return }
        terminationPrepared = true
        defer { terminationPrepared = false }
        terminate(sender)
      }
      // A deferred AppKit quit runs a modal loop that can starve these MainActor tasks.
      return .terminateCancel
    }
    return .terminateNow
  }

  private func prepareTermination(_ model: AppModel?, startupTask: Task<Void, Never>?) async -> Bool
  {
    let updateRequested = model?.updates.restartPending == true
    let relaunchRequested = model?.relaunch.restartPending == true
    let action: LocalizedStringResource =
      updateRequested || relaunchRequested
      ? .terminalEndSessionsAndRestart : .terminalEndSessionsAndQuit
    var confirmedTerminals: Set<UUID> = []
    #if DEBUG
      if let mock = model?.mockWorkspace { confirmedTerminals = mock.demoSessionIDs }
    #endif
    if let model, !confirmForegroundTasks(model, action: action, confirmed: &confirmedTerminals) {
      return false
    }
    startupTask?.cancel()
    await startupTask?.value
    guard let model else { return true }
    let management = model.management
    let interruptedDelete = management.deletionLoading ? management.deleteRequest : nil
    defer {
      if !model.presentation.quitPending, management.sheet == .delete, let interruptedDelete {
        management.prepareDelete(interruptedDelete)
      }
    }
    for preview in management.cancelPreviews() { await preview.value }
    await model.waitForPendingActions()
    await model.workspace.stopReads()
    guard await model.updates.prepareToTerminate(), await model.relaunch.prepareToTerminate(),
      !updateRequested || model.updates.restartPending,
      !relaunchRequested || model.relaunch.restartPending
    else {
      cancelTermination(model)
      return false
    }
    // A job can take the foreground while shutdown preparation waits.
    guard confirmForegroundTasks(model, action: action, confirmed: &confirmedTerminals) else {
      return false
    }
    guard !updateRequested || model.updates.restartPending,
      !relaunchRequested || model.relaunch.restartPending
    else {
      cancelTermination(model)
      return false
    }
    do {
      try await model.terminal.endSessions(scope: .foregroundOnly)
    } catch {
      cancelTermination(model)
      model.presentation.presentMessage(
        error, title: model.text.string(.terminalCannotEndSessions))
      return false
    }
    guard !updateRequested || model.updates.restartPending,
      !relaunchRequested || model.relaunch.restartPending,
      model.updates.approveExit(), model.relaunch.approveExit()
    else {
      cancelTermination(model)
      return false
    }
    return true
  }

  private func confirmForegroundTasks(
    _ model: AppModel, action: LocalizedStringResource, confirmed: inout Set<UUID>
  ) -> Bool {
    while true {
      let sessions = model.terminal.sessionsWithForegroundTasks(excluding: confirmed)
      guard !sessions.isEmpty else { return true }
      guard confirmTerminalExit(model.text, paths: sessions.map(\.resource.path), action: action)
      else {
        cancelTermination(model, restoringLanguage: true)
        return false
      }
      confirmed.formUnion(sessions.map(\.id))
    }
  }

  private func confirmTerminalExit(
    _ text: InterfaceText, paths: [String], action: LocalizedStringResource
  ) -> Bool {
    if let confirmTerminalTermination { return confirmTerminalTermination(text, paths, action) }
    let screen = NSApp.keyWindow?.screen ?? mainWindow?.screen ?? NSScreen.main
    let anchor =
      mainWindowAnchor
      ?? screen.map {
        AuxiliaryWindowPlacement.Anchor(frame: $0.visibleFrame, visibleFrame: $0.visibleFrame)
      }
    return confirmEndingTerminalSessions(
      text, paths: paths, action: action, message: .terminalUnfinishedTasks, anchor: anchor)
  }

  private func cancelTermination(_ model: AppModel, restoringLanguage: Bool = false) {
    model.updates.cancelRestart()
    model.cancelRelaunch(restoringLanguage: restoringLanguage)
    model.resumeAfterFailedQuit()
  }

  func observeMainWindow(_ window: NSWindow) {
    guard mainWindow !== window else {
      mainWindowVisibilityChanged()
      return
    }
    if let mainWindow {
      NotificationCenter.default.removeObserver(self, name: nil, object: mainWindow)
    }
    mainWindow = window
    mainWindowIsOpen = window.isVisible || window.isMiniaturized
    NotificationCenter.default.addObserver(
      self, selector: #selector(mainWindowDidBecomeKey), name: NSWindow.didBecomeKeyNotification,
      object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(mainWindowWillClose), name: NSWindow.willCloseNotification,
      object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(mainWindowVisibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(saveMainWindowFrame), name: NSWindow.didEndLiveResizeNotification,
      object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(saveMainWindowFrame),
      name: NSWindow.willEnterFullScreenNotification, object: window)
  }

  func returnToMainWindow() {
    guard mainWindowIsOpen, let mainWindow else { return }
    NSApp.unhide(nil)
    if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
    mainWindow.makeKeyAndOrderFront(nil)
    mainWindow.attachedSheet?.makeKeyAndOrderFront(nil)
  }

  var mainWindowAnchor: AuxiliaryWindowPlacement.Anchor? {
    AuxiliaryWindowPlacement.Anchor(window: mainWindow)
  }

  var settingsWindowAnchor: AuxiliaryWindowPlacement.Anchor? {
    AuxiliaryWindowPlacement.Anchor(window: settingsWindow) ?? mainWindowAnchor
  }

  func showAboutPanel() {
    let anchor = mainWindowAnchor
    let visibleWindows = Set(NSApp.windows.filter(\.isVisible))
    NSApp.orderFrontStandardAboutPanel(options: [.credits: Self.aboutPanelCredits])
    // AppKit shows the standard panel without returning its window.
    if let anchor,
      let panel = NSApp.windows.first(where: { $0.isVisible && !visibleWindows.contains($0) })
    {
      anchor.center(panel)
    }
  }

  static var aboutPanelCredits: NSAttributedString {
    guard let repository = MonoDeckVersion.githubRepository,
      let url = URL(string: "https://github.com/\(repository)")
    else {
      // Supplying empty credits prevents AppKit from looking up a bundled Credits file.
      return NSAttributedString(string: "")
    }
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    return NSAttributedString(
      string: "GitHub ↗",
      attributes: [
        .link: url,
        .font: NSFont.systemFont(ofSize: 10),
        .paragraphStyle: paragraph,
      ])
  }

  @objc private func mainWindowDidBecomeKey() { mainWindowIsOpen = true }
  @objc private func mainWindowVisibilityChanged() {
    if mainWindow?.isVisible == true || mainWindow?.isMiniaturized == true {
      mainWindowIsOpen = true
    }
  }
  @objc private func mainWindowWillClose() {
    saveMainWindowFrame()
    mainWindowIsOpen = false
  }

  @objc private func saveMainWindowFrame() {
    guard let mainWindow, let model, !mainWindow.styleMask.contains(.fullScreen) else { return }
    MainWindowPlacement.save(mainWindow, defaults: model.defaults)
  }

  private func toggleVisibility() {
    if NSApp.isActive, !NSApp.isHidden,
      NSApp.orderedWindows.contains(where: {
        $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain
      })
    {
      NSApp.hide(nil)
      return
    }
    NSApp.unhide(nil)
    let window =
      NSApp.orderedWindows.first(where: { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized })
      ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.isMiniaturized })
    if let window {
      if window.isMiniaturized { window.deminiaturize(nil) }
      window.makeKeyAndOrderFront(nil)
      window.attachedSheet?.makeKeyAndOrderFront(nil)
    } else {
      reopenWindow?()
    }
    NSApp.activate(ignoringOtherApps: true)
  }
}

@MainActor func confirmEndingTerminalSessions(
  _ text: InterfaceText, paths: [String], action: LocalizedStringResource,
  message: LocalizedStringResource = .terminalSessionsWillEnd,
  anchor: AuxiliaryWindowPlacement.Anchor? = nil
) -> Bool {
  let alert = NSAlert()
  alert.alertStyle = .warning
  alert.messageText = text.string(action)
  alert.informativeText = text.string(message) + "\n\n" + paths.joined(separator: "\n")
  let confirm = alert.addButton(withTitle: text.string(action))
  confirm.hasDestructiveAction = true
  confirm.keyEquivalent = ""
  let cancel = alert.addButton(withTitle: text.string(.uiCancel))
  cancel.keyEquivalent = "\u{1b}"

  let observer = anchor.map { anchor in
    alert.layout()
    let window = alert.window
    // AppKit positions the alert as it opens. Center it once that placement is set.
    return NotificationCenter.default.addObserver(
      forName: NSWindow.didBecomeKeyNotification, object: window, queue: nil
    ) { _ in
      MainActor.assumeIsolated { anchor.center(window) }
    }
  }
  defer {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }
  return alert.runModal() == .alertFirstButtonReturn
}
