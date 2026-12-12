import Darwin
import Foundation

final class ProcessExitMonitor {
  private let queue: Int32

  init(_ pid: Int32) throws {
    queue = kqueue()
    guard queue >= 0 else {
      throw MonoDeckError("update-helper-failed", .couldNotMonitorApplicationExit)
    }
    var event = kevent(
      ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
      fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
    guard kevent(queue, &event, 1, nil, 0, nil) == 0 else {
      close(queue)
      throw MonoDeckError("update-helper-failed", .couldNotMonitorRunningApplication)
    }
  }

  deinit { close(queue) }

  static func requireExitApproval(in directory: URL) throws {
    try Data().write(to: directory.appending(path: "exit-approval-required"), options: .atomic)
  }

  static func approveExit(in directory: URL) throws {
    try Data().write(to: directory.appending(path: "exit-approved"), options: .atomic)
  }

  func waitForExit(
    in directory: URL, untilCancelledAt cancellation: URL, timeout: TimeInterval,
    timeoutError: MonoDeckError
  ) async throws {
    let clock = ContinuousClock()
    let approval = directory.appending(path: "exit-approved")
    var deadline: ContinuousClock.Instant? =
      PathSafety.exists(directory.appending(path: "exit-approval-required"))
      ? nil : clock.now + .seconds(timeout)
    while true {
      try Task.checkCancellation()
      guard PathSafety.exists(directory), !PathSafety.exists(cancellation) else {
        throw CancellationError()
      }
      if deadline == nil, PathSafety.exists(approval) { deadline = clock.now + .seconds(timeout) }
      if try exited() {
        // Approval can arrive between the first marker read and the process exit event.
        guard PathSafety.exists(directory), !PathSafety.exists(cancellation),
          deadline != nil || PathSafety.exists(approval)
        else { throw CancellationError() }
        return
      }
      if let deadline, clock.now >= deadline { throw timeoutError }
      try await clock.sleep(for: .milliseconds(100))
    }
  }

  func exited() throws -> Bool {
    var event = kevent()
    var timeout = timespec(tv_sec: 0, tv_nsec: 0)
    let count = kevent(queue, nil, 0, &event, 1, &timeout)
    if count < 0, errno != EINTR {
      throw MonoDeckError("update-helper-failed", .couldNotWaitForApplicationExit)
    }
    return count == 1
  }
}
