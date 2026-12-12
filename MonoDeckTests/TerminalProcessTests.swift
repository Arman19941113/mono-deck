import AppKit
import CoreGraphics
import Darwin
import Foundation
import SwiftTerm
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor
struct TerminalProcessTests {
  @Test func programmaticClipboardReadsDoNotReachTheHost() throws {
    let process = SwiftTermProcess()
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    #expect(terminal.terminalDelegate is TerminalClipboardDelegate)

    let host = ClipboardProbe()
    let delegate = TerminalClipboardDelegate(forwarding: host)
    #expect(delegate.clipboardRead(source: terminal) == nil)
    #expect(host.readRequests == 0)

    let copy = Data("test copy".utf8)
    delegate.clipboardCopy(source: terminal, content: copy)
    #expect(host.copied == copy)
  }

  @Test func commandKClearsVisibleOutputAndHistoryOnlyWhenTheTerminalHasFocus() throws {
    let size = CGRect(x: 0, y: 0, width: 640, height: 320)
    let window = NSWindow(
      contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
    let host = TerminalProcessView.HostView(frame: size)
    let process = SwiftTermProcess()
    window.contentView = host
    host.attach(process)
    defer { host.detach() }
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    terminal.feed(text: "scrollback output\r\n")
    terminal.feed(text: String(repeating: "\r\n", count: terminal.terminalDimensions.rows))
    terminal.feed(text: "visible output\r\n$ pending command")

    let commandK = try keyK(in: window, modifiers: .command)
    try #require(window.makeFirstResponder(nil))
    #expect(!window.performKeyEquivalent(with: commandK))
    process.focus()
    try #require(window.firstResponder === terminal)
    let shiftedCommandK = try keyK(in: window, modifiers: [.command, .shift])
    #expect(!window.performKeyEquivalent(with: shiftedCommandK))
    let original = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    #expect(original.contains("scrollback output"))
    #expect(original.contains("visible output"))

    #expect(window.performKeyEquivalent(with: commandK))
    let contents = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    #expect(!contents.contains("scrollback output"))
    #expect(!contents.contains("visible output"))
    #expect(terminal.visibleRowsText(0..<1) == ["$ pending command"])
  }

  @Test func clearingShortOutputPreservesWrappedInputAndTheCursorColumn() throws {
    let process = SwiftTermProcess()
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    let input = "$ " + String(repeating: "a", count: terminal.terminalDimensions.cols)
    terminal.feed(text: "one visible line\r\n\(input)")
    let before = terminal.terminalStateSnapshot()

    process.clearOutput()
    let after = terminal.terminalStateSnapshot()
    #expect(
      !String(decoding: terminal.getBufferAsData(), as: UTF8.self).contains("one visible line"))
    #expect(after.visibleRows.prefix(2).map(\.text).joined() == input)
    #expect(after.cursor.row == before.cursor.row - 1)
    #expect(after.cursor.col == before.cursor.col)
  }

  @Test func clearingOutputPreservesTheAlternateScreen() throws {
    let process = SwiftTermProcess()
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    terminal.feed(text: "\u{1B}[?1049happlication screen\r\nstatus line")

    process.clearOutput()

    #expect(terminal.visibleRowsText(0..<2) == ["application screen", "status line"])
  }

