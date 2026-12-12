import AppKit
import Testing

@testable import MonoDeck
@testable import MonoDeckCore

@MainActor struct TerminalModelTests {
  @Test func sessionsAreReusedWithinEachResourceAndEndOnlyInScope() async throws {
    let fixture = try TerminalWorkspace()
    defer { fixture.remove() }
    let first = Resource.member(groupName: "feature", repositoryID: "backend")
    let second = Resource.member(groupName: "feature", repositoryID: "frontend")
    let firstDirectory = try fixture.createDirectory(for: first)
    let secondDirectory = try fixture.createDirectory(for: second)
    let backend = TerminalProcessStub()
    let frontend = TerminalProcessStub()
    var processes = [backend, frontend]
    let model = TerminalModel(makeProcess: { processes.removeFirst() })

    let firstSession = try await model.open(
      in: firstDirectory, workspace: fixture.root, resource: first)
    #expect(model.session(in: fixture.root, for: second) == nil)
    let secondSession = try await model.open(
      in: secondDirectory, workspace: fixture.root, resource: second)
    #expect(model.session(in: fixture.root, for: first) === firstSession)
    #expect(
      try await model.open(in: firstDirectory, workspace: fixture.root, resource: first)
        === firstSession
    )
    #expect(backend.startDirectories == [firstDirectory])
    #expect(frontend.startDirectories == [secondDirectory])
    #expect(model.activePaths(in: fixture.root) == [first.path, second.path])

    try await model.endSessions(in: fixture.root, resources: [first])

