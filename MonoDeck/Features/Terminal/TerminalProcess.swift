import AppKit
import Darwin
import MonoDeckCore
import SwiftTerm
import SwiftUI

enum TerminalProcessExit: Equatable {
  case exited(Int32?)
  case failed(String)
}

enum TerminalProcessStopError: Error {
  case timedOut
}

@MainActor
protocol TerminalProcess: AnyObject {
  var view: NSView { get }
  var shellIsRunning: Bool { get }
  var hasRunningTasks: Bool { get }
  var needsCleanup: Bool { get }
  func start(in directory: URL, onExit: @escaping (TerminalProcessExit) -> Void)
  func focus()
  func clearOutput()
  func setInputSuspended(_ suspended: Bool)
  func stop() async throws
}

@MainActor
final class SwiftTermProcess: TerminalProcess, LocalProcessTerminalViewDelegate {
  // macOS can dispatch /bin/sh to dash, which does not accept exec -a.
  private static let launcher = "/bin/bash"
  // SwiftTerm can proceed after a failed chdir. Check again before launching the login shell.
  private static let launcherArguments = [
    "-c", #"cd -- "$1" || exit 126; shift; exec -a "-${1##*/}" "$@""#, "monodeck-terminal",
  ]

  private let terminal: SessionTerminalView
  private let shell: String
  private let arguments: [String]
  private let expectedShellExecutables: Set<String>
  private var identity: ShellIdentity?
  private var sessionProcesses: TerminalSessionProcesses?
  private var shellExit: (result: TerminalProcessExit, observedAt: UInt64)?
  private var exitHandler: ((TerminalProcessExit) -> Void)?
  private var stopTask: Task<Void, Error>?

  var view: NSView { terminal }
  // SwiftTerm clears the PID before it finishes draining output and delivers the exit callback.
  var shellIsRunning: Bool { terminal.process.shellPid > 1 }
  var needsCleanup: Bool { sessionProcesses != nil }
  var hasRunningTasks: Bool {
    guard let sessionProcesses else { return false }
    let shell = identity ?? ShellIdentity(terminal.process.shellPid)
    if let shell, let attachment = controllingTerminal(for: shell) {
      if attachment.foreground > 1, attachment.foreground != shell.pid,
        killpg(attachment.foreground, 0) == 0 || errno == EPERM
      {
        return true
      }
      if attachment.foreground == shell.pid,
        hasForegroundReplacement(of: shell, device: attachment.device)
      {
        return true
      }
    }
    let shellPID = shell?.pid ?? terminal.process.shellPid
    let children = sessionProcesses.children(
      ledBy: shell?.process, shellPID: shellPID, exitObservedAt: shellExit?.observedAt)
    return children.contains { sessionProcesses.isTask($0, shellPID: shellPID) }
  }

  init(shell: String? = nil, arguments: [String] = []) {
    self.shell = shell ?? Self.loginShell()
    self.arguments = arguments
    expectedShellExecutables = Self.shellExecutables(self.shell)
    var options = TerminalOptions.default
    options.cursorStyle = .steadyBlock
    terminal = SessionTerminalView(
      frame: NSRect(x: 0, y: 0, width: 640, height: 320), options: options)
    terminal.restrictClipboardReads()
    terminal.configureNativeColors()
    terminal.caretColor = NSColor(srgbRed: 0.575, green: 0.575, blue: 0.575, alpha: 1)
    terminal.processDelegate = self
  }

  func start(in directory: URL, onExit: @escaping (TerminalProcessExit) -> Void) {
    guard sessionProcesses == nil, stopTask == nil else { return }
    let sessionProcesses = TerminalSessionProcesses()
    self.sessionProcesses = sessionProcesses
    shellExit = nil
    exitHandler = onExit
    var environment = ProcessInfo.processInfo.environment
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    environment["TERM_PROGRAM"] = "MonoDeck"
    environment["SHELL"] = shell
    environment["PWD"] = directory.path
    sessionProcesses.configure(&environment)
    terminal.startProcess(
      executable: Self.launcher,
      args: Self.launcherArguments + [directory.path, shell] + arguments,
      environment: environment.map { "\($0.key)=\($0.value)" })
    identity = ShellIdentity(terminal.process.shellPid)
    if let identity { sessionProcesses.trackDescendants(of: identity.process) }
  }

