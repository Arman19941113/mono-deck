import AppKit
import Darwin
import MonoDeckCore
import SwiftTerm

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
  var showsSidebarActivity: Bool { get }
  var shellIsRunning: Bool { get }
  var workingDirectory: URL? { get }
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
  private var exitHandler: ((TerminalProcessExit) -> Void)?
  private var stopTask: Task<Void, Error>?

  private let activity = TerminalActivity()
  var showsSidebarActivity: Bool { activity.isVisible }
  var view: NSView { terminal }
  // SwiftTerm clears the PID before it finishes draining output and delivers the exit callback.
  var shellIsRunning: Bool { terminal.process.shellPid > 1 }
  var hasForegroundTask: Bool { foregroundTaskGroup() != nil }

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
    exitHandler = onExit
    var environment = ProcessInfo.processInfo.environment
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    environment["TERM_PROGRAM"] = "MonoDeck"
    environment["SHELL"] = shell
    environment["PWD"] = directory.path
    terminal.startProcess(
      executable: Self.launcher,
      args: Self.launcherArguments + [directory.path, shell] + arguments,
      environment: environment.map { "\($0.key)=\($0.value)" })
    identity = ShellIdentity(terminal.process.shellPid)
    guard let leader = identity?.process else { return }
    sessionProcesses.observeShell(leader) { [weak self, weak sessionProcesses] in
      guard let self, let sessionProcesses, self.sessionProcesses === sessionProcesses
      else { return }
      self.activity.refresh(shell: leader) {
        [weak self] in self?.foregroundTaskGroup()
      }
    }
  }

  var workingDirectory: URL? {
    // Read the local shell rather than trusting OSC 7 from a program or remote host.
    guard let identity, identity.currentProcessInfo() != nil else { return nil }
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(identity.pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size,
      identity.currentProcessInfo() != nil
    else { return nil }
    return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
      guard let path = String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8),
        path.hasPrefix("/")
      else { return nil }
      return URL(fileURLWithPath: path, isDirectory: true)
    }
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

    let cursorRow = screen.cursorRow - screen.liveTopRow
    guard screen.rows.indices.contains(cursorRow) else { return }
    var firstInputRow = cursorRow
    while firstInputRow > 0, screen.rows[firstInputRow].isWrapped { firstInputRow -= 1 }
    guard firstInputRow > 0 else { return }

    let hasForegroundJob = foregroundGroup() != nil
    if hasForegroundJob, screen.cursorColumn == 0, !screen.rows[cursorRow].isWrapped,
      screen.rows[cursorRow...].allSatisfy(\.isVisuallyBlank)
    {
      // Erase above and home the cursor without scrolling inside the job's scroll region.
      terminal.feed(text: "\u{1B}[1J\u{1B}[H")
    } else if hasForegroundJob || screen.cursorColumn == screen.dimensions.cols - 1 {
      // Preserve a pending wrap or a foreground job's position within its interface.
      terminal.feed(text: "\u{1B}[1;1;\(firstInputRow);\(screen.dimensions.cols)$z")
    } else {
      // Scroll the old rows out of view, then move the cursor with the retained line.
      terminal.feed(text: "\u{1B}[\(firstInputRow)S\u{1B}[\(firstInputRow)A")
    }
  }

  func stop() async throws {
    if let stopTask { return try await stopTask.value }
    guard exitHandler != nil else { return }
    let task = Task {
      defer { stopTask = nil }
      try await stopPTY()
    }
    stopTask = task
    try await task.value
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

  private func stopPTY() async throws {
    await stopForegroundGroup()
    guard exitHandler != nil else { return }
    let shell = identity ?? ShellIdentity(terminal.process.shellPid)
    let clock = ContinuousClock()
    if let shell {
      if shell.currentProcessInfo() != nil { kill(shell.pid, SIGHUP) }
    } else {
      terminal.terminate()
    }
    if !(await waitForShellExit(until: clock.now + .seconds(1))) {
      if let shell, shell.currentProcessInfo() != nil { kill(shell.pid, SIGKILL) }
      guard await waitForShellExit(until: clock.now + .seconds(1)) else {
        throw TerminalProcessStopError.timedOut
      }
    }
  }

  private func stopForegroundGroup() async {
    // Never signal the shell's own group, which may include background jobs.
    guard let identity, let group = foregroundGroup() else { return }
    func canSignal() -> Bool {
      TerminalSessionProcesses.hasRunningMember(in: group, session: identity.pid)
        && foregroundGroup() == group
    }
    guard canSignal(), killpg(group, SIGTERM) == 0 else { return }
    let deadline = ContinuousClock.now + .milliseconds(300)
    while canSignal() {
      if ContinuousClock.now >= deadline {
        killpg(group, SIGKILL)
        return
      }
      try? await Task.sleep(for: .milliseconds(25))
    }
  }

  private func foregroundTaskGroup() -> pid_t? {
    guard sessionProcesses != nil,
      let shell = identity ?? ShellIdentity(terminal.process.shellPid),
      let attachment = controllingTerminal(for: shell), attachment.foreground > 1
    else { return nil }
    let group = attachment.foreground
    if group == shell.pid {
      return hasForegroundReplacement(of: shell, device: attachment.device) ? group : nil
    }
    // An elevated job can own the foreground even when its process details are inaccessible.
    return killpg(group, 0) == 0 || errno == EPERM ? group : nil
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
      let invocation = TerminalSessionProcesses.arguments(in: shell.pid)
      let options = invocation?.dropFirst()
      if executable == Self.launcher, options?.starts(with: Self.launcherArguments) == true {
        return false
      }
      if isExpectedShell {
        // The original login shell may temporarily redirect stdin while running a builtin.
        guard let options else { return false }
        let sameArguments = options.elementsEqual(arguments)
        if sameArguments, invocation?.first?.hasPrefix("-") == true { return false }
        if !shell.hasRedirectedInput(from: device),
          sameArguments || isInteractiveInvocation(options)
        {
          return false
        }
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
    while exitHandler != nil, clock.now < deadline {
      try? await clock.sleep(for: .milliseconds(25))
    }
    return exitHandler == nil
  }

  private func shellFinished(_ exit: TerminalProcessExit) {
    activity.clear()
    sessionProcesses = nil
    identity = nil
    let handler = exitHandler
    exitHandler = nil
    handler?(exit)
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

extension TerminalContentRowSnapshot {
  fileprivate var isVisuallyBlank: Bool {
    // SwiftTerm's isBlank only checks text. Backgrounds and decorations can still be visible.
    cells.allSatisfy { cell in
      cell.isBlank
        && (cell.attribute.bg == .defaultColor || cell.attribute.bg == .defaultInvertedColor)
        && cell.attribute.style.isDisjoint(with: [.inverse, .underline, .crossedOut])
    }
  }
}

private final class SessionTerminalView: LocalProcessTerminalView {
  private lazy var clipboardDelegate = TerminalClipboardDelegate(forwarding: self)
  private var inputSuspended = false
  private var restoreFocus = false

  override var hasFocus: Bool {
    didSet {
      if hasFocus { (superview as? TerminalProcessView.HostView)?.pane?.session.didFocus() }
    }
  }

  // Let SwiftTerm handle mouse reporting before AppKit asks for a context menu.
  override func menu(for event: NSEvent) -> NSMenu? {
    (superview as? TerminalProcessView.HostView)?.menu(for: event) ?? super.menu(for: event)
  }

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
