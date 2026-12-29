import AppKit
import Foundation
import MonoDeckCore
import Testing

@testable import MonoDeck

@MainActor func commandKey(
  _ key: String, code: UInt16, in window: NSWindow, shift: Bool = false
) throws -> NSEvent {
  try #require(
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command,
      timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
      charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
}

@MainActor func eventually(
  timeout: Duration = .seconds(10),
  diagnostics: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation,
  _ condition: () -> Bool
) async throws {
  let deadline = ContinuousClock.now.advanced(by: timeout)
  while !condition(), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(10))
  }
  try #require(condition(), "\(diagnostics())", sourceLocation: sourceLocation)
}

@MainActor final class QuitProbe {
  weak var delegate: AppDelegate?
  var replies: [NSApplication.TerminateReply] = []

  func attach(to model: AppModel) -> AppDelegate {
    let delegate = AppDelegate(terminate: request)
    self.delegate = delegate
    delegate.model = model
    return delegate
  }

  func request(_ application: NSApplication) {
    guard let delegate else {
      Issue.record("Missing application delegate")
      return
    }
    replies.append(delegate.applicationShouldTerminate(application))
  }
}

extension GitBrowserModel {
  func activateAndWaitForPreload(in record: WorkspaceRecord, including resources: Set<Resource>)
    async
  {
    activatePreload(in: record, including: resources)
    await detailPreloadTask?.value
    drainPreload()
    await snapshotPreloadTask?.value
    drainPreload()
  }
}

@MainActor final class RepositoryReadClock {
  private(set) var now = ContinuousClock.now
  func advance(_ duration: Duration) { now = now.advanced(by: duration) }
}

final class DiskCacheTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value = Date(timeIntervalSince1970: 1_800_000_000)
  var now: Date { lock.withLock { value } }
  func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

final class RepositoryReadCounts: @unchecked Sendable {
  private let lock = NSLock()
  private var counts: [String: Int] = [:]
  var diagnostics: RepositoryReadDiagnostics {
    .init { [self] event in lock.withLock { counts[event.name, default: 0] += event.count } }
  }
  func count(_ name: String) -> Int { lock.withLock { counts[name, default: 0] } }
}