  func focus() {
    terminal.focusForInput()
  }

  func setInputSuspended(_ suspended: Bool) {
    terminal.setInputSuspended(suspended)
  }

  func clearOutput() {
    defer { terminal.clearScrollback() }
    guard let screen = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)),
      screen.bufferKind == .normal, !screen.inputState.isAlternateBuffer
    else { return }

    var firstInputRow = screen.cursorRow - screen.liveTopRow
    guard screen.rows.indices.contains(firstInputRow) else { return }
    while firstInputRow > 0, screen.rows[firstInputRow].isWrapped { firstInputRow -= 1 }
    guard firstInputRow > 0 else { return }

    if screen.cursorColumn == screen.dimensions.cols - 1 || foregroundGroup() != nil {
      // Erase rows in place to preserve a pending wrap or a foreground job's cursor position.
      terminal.feed(text: "\u{1B}[1;1;\(firstInputRow);\(screen.dimensions.cols)$z")
    } else {
      // Scroll the old rows out of view, then move the cursor with the retained line.
      terminal.feed(text: "\u{1B}[\(firstInputRow)S\u{1B}[\(firstInputRow)A")
    }
  }

  func stop() async throws {
    try await requestStop()?.value
  }

  private func requestStop() -> Task<Void, Error>? {
    if let stopTask { return stopTask }
    guard let sessionProcesses else { return nil }
    let task = Task {
      defer {
        stopTask = nil
        reportShellExit()
      }
      try await stopPTY(sessionProcesses)
      self.sessionProcesses = nil
      identity = nil
    }
    stopTask = task
    return task
  }

  func processFailedToStart(source: TerminalView, error: LocalProcessError) {
    shellFinished(.failed(String(describing: error)))
  }

  func processTerminated(source: TerminalView, exitCode: Int32?) {
    shellFinished(.exited(exitCode))
  }

  func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
  func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

  private func stopPTY(_ processes: TerminalSessionProcesses) async throws {
    let shell = identity ?? ShellIdentity(terminal.process.shellPid)
    let shellPID = shell?.pid ?? terminal.process.shellPid
    func childProcesses() async -> Set<TerminalSessionProcesses.Identity> {
      let exitObservedAt = shellExit?.observedAt
      return await Task.detached {
        processes.children(
          ledBy: shell?.process, shellPID: shellPID, exitObservedAt: exitObservedAt)
      }.value
    }

    var children = await childProcesses()
    let clock = ContinuousClock()
    if !children.isEmpty {
      processes.signal(SIGTERM, to: children)
      let graceDeadline = clock.now + .milliseconds(300)
      while children.contains(where: processes.isRunning), clock.now < graceDeadline {
        try? await clock.sleep(for: .milliseconds(25))
      }
      children.formUnion(await childProcesses())
      processes.signal(SIGKILL, to: children)
    }

    if let shell {
      if shell.currentProcessInfo() != nil { kill(shell.pid, SIGHUP) }
    } else if shellExit == nil {
      terminal.terminate()
    }
    if !(await waitForShellExit(until: clock.now + .seconds(1))) {
      if let shell, shell.currentProcessInfo() != nil { kill(shell.pid, SIGKILL) }
      guard await waitForShellExit(until: clock.now + .seconds(1)) else {
        throw TerminalProcessStopError.timedOut
      }
    }

    // A child may complete a fork or detach while its parent is shutting down.
    let cleanupDeadline = clock.now + .seconds(1)
    while true {
      children.formUnion(await childProcesses())
      children = children.filter(processes.isRunning)
      if children.isEmpty { return }
      guard clock.now < cleanupDeadline else { throw TerminalProcessStopError.timedOut }
      processes.signal(SIGKILL, to: children)
      try? await clock.sleep(for: .milliseconds(25))
    }
  }

  private func controllingTerminal(for shell: ShellIdentity) -> (device: UInt32, foreground: pid_t)?
  {
    guard let shellInfo = shell.currentProcessInfo(), shellInfo.e_tdev != UInt32.max,
      case .success(let descriptor?) = terminal.process.duplicatePrimaryDescriptor()
    else { return nil }
    defer { close(descriptor) }
    guard tcgetsid(descriptor) == shell.pid else { return nil }
    return (shellInfo.e_tdev, tcgetpgrp(descriptor))
  }

  private func hasForegroundReplacement(of shell: ShellIdentity, device: UInt32) -> Bool {
    guard let executable = shell.currentExecutable() else { return false }
    let isExpectedShell = expectedShellExecutables.contains(executable)
    if isExpectedShell || executable == Self.launcher {
      let options = TerminalSessionProcesses.arguments(in: shell.pid)?.dropFirst()
      if executable == Self.launcher, options?.starts(with: Self.launcherArguments) == true {
        return false
      }
      if isExpectedShell, !shell.hasRedirectedInput(from: device) {
        guard let options, !options.elementsEqual(arguments) else { return false }
        if isInteractiveInvocation(options) { return false }
      }
    }
    return shell.currentProcessInfo() != nil
  }

  private func isInteractiveInvocation(_ options: ArraySlice<String>) -> Bool {
    let flags = options.last == "--" ? options.dropLast() : options
    return flags.allSatisfy { flag in
      switch flag {
      case "--interactive", "--login", "--noprofile", "--norc", "--no-rcs", "--no-config":
        return true
      default:
        guard flag.first == "-", flag.count > 1 else { return false }
        return flag.dropFirst().allSatisfy { "fils".contains($0) }
      }
    }
  }

  private func foregroundGroup() -> pid_t? {
    guard let identity, let group = controllingTerminal(for: identity)?.foreground,
      group > 1, group != identity.pid
    else { return nil }
    return group
  }

  private func waitForShellExit(until deadline: ContinuousClock.Instant) async -> Bool {
    let clock = ContinuousClock()
    while shellExit == nil, clock.now < deadline {
      try? await clock.sleep(for: .milliseconds(25))
    }
    return shellExit != nil
  }

  private func shellFinished(_ exit: TerminalProcessExit) {
    shellExit = (exit, mach_absolute_time())
    _ = requestStop()
  }

  private func reportShellExit() {
    guard let shellExit, let handler = exitHandler else { return }
    exitHandler = nil
    handler(shellExit.result)
  }

  private static func loginShell() -> String {
    if let shell = getpwuid(getuid())?.pointee.pw_shell {
      let path = String(cString: shell)
      if path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return "/bin/zsh"
  }

  private static func shellExecutables(_ shell: String) -> Set<String> {
    let path = PathSafety.canonical(URL(fileURLWithPath: shell)).path
    guard path == "/bin/sh" else { return [path] }
    let selected = PathSafety.canonical(URL(fileURLWithPath: "/private/var/select/sh")).path
    return [path, FileManager.default.isExecutableFile(atPath: selected) ? selected : launcher]
  }

  private struct ShellIdentity {
    let process: TerminalSessionProcesses.Identity
    var pid: pid_t { process.pid }

    init?(_ pid: pid_t) {
      guard let info = TerminalSessionProcesses.processInfo(pid),
        info.pbi_ppid == UInt32(getpid())
      else { return nil }
      process = TerminalSessionProcesses.Identity(info)
    }

    func currentProcessInfo() -> proc_bsdinfo? {
      guard let info = TerminalSessionProcesses.processInfo(pid), info.pbi_ppid == UInt32(getpid()),
        TerminalSessionProcesses.Identity(info) == process
      else { return nil }
      return info
    }

    // A shell reading a script from stdin can still own the foreground process group.
    func hasRedirectedInput(from device: UInt32) -> Bool {
      var input = vnode_fdinfo()
      let size = Int32(MemoryLayout.size(ofValue: input))
      guard proc_pidfdinfo(pid, STDIN_FILENO, PROC_PIDFDVNODEINFO, &input, size) == size else {
        return errno == EINVAL || errno == EBADF
      }
      return input.pvi.vi_stat.vst_rdev != device
    }

    func currentExecutable() -> String? {
      guard let info = currentProcessInfo(), info.pbi_flags & UInt32(PROC_FLAG_EXEC) != 0
      else { return nil }
      var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
      guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, currentProcessInfo() != nil
      else { return nil }
      let url = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }, as: UTF8.self))
      return PathSafety.canonical(url).path
    }
  }
}

