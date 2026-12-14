import Foundation
import Observation

@MainActor @Observable
final class TerminalActivity {
  typealias Identity = TerminalSessionProcesses.Identity

  private(set) var isVisible = false
  @ObservationIgnored private var currentGroup: pid_t?
  @ObservationIgnored private var hasAttachedChildren = false
  @ObservationIgnored private var pendingDisplay: Task<Void, Never>?
  @ObservationIgnored private var groupWatcher: Task<Void, Never>?

  func refresh(
    shell: Identity, hasAttachedChildren: Bool, foreground: @escaping @MainActor () -> pid_t?
  ) {
    self.hasAttachedChildren = hasAttachedChildren
    update(foreground)
    guard groupWatcher == nil else { return }
    // fg and Ctrl-Z can transfer the terminal without a fork, exec or exit.
    groupWatcher = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled, let self else { return }
        guard let info = TerminalSessionProcesses.processInfo(shell.pid), Identity(info) == shell
        else {
          groupWatcher = nil
          return
        }
        if info.e_tpgid != UInt32(currentGroup ?? shell.pid) { update(foreground) }
        // An elevated job can resume with fg even when absent from the child snapshot.
        if !self.hasAttachedChildren, currentGroup == nil,
          !TerminalSessionProcesses.hasOtherProcesses(on: info.e_tdev, besides: shell.pid)
        {
          groupWatcher = nil
          return
        }
      }
    }
  }

  func clear() {
    groupWatcher?.cancel()
    groupWatcher = nil
    reset()
  }

  private func update(_ foreground: @escaping @MainActor () -> pid_t?) {
    let group = foreground()
    guard group != currentGroup else { return }
    reset()
    guard let group else { return }
    currentGroup = group
    pendingDisplay = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled, let self else { return }
      pendingDisplay = nil
      update(foreground)
      if currentGroup == group { isVisible = true }
    }
  }

  private func reset() {
    pendingDisplay?.cancel()
    pendingDisplay = nil
    currentGroup = nil
    if isVisible { isVisible = false }
  }
}
