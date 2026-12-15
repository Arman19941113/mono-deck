import AppKit
import Carbon
import Observation

@MainActor @Observable
final class GlobalShortcutModel {
  private let preferences: AppPreferences
  private let registration = GlobalShortcutRegistration()
  private var action: (@MainActor () -> Void)?
  private(set) var isRecording = false
  var error: String?
  var shortcut: GlobalShortcut? { preferences.globalShortcut }
  var shortcutLabel: String? {
    shortcut?.displayValue.replacingOccurrences(of: "Space", with: text.string(.uiSpace))
  }

  var text: InterfaceText { preferences.text }

  init(preferences: AppPreferences) {
    self.preferences = preferences
  }

  func start(action: @escaping @MainActor () -> Void) {
    guard self.action == nil else { return }
    self.action = action
    restoreShortcut()
  }

  func stop() {
    action = nil
    isRecording = false
    registration.unregister()
  }

  func beginRecording() {
    guard !isRecording else { return }
    error = nil
    isRecording = true
    registration.unregister()
  }

  func record(_ event: NSEvent) {
    guard isRecording, event.type == .keyDown else { return }
    if event.keyCode == kVK_Escape {
      cancelRecording()
      return
    }
    guard !event.isARepeat else { return }
    let shortcut = GlobalShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags)
    guard shortcut.isValid else {
      NSSound.beep()
      return
    }
    do {
      try register(shortcut)
      preferences.globalShortcut = shortcut
      isRecording = false
      error = nil
    } catch { reportRegistrationError() }
  }

  func cancelRecording() {
    guard isRecording else { return }
    isRecording = false
    restoreShortcut()
  }

  func clear() {
    registration.unregister()
    preferences.globalShortcut = nil
    isRecording = false
    error = nil
  }

  private func restoreShortcut() {
    guard action != nil, let shortcut else { return }
    do { try register(shortcut) } catch { reportRegistrationError() }
  }

  private func register(_ shortcut: GlobalShortcut) throws {
    try registration.register(shortcut) { [weak self] in
      guard let self, !self.isRecording else { return }
      self.action?()
    }
  }

  private func reportRegistrationError() {
    error = text.string(.uiShortcutIsUnavailableChooseDifferentCombination)
  }
}