private final class SessionTerminalView: LocalProcessTerminalView {
  private lazy var clipboardDelegate = TerminalClipboardDelegate(forwarding: self)
  private var inputSuspended = false
  private var restoreFocus = false

  override var canBecomeKeyView: Bool { !inputSuspended && super.canBecomeKeyView }

  func restrictClipboardReads() {
    terminalDelegate = clipboardDelegate
  }

  func focusForInput() {
    guard !inputSuspended else { return }
    window?.makeFirstResponder(self)
  }

  func setInputSuspended(_ suspended: Bool) {
    guard inputSuspended != suspended else { return }
    inputSuspended = suspended
    if suspended {
      restoreFocus = window?.firstResponder === self
      if restoreFocus { window?.makeFirstResponder(nil) }
    } else {
      if restoreFocus, let window, window.firstResponder === window {
        window.makeFirstResponder(self)
      }
      restoreFocus = false
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    inputSuspended ? nil : super.hitTest(point)
  }

  override func insertText(_ string: Any, replacementRange: NSRange) {
    guard !inputSuspended else { return }
    super.insertText(string, replacementRange: replacementRange)
  }

  override func paste(_ sender: Any) {
    guard !inputSuspended else { return }
    super.paste(sender)
  }
}

struct TerminalProcessView: NSViewRepresentable {
  let process: any TerminalProcess