  @Test func clearingOutputPreservesAPendingWrapAtTheRightEdge() throws {
    let process = SwiftTermProcess()
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    let input = String(repeating: "a", count: terminal.terminalDimensions.cols)
    terminal.feed(text: "old output\r\n\(input)")

    process.clearOutput()
    terminal.feed(text: "b")

    #expect(
      terminal.visibleRowsText(0..<3).map { $0.trimmingCharacters(in: .whitespaces) }
        == ["", input, "b"])
  }

  @Test func suspendingInputDiscardsCommandsUntilResumed() async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = SwiftTermProcess(
      shell: "/bin/zsh",
      arguments: [
        "-f", "-c", "print -r -- $$ > shell.pid; read -r input; print -r -- \"$input\" > input.txt",
      ])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 640, height: 320),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = terminal
    try #require(window.makeFirstResponder(terminal))
    process.start(in: directory) { _ in }

    do {
      _ = try await readPID(directory.appending(path: "shell.pid"))
      let replacement = NSRange(location: NSNotFound, length: 0)
      process.setInputSuspended(true)
      process.focus()
      #expect(window.firstResponder !== terminal)
      #expect(!terminal.canBecomeKeyView)
      terminal.insertText("discarded", replacementRange: replacement)

      process.setInputSuspended(false)
      #expect(window.firstResponder === terminal)
      terminal.insertText("accepted", replacementRange: replacement)
      terminal.send(txt: "\r")
      let output = directory.appending(path: "input.txt")
      let deadline = ContinuousClock.now + .seconds(4)
      while ((try? String(contentsOf: output, encoding: .utf8)) ?? "").isEmpty,
        ContinuousClock.now < deadline
      {
        try await Task.sleep(for: .milliseconds(20))
      }
      #expect(try String(contentsOf: output, encoding: .utf8) == "accepted\n")
      try await process.stop()
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test func detachedViewKeepsTheForegroundJobUntilTheSessionStops() async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: "终端 \(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data(
      """
      trap '' HUP
      printf '%s\\n' "$$" > foreground.pid
      exec /bin/sleep 15
      """.utf8
    ).write(to: directory.appending(path: "foreground.sh"))
    let process = SwiftTermProcess(
      shell: "/bin/zsh",
      arguments: [
        "-f", "-i", "-c", "print -r -- $$ > shell.pid; /bin/sh ./foreground.sh; exit 0",
      ])
    var exit: TerminalProcessExit?
    process.start(in: directory) { exit = $0 }

    do {
      let shell = try await readPID(directory.appending(path: "shell.pid"))
      let job = try await readPID(directory.appending(path: "foreground.pid"))
      #expect(getsid(job) == shell)
      #expect(getpgid(job) == job)
      #expect(process.hasRunningTasks)
      let size = CGRect(x: 0, y: 0, width: 640, height: 320)
      let first = TerminalProcessView.HostView(frame: size)
      let second = TerminalProcessView.HostView(frame: size)
      let view = process.view
      first.attach(process)
      first.detach()
      #expect(kill(job, 0) == 0 && exit == nil)
      second.attach(process)
      #expect(process.view === view && view.superview === second)

      try await process.stop()
      #expect(exit != nil)
      #expect(getsid(job) != shell)
      #expect(getsid(shell) != shell)
      #expect(!process.hasRunningTasks)
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test(arguments: [
    ("/bin/sleep 15", true),
    ("/bin/zsh -fc 'read -r input'", true),
    ("/bin/zsh -fs < script", true),
    ("/bin/zsh -fi", false),
  ])
  func distinguishesForegroundTasksFromInteractiveShellsAfterExec(
    _ invocation: String, isTask: Bool
  ) async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    // Use only shell builtins, so a child process cannot make the task detection pass.
    try Data("zmodload zsh/zselect; zselect -t 1500\n".utf8)
      .write(to: directory.appending(path: "script"))
    let command = "print -r -- $$ > shell.pid; read -r input; exec \(invocation)"
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    process.start(in: directory) { _ in }

    do {
      let shell = try await readPID(directory.appending(path: "shell.pid"))
      try #require(shell == terminal.process.shellPid)
      #expect(!process.hasRunningTasks)

      terminal.send(txt: "\r")
      let deadline = ContinuousClock.now + .seconds(4)
      let expected = invocation.split(separator: " ").prefix(2).map(String.init)
      while TerminalSessionProcesses.arguments(in: shell)?.starts(with: expected) != true,
        ContinuousClock.now < deadline
      {
        try await Task.sleep(for: .milliseconds(20))
      }
      try #require(TerminalSessionProcesses.arguments(in: shell)?.starts(with: expected) == true)
      #expect(getsid(shell) == shell && getpgid(shell) == shell)
      #expect(process.hasRunningTasks == isTask)
      try await process.stop()
      #expect(!process.hasRunningTasks)
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test(arguments: BackgroundProcess.allCases)
  func detectsBackgroundJobsWithoutCountingShellHelpers(_ background: BackgroundProcess)
    async throws
  {
    let directory = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let command = """
      printf '%s\\n' "$$" > shell.pid
      \(background.command)
      printf '%s\\n' "$!" > background.pid
      read -r input
      """
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    process.start(in: directory) { _ in }

    do {
      let shell = try await readPID(directory.appending(path: "shell.pid"))
      let job = try await readPID(directory.appending(path: "background.pid"))
      try #require(getsid(job) == shell)
      defer {
        if getsid(job) == shell { kill(job, SIGKILL) }
      }
      #expect(getpgid(job) == (background.sharesShellGroup ? shell : job))
      if background == .withoutJobControl {
        _ = try await waitForJob(job, executable: "/bin/sleep", session: shell)
      }
      if background == .stopped { try await waitForStoppedProcess(job) }
      #expect(process.hasRunningTasks == (background != .helper))
      try await process.stop()
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test func reopeningWaitsForDisownedJobsAfterTheShellExits() async throws {
    let root = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    let resource = Resource.group("feature")
    let directory = root.appending(path: resource.path)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    // Keep the job alive during graceful termination so the shell exits before cleanup finishes.
    let command = """
      /bin/sh -c 'trap "" HUP TERM; exec /bin/sleep 15' </dev/null >/dev/null 2>&1 &!
      print -r -- $! > background.pid
      read -r input
      exit 42
      """
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    var processes: [any TerminalProcess] = [process, TerminalProcessStub()]
    let model = TerminalModel(makeProcess: { processes.removeFirst() })
    let session = try await model.open(in: directory, workspace: root, resource: resource)

    do {
      let shell = terminal.process.shellPid
      let pid = try await readPID(directory.appending(path: "background.pid"))
      let child = try await waitForJob(pid, executable: "/bin/sleep", session: shell)
      defer { if child.isRunning { kill(child.pid, SIGKILL) } }
      terminal.send(txt: "\r")
      let deadline = ContinuousClock.now + .seconds(4)
      while terminal.process.shellPid != 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(terminal.process.shellPid == 0)
      let reopened = try await model.open(in: directory, workspace: root, resource: resource)
      #expect(reopened !== session && reopened.isRunning)
      #expect(session.exit == .exited(42))
      #expect(!child.isRunning)
      try await model.endSessions()
    } catch {
      try? await model.endSessions()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func stopsDetachedTasksOwnedByTheExitingSession(_ shellExitsNaturally: Bool) async throws {
    let fixture = try DetachedProcessFixture.make()
    defer { fixture.remove() }
    let otherFixture = try DetachedProcessFixture.make()
    defer { otherFixture.remove() }
    let process = fixture.makeTerminal()
    let otherProcess = otherFixture.makeTerminal()
    var exit: TerminalProcessExit?
    var job: VerifiedJob?
    var jobWasRunningAtExit: Bool?
    process.start(in: fixture.directory) {
      jobWasRunningAtExit = job?.isRunning
      exit = $0
    }
    otherProcess.start(in: otherFixture.directory) { _ in }

    do {
      let detached = try await fixture.waitForJob()
      job = detached
      let otherJob = try await otherFixture.waitForJob()
      #expect(getsid(detached.pid) == detached.pid)
      #expect(process.hasRunningTasks)
      #expect(otherProcess.hasRunningTasks)

      if shellExitsNaturally {
        try Data().write(to: fixture.directory.appending(path: "exit-shell"))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while exit == nil, clock.now < deadline {
          try await clock.sleep(for: .milliseconds(20))
        }
        try #require(exit == .exited(42))
      } else {
        try await process.stop()
        #expect(exit != nil)
      }

      #expect(jobWasRunningAtExit == false)
      #expect(!detached.isRunning)
      #expect(!process.hasRunningTasks)
      #expect(otherJob.isRunning)
      #expect(otherProcess.hasRunningTasks)
      try await otherProcess.stop()
      #expect(!otherJob.isRunning)
    } catch {
      try? await process.stop()
      try? await otherProcess.stop()
      throw error
    }
  }

  @Test func launchesDashAsALoginShellInTheSelectedDirectory() async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: "终端 \(UUID())")
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let command = #"printf '%s\n' "$0" "$PWD" > shell.txt; exit 42"#
    let process = SwiftTermProcess(shell: "/bin/dash", arguments: ["-c", command])
    var exit: TerminalProcessExit?
    process.start(in: directory) { exit = $0 }
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    do {
      while exit == nil, clock.now < deadline {
        try await clock.sleep(for: .milliseconds(20))
      }
      #expect(exit == .exited(42))
      let output = try String(contentsOf: directory.appending(path: "shell.txt"), encoding: .utf8)
      #expect(output == "-dash\n\(directory.path)\n")
      try await process.stop()
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test func disappearingDirectoryDoesNotLaunchTheShellElsewhere() async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-c", "exit 42"])
    var exit: TerminalProcessExit?
    process.start(in: directory) { exit = $0 }
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while exit == nil, clock.now < deadline {
      try await clock.sleep(for: .milliseconds(20))
    }
    #expect(exit == .exited(126))
    try await process.stop()
  }

  private func keyK(in window: NSWindow, modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
    try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "k",
        charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
  }

  private func readPID(_ url: URL) async throws -> pid_t {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while clock.now < deadline {
      if let value = try? String(contentsOf: url, encoding: .utf8),
        let pid = pid_t(value.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
      {
        return pid
      }
      try await clock.sleep(for: .milliseconds(20))
    }
    return try #require(nil as pid_t?, "No process ID was written to \(url.lastPathComponent)")
  }

  private func waitForStoppedProcess(_ pid: pid_t) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while clock.now < deadline {
      var info = proc_bsdinfo()
      let size = Int32(MemoryLayout.size(ofValue: info))
      if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
        info.pbi_status == UInt32(SSTOP)
      {
        return
      }
      try await clock.sleep(for: .milliseconds(20))
    }
    Issue.record("Background process did not stop")
  }

  private func waitForJob(_ pid: pid_t, executable: String, session: pid_t) async throws
    -> VerifiedJob
  {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while clock.now < deadline {
      if let job = VerifiedJob(pid: pid, executable: executable, session: session) { return job }
      try await clock.sleep(for: .milliseconds(20))
    }
    return try #require(nil as VerifiedJob?, "Terminal task did not launch")
  }

  enum BackgroundProcess: CaseIterable {
    case helper
    case running
    case stopped
    case withoutJobControl

    var sharesShellGroup: Bool { self == .helper || self == .withoutJobControl }

    var command: String {
      switch self {
      case .helper: "zmodload zsh/zselect; unsetopt MONITOR; (zselect -t 1500) &"
      case .running: "/bin/sleep 15 &"
      case .stopped: #"/bin/sh -c 'kill -STOP "$$"; exec /bin/sleep 15' &"#
      case .withoutJobControl: "unsetopt MONITOR; /bin/sleep 15 &"
      }
    }
  }
}

@MainActor private final class ClipboardProbe: TerminalViewDelegate {
  private(set) var readRequests = 0
  private(set) var copied: Data?

  func clipboardRead(source: TerminalView) -> Data? {
    readRequests += 1
    return Data("test clipboard text".utf8)
  }

  func clipboardCopy(source: TerminalView, content: Data) { copied = content }
  func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
  func setTerminalTitle(source: TerminalView, title: String) {}
  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
  func send(source: TerminalView, data: ArraySlice<UInt8>) {}
  func scrolled(source: TerminalView, position: Double) {}
  func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

private struct DetachedProcessFixture {
  let directory: URL
  private var pidFile: URL { directory.appending(path: "detached.pid") }

  static func make() throws -> Self {
    let directory = TestEnvironment.temporaryDirectory.appending(
      path: "mono-deck-detached-terminal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let fixture = Self(directory: directory.resolvingSymlinksInPath())
    do {
      try Data(
        """
        import os
        import time

        launcher = os.getpid()
        if os.fork() != 0:
            os._exit(0)

        os.setsid()
        with open(os.devnull, "r+b", buffering=0) as sink:
            for descriptor in (0, 1, 2):
                os.dup2(sink.fileno(), descriptor)
        deadline = time.monotonic() + 3
        while os.getppid() == launcher:
            if time.monotonic() >= deadline:
                os._exit(1)
            time.sleep(0.01)
        with open("detached.pid", "w") as pid_file:
            pid_file.write(str(os.getpid()))
        os.execve("/bin/sleep", ["/bin/sleep", "15"], {})
        """.utf8
      ).write(to: fixture.directory.appending(path: "launch.py"))
      return fixture
    } catch {
      fixture.remove()
      throw error
    }
  }

  @MainActor func makeTerminal() -> SwiftTermProcess {
    let command = """
      /usr/bin/python3 ./launch.py || exit 126
      zmodload zsh/zselect || exit 126
      while [[ ! -f exit-shell ]]; do zselect -t 2; done
      exit 42
      """
    return SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-c", command])
  }

  func waitForJob() async throws -> VerifiedJob {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(4)
    while clock.now < deadline {
      if let job = currentJob() { return job }
      try await clock.sleep(for: .milliseconds(20))
    }
    return try #require(nil as VerifiedJob?, "Detached test process did not launch")
  }

  func remove() {
    if let job = currentJob(), job.isRunning { kill(job.pid, SIGKILL) }
    try? FileManager.default.removeItem(at: directory)
  }

  private func currentJob() -> VerifiedJob? {
    guard let value = try? String(contentsOf: pidFile, encoding: .utf8),
      let pid = pid_t(value)
    else { return nil }
    return VerifiedJob(pid: pid, executable: "/bin/sleep", session: pid)
  }
}

private struct VerifiedJob: Equatable {
  let pid: pid_t
  private let executable: String
  private let session: pid_t
  private let seconds: UInt64
  private let microseconds: UInt64

  init?(pid: pid_t, executable: String, session: pid_t) {
    guard pid > 1, getsid(pid) == session, executablePath(of: pid) == executable else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
      info.pbi_uid == geteuid(), info.pbi_status != UInt32(SZOMB)
    else { return nil }
    self.pid = pid
    self.executable = executable
    self.session = session
    seconds = info.pbi_start_tvsec
    microseconds = info.pbi_start_tvusec
  }

  var isRunning: Bool { Self(pid: pid, executable: executable, session: session) == self }
}

private func executablePath(of pid: pid_t) -> String? {
  var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
  guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
  let actual = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }, as: UTF8.self))
  return PathSafety.canonical(actual).path
}