    #expect(model.session(in: fixture.root, for: first) == nil)
    #expect(model.session(in: fixture.root, for: second) === secondSession)
    #expect(backend.stopCount == 1 && frontend.stopCount == 0)
    try await model.endSessions()
  }

  @Test func replacingADirectoryDoesNotReuseItsSession() async throws {
    let fixture = try TerminalWorkspace()
    defer { fixture.remove() }
    let resource = Resource.group("feature")
    let directory = try fixture.createDirectory(for: resource)
    let original = TerminalProcessStub()
    let replacement = TerminalProcessStub()
    var processes = [original, replacement]
    let model = TerminalModel(makeProcess: { processes.removeFirst() })
    try await model.open(in: directory, workspace: fixture.root, resource: resource)

    try FileManager.default.moveItem(
      at: directory, to: fixture.root.appending(path: "previous-feature"))
    try fixture.createDirectory(for: resource)
    #expect(model.session(in: fixture.root, for: resource) == nil)
    try await model.reconcile(WorkspaceRecord(root: fixture.root.path), resources: [resource])
    #expect(original.stopCount == 1)

    let newSession = try await model.open(
      in: directory, workspace: fixture.root, resource: resource)
    #expect(newSession.process === replacement && newSession.isRunning)
    try await model.endSessions()
  }

  @Test func keepsNaturallyExitedSessionUntilRestart() async throws {
    let fixture = try TerminalWorkspace()
    defer { fixture.remove() }
    let resource = Resource.repository("service")
    let directory = try fixture.createDirectory(for: resource)
    let first = TerminalProcessStub()
    let second = TerminalProcessStub()
    var processes = [first, second]
    let model = TerminalModel(makeProcess: { processes.removeFirst() })
    let exited = try await model.open(in: directory, workspace: fixture.root, resource: resource)

    first.reportExit(.exited(7))
    #expect(model.activePaths().isEmpty)
    #expect(model.session(in: fixture.root, for: resource) === exited)
    #expect(exited.exit == .exited(7))

    let restarted = try await model.open(in: directory, workspace: fixture.root, resource: resource)
    #expect(restarted !== exited)
    #expect(first.stopCount == 0)
    try await model.endSessions()
  }

  @Test func reopeningJoinsCleanupAfterLeavingAndReturningToTerminal() async throws {
    let fixture = try TerminalWorkspace()
    defer { fixture.remove() }
    let resource = Resource.repository("service")
    let directory = try fixture.createDirectory(for: resource)
    let original = TerminalProcessStub()
    let replacement = TerminalProcessStub()
    var processes = [original, replacement]
    let model = TerminalModel(makeProcess: { processes.removeFirst() })
    let previous = try await model.open(in: directory, workspace: fixture.root, resource: resource)

    original.needsCleanup = true
    original.stopError = TerminalProcessStopError.timedOut
    original.reportExit(.exited(0))
    await #expect(throws: TerminalProcessStopError.self) {
      try await model.open(in: directory, workspace: fixture.root, resource: resource)
    }
    #expect(model.session(in: fixture.root, for: resource) === previous)
    #expect(previous.exit == .exited(0))
    #expect(original.stopCount == 1 && replacement.startDirectories.isEmpty)

    original.stopError = nil
    original.holdStop = true
    defer { original.releaseStop() }
    var stillSelected = true
    let first = Task {
      try await model.open(in: directory, workspace: fixture.root, resource: resource) {
        stillSelected
      }
    }
    try await original.waitForStop()
    #expect(previous.isEnding && previous.exit == .exited(0))
    stillSelected = false
    Task { original.releaseStop() }
    let reopened = try await model.open(in: directory, workspace: fixture.root, resource: resource)

    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(reopened !== previous && reopened.isRunning)
    #expect(replacement.startDirectories == [directory])
    #expect(original.stopCount == 2)
    try await model.endSessions()
  }

  @Test func failedStopKeepsTheSessionOnlyWhileTheShellIsAlive() async throws {
    let fixture = try TerminalWorkspace()
    defer { fixture.remove() }
    let resource = Resource.repository("service")
    let directory = try fixture.createDirectory(for: resource)
    let process = TerminalProcessStub(stopError: TerminalProcessStopError.timedOut)
    let model = TerminalModel(makeProcess: { process })
    let session = try await model.open(in: directory, workspace: fixture.root, resource: resource)

    await #expect(throws: TerminalProcessStopError.self) { try await model.endSessions() }
    #expect(session.isRunning && model.activePaths() == [resource.path])

    process.holdStop = true
    defer { process.releaseStop() }
    let retry = Task { try await model.endSessions() }
    try await process.waitForStop()
    process.reportExit(.exited(0))
    process.releaseStop()
    await #expect(throws: TerminalProcessStopError.self) { try await retry.value }
    #expect(model.activePaths().isEmpty)
    #expect(session.exit == .exited(0))
  }

  private struct TerminalWorkspace {
    let root = TestEnvironment.temporaryDirectory.appending(path: UUID().uuidString)

    init() throws {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    @discardableResult
    func createDirectory(for resource: Resource) throws -> URL {
      let directory = root.appending(path: resource.path)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      return directory
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }
}

@MainActor final class TerminalProcessStub: TerminalProcess {
  let view = NSView()
  var shellIsRunning: Bool { onExit != nil }
  var hasRunningTasks: Bool
  var needsCleanup = false
  var holdStop = false
  var stopError: Error?
  private(set) var startDirectories: [URL] = []
  private(set) var inputSuspended = false
  private(set) var stopCount = 0
  private var stopContinuation: CheckedContinuation<Void, Never>?
  private var onExit: ((TerminalProcessExit) -> Void)?

  init(hasRunningTasks: Bool = false, stopError: Error? = nil) {
    self.hasRunningTasks = hasRunningTasks
    self.stopError = stopError
  }

  func start(in directory: URL, onExit: @escaping (TerminalProcessExit) -> Void) {
    startDirectories.append(directory)
    self.onExit = onExit
  }

  func focus() {}
  func clearOutput() {}
  func setInputSuspended(_ suspended: Bool) { inputSuspended = suspended }

  func reportExit(_ exit: TerminalProcessExit) {
    onExit?(exit)
    onExit = nil
  }

  func stop() async throws {
    stopCount += 1
    if holdStop { await withCheckedContinuation { stopContinuation = $0 } }
    if let stopError { throw stopError }
    needsCleanup = false
    reportExit(.exited(0))
  }

  func waitForStop() async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while stopContinuation == nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(stopContinuation != nil)
  }

  func releaseStop() {
    holdStop = false
    stopContinuation?.resume()
    stopContinuation = nil
  }
}