  func makeNSView(context: Context) -> HostView { HostView() }

  func updateNSView(_ host: HostView, context: Context) { host.attach(process) }

  static func dismantleNSView(_ host: HostView, coordinator: ()) { host.detach() }

  final class HostView: NSView {
    private weak var process: (any TerminalProcess)?

    func attach(_ process: any TerminalProcess) {
      guard self.process !== process || process.view.superview !== self else { return }
      detach()
      self.process = process
      let terminal = process.view
      terminal.removeFromSuperview()
      addSubview(terminal)
      fitTerminal()
      focusAfterUpdate()
    }

    func detach() {
      if let terminal = process?.view, terminal.superview === self {
        terminal.removeFromSuperview()
      }
      process = nil
    }

    override func setFrameSize(_ newSize: NSSize) {
      super.setFrameSize(newSize)
      fitTerminal()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      focusAfterUpdate()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard event.type == .keyDown, let process, let window,
        window.firstResponder === process.view,
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
        event.charactersIgnoringModifiers?.lowercased() == "k"
      else { return super.performKeyEquivalent(with: event) }
      process.clearOutput()
      return true
    }

    private func fitTerminal() {
      // SwiftUI can briefly lay the host out at zero size during a tab change.
      guard bounds.width > 0, bounds.height > 0, let terminal = process?.view,
        terminal.superview === self, terminal.frame != bounds
      else { return }
      terminal.frame = bounds
    }

    private func focusAfterUpdate() {
      guard window != nil else { return }
      Task { @MainActor [weak self] in
        guard let self, window != nil, let process, process.view.superview === self else { return }
        process.focus()
      }
    }
  }
}
