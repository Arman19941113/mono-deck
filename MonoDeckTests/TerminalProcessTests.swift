import AppKit
import CoreGraphics
import Darwin
import Foundation
import Observation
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

    let commandK = try commandKey("k", code: 40, in: window)
    try #require(window.makeFirstResponder(nil))
    #expect(!window.performKeyEquivalent(with: commandK))
    process.focus()
    try #require(window.firstResponder === terminal)
    let shiftedCommandK = try commandKey("K", code: 40, in: window, shift: true)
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

  @Test func clearingForegroundOutputMovesOnlyATrailingBlankLineToTheTop() async throws {
    let process = SwiftTermProcess(
      shell: "/bin/zsh", arguments: ["-f", "-i", "-c", "/bin/sleep 15; read -r input"])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    try await withRunningProcess(process) { _ in
      try await waitForForegroundState(process, active: true)

      // Move back to an empty line above a status line drawn by the foreground job.
      terminal.feed(text: "starting\r\n\r\nstatus\r\u{1B}[A")
      process.clearOutput()
      terminal.feed(text: "input")
      #expect(terminal.visibleRowsText(1..<3) == ["input", "status"])

      terminal.feed(text: "\r\n\r\n")
      process.clearOutput()
      terminal.feed(text: "next log")
      #expect(terminal.visibleRowsText(0..<3) == ["next log", "", ""])

      // A status bar can consist entirely of cells erased with a background color.
      terminal.feed(text: "\r\n\r\n\u{1B}[44m\u{1B}[2K\u{1B}[0m\u{1B}[A")
      process.clearOutput()
      let screen = try #require(terminal.terminalContentSnapshot(region: .viewport))
      #expect(screen.cursorRow == screen.liveTopRow + 1)
      #expect(screen.rows[2].cells.allSatisfy { $0.attribute.bg == .ansi256(code: 4) })

      // Restrict scrolling to rows 2–5, leaving the header outside the region.
      terminal.feed(text: "\u{1B}[2J\u{1B}[2;5rheader\r\nready\r\n")
      process.clearOutput()
      terminal.feed(text: "log")
      #expect(terminal.visibleRowsText(0..<3) == ["log", "", ""])
      terminal.feed(text: "\u{1B}[5;1H\n")
      #expect(terminal.terminalStateSnapshot().cursor.row == 4)
      try await process.stop()
    }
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

  @Test func successiveShortCommandsNeverShowSidebarActivity() async throws {
    // The sequence outlasts the display delay, but each foreground group is short-lived.
    let command = """
      repeat 5 do
        /bin/ls >/dev/null
        /bin/sleep 0.04
      done
      print -r -- $$ > done.pid
      read -r input
      """
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    withObservationTracking {
      _ = process.showsSidebarActivity
    } onChange: {
      Issue.record("A short foreground command changed the sidebar")
    }
    try await withRunningProcess(process) { directory in
      _ = try await readPID(directory.appending(path: "done.pid"))
      try await Task.sleep(for: .milliseconds(200))
      #expect(!process.hasForegroundTask)
      #expect(!process.showsSidebarActivity)
      try await process.stop()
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
      read -r input
      exec /bin/sleep 15
      """.utf8
    ).write(to: directory.appending(path: "foreground.sh"))
    let command = """
      print -r -- $$ > shell.pid
      /bin/sh -c 'trap "" HUP; exec /bin/sleep 15' </dev/null >/dev/null 2>&1 &
      print -r -- $! > background.pid
      /bin/sh ./foreground.sh
      read -r input
      """
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    var exit: TerminalProcessExit?
    process.start(in: directory) { exit = $0 }

    do {
      let shell = try await readPID(directory.appending(path: "shell.pid"))
      let pid = try await readPID(directory.appending(path: "background.pid"))
      let background = try await waitForJob(pid, executable: "/bin/sleep", session: shell)
      defer { if background.isRunning { kill(background.pid, SIGKILL) } }
      let job = try await readPID(directory.appending(path: "foreground.pid"))
      #expect(getsid(job) == shell)
      #expect(getpgid(job) == job)
      #expect(process.hasForegroundTask)
      let size = CGRect(x: 0, y: 0, width: 640, height: 320)
      let first = TerminalProcessView.HostView(frame: size)
      let second = TerminalProcessView.HostView(frame: size)
      let view = process.view
      first.attach(process)
      first.detach()
      try await waitForForegroundState(process, active: true)
      #expect(kill(job, 0) == 0 && exit == nil)
      second.attach(process)
      #expect(process.view === view && view.superview === second)

      let terminal = try #require(view as? LocalProcessTerminalView)
      terminal.send(txt: "\r")
      _ = try await waitForJob(job, executable: "/bin/sleep", session: shell)
      #expect(process.showsSidebarActivity)

      try await process.stop()
      #expect(exit != nil)
      #expect(getsid(job) != shell)
      #expect(getsid(shell) != shell)
      #expect(background.isRunning)
      #expect(!process.hasForegroundTask)
      #expect(!process.showsSidebarActivity)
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
      #expect(!process.hasForegroundTask)
      #expect(!process.showsSidebarActivity)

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
      if !isTask {
        terminal.send(txt: "print -r -- $$ > done.pid\r")
        #expect(try await readPID(directory.appending(path: "done.pid")) == shell)
      }
      try await waitForForegroundState(process, active: isTask)
      try await process.stop()
      #expect(!process.hasForegroundTask)
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test(arguments: BackgroundProcess.allCases)
  func ignoresBackgroundJobsAndShellHelpers(_ background: BackgroundProcess)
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
      #expect(!process.hasForegroundTask)
      #expect(!process.showsSidebarActivity)
      try await process.stop()
    } catch {
      try? await process.stop()
      throw error
    }
  }

  @Test func foregroundPipelineRemainsVisibleAfterItsLeaderExits() async throws {
    let command = """
      /usr/bin/true | /bin/sh -c 'echo $$ > stage.pid; exec /bin/sleep 15'
      read -r input
      """
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i", "-c", command])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    try await withRunningProcess(process) { directory in
      let shell = terminal.process.shellPid
      let pid = try await readPID(directory.appending(path: "stage.pid"))
      let job = try await waitForJob(pid, executable: "/bin/sleep", session: shell)
      defer { if job.isRunning { kill(job.pid, SIGKILL) } }
      let group = getpgid(pid)
      try #require(group > 1 && group != pid && group != shell)
      try await waitForForegroundState(process, active: true)
      try await process.stop()
      #expect(!job.isRunning)
    }
  }

  @Test func foregroundStateFollowsJobControlWithoutStartingAnotherProcess() async throws {
    let process = SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i"])
    let terminal = try #require(process.view as? LocalProcessTerminalView)
    try await withRunningProcess(process) { directory in
      let shell = terminal.process.shellPid
      terminal.send(txt: "/bin/sleep 15 &\rprint -r -- $! > job.pid\r")
      let pid = try await readPID(directory.appending(path: "job.pid"))
      let job = try await waitForJob(pid, executable: "/bin/sleep", session: shell)
      defer { if job.isRunning { kill(job.pid, SIGKILL) } }
      try await waitForForegroundState(process, active: false)

      terminal.send(txt: "fg\r")
      try await waitForForegroundState(process, active: true)
      // Foreground ownership can change without a new shell event.
      let activity = TerminalActivity()
      defer { activity.clear() }
      let info = try #require(TerminalSessionProcesses.processInfo(shell))
      let started = ContinuousClock.now
      activity.refresh(shell: .init(info)) {
        process.hasForegroundTask ? pid : nil
      }
      #expect(!activity.isVisible)
      try await waitForActivity(activity, visible: true)
      #expect(ContinuousClock.now >= started + .milliseconds(150))
      terminal.send(txt: "\u{1A}")
      try await waitForStoppedProcess(pid)
      try await waitForForegroundState(process, active: false)
      try await waitForActivity(activity, visible: false)

      terminal.send(txt: "fg\r")
      try await waitForForegroundState(process, active: true)
      try await waitForActivity(activity, visible: true)
      try #require(job.isRunning && kill(pid, SIGTERM) == 0)
      try await waitForForegroundState(process, active: false)
      try await waitForActivity(activity, visible: false)
      #expect(process.shellIsRunning)
      try await process.stop()
    }
  }

  @Test func reopeningAfterShellExitLeavesDisownedJobsRunning() async throws {
    let root = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    let resource = Resource.group("feature")
    let directory = root.appending(path: resource.path)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let command = """
      /bin/sh -c 'trap "" HUP; exec /bin/sleep 15' </dev/null >/dev/null 2>&1 &!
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
      #expect(child.isRunning)
      try await model.endSessions()
    } catch {
      try? await model.endSessions()
      throw error
    }
  }

  @Test(arguments: [false, true])
  func detachedTasksSurviveSessionEnd(_ shellExitsNaturally: Bool) async throws {
    let fixture = try DetachedProcessFixture.make()
    defer { fixture.remove() }
    let process = fixture.makeTerminal()
    let model = TerminalModel()
    let resource = Resource.group("feature")
    let session = try await model.open(
      in: fixture.directory, workspace: fixture.directory, resource: resource, process: process)
    do {
      let detached = try await fixture.waitForJob()
      #expect(getsid(detached.pid) == detached.pid)
      #expect(!process.hasForegroundTask && !process.showsSidebarActivity)

      if shellExitsNaturally {
        try Data().write(to: fixture.directory.appending(path: "exit-shell"))
        try await eventually { session.exit == .exited(42) }
      } else {
        try await model.endSessions(in: fixture.directory, resources: [resource])
      }

      #expect(model.openSessions().isEmpty && !process.shellIsRunning)
      #expect(detached.isRunning)
    } catch {
      try? await model.endSessions()
      throw error
    }
  }

  @Test func splitInheritsTheShellDirectoryAndStopsOnlyItsOwnForegroundJob() async throws {
    let root = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    let resource = Resource.group("feature")
    let directory = root.appending(path: resource.path)
    let subdirectory = directory.appending(path: "测试 子目录")
    try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = TerminalModel(makeProcess: {
      SwiftTermProcess(shell: "/bin/zsh", arguments: ["-f", "-i"])
    })
    func startJob(in session: TerminalModel.Session, name: String) async throws -> VerifiedJob {
      let view = try #require(session.process.view as? LocalProcessTerminalView)
      let shell = view.process.shellPid
      view.send(txt: "/bin/sh -c 'echo $$ > \(name).pid; exec /bin/sleep 15'\r")
      let pid = try await readPID(subdirectory.appending(path: "\(name).pid"))
      return try await waitForJob(pid, executable: "/bin/sleep", session: shell)
    }
    do {
      let first = try await model.open(in: directory, workspace: root, resource: resource)
      let tab = try #require(model.tab(in: root, for: resource))
      let source = try #require(first.process.view as? LocalProcessTerminalView)
      source.send(txt: "cd '测试 子目录'\r")
      let left = try await startJob(in: first, name: "left")
      defer { if left.isRunning { kill(left.pid, SIGKILL) } }
      let second = try model.split(first, toward: .right)
      let right = try await startJob(in: second, name: "right")
      defer { if right.isRunning { kill(right.pid, SIGKILL) } }
      try await eventually { tab.activePaneCount == 2 }
      try await model.close(second)
      #expect(!right.isRunning && left.isRunning && tab.activePaneCount == 1)
      #expect(second.process.workingDirectory == nil)
      try #require(left.isRunning && kill(left.pid, SIGTERM) == 0)
      try await eventually { tab.activePaneCount == 0 }
      #expect(first.isRunning && tab.layout?.focused === first)
      source.send(txt: "exit\r")
      try await eventually { tab.layout == nil }
      #expect(model.activePaths().isEmpty)
    } catch {
      try? await model.endSessions()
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

  private func withRunningProcess(
    _ process: SwiftTermProcess, perform: (URL) async throws -> Void
  ) async throws {
    let directory = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    process.start(in: directory) { _ in }
    do {
      try await perform(directory)
    } catch {
      try? await process.stop()
      throw error
    }
  }

  private func waitForForegroundState(_ process: SwiftTermProcess, active: Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while process.showsSidebarActivity != active || process.hasForegroundTask != active,
      ContinuousClock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(process.showsSidebarActivity == active)
    #expect(process.hasForegroundTask == active)
  }

  private func waitForActivity(_ activity: TerminalActivity, visible: Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while activity.isVisible != visible, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(activity.isVisible == visible)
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
