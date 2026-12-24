import AppKit
import SwiftUI

struct TerminalProcessView: NSViewRepresentable {
  let session: TerminalModel.Session
  let text: InterfaceText
  let isFocused: Bool
  let hasSplit: Bool
  let enabled: Bool
  let split: (TerminalLayout.Direction) -> Void
  let close: () -> Void

  func makeNSView(context: Context) -> HostView { HostView() }

  func updateNSView(_ host: HostView, context: Context) {
    let gainedFocus = isFocused && host.pane?.isFocused == false
    host.pane = self
    // A retiring split can build offscreen hosts after its successor has been created.
    if host.window != nil { host.attach(session.process) }
    if gainedFocus { host.focusAfterUpdate() }
  }

  static func dismantleNSView(_ host: HostView, coordinator: ()) { host.detach() }

  final class HostView: NSView {
    var pane: TerminalProcessView?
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
      if window != nil, let pane { attach(pane.session.process) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard event.type == .keyDown, let process, let window,
        window.firstResponder === process.view
      else { return super.performKeyEquivalent(with: event) }
      let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
      switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
      case ("k", .command): process.clearOutput()
      case ("d", .command), ("d", [.command, .shift]):
        if !event.isARepeat { split(modifiers.contains(.shift) ? .down : .right) }
      case ("w", .command) where pane?.hasSplit == true:
        if !event.isARepeat { closePane() }
      default: return super.performKeyEquivalent(with: event)
      }
      return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
      guard let pane else { return nil }
      let menu = NSMenu()
      menu.autoenablesItems = false
      let right = menu.addItem(
        withTitle: pane.text.string(.terminalSplitRight),
        action: #selector(splitRight), keyEquivalent: "d")
      right.target = self
      right.isEnabled = canSplit(.right)
      let down = menu.addItem(
        withTitle: pane.text.string(.terminalSplitDown),
        action: #selector(splitDown), keyEquivalent: "d")
      down.keyEquivalentModifierMask = [.command, .shift]
      down.target = self
      down.isEnabled = canSplit(.down)
      menu.addItem(.separator())
      let close = menu.addItem(
        withTitle: pane.text.string(.terminalClosePane),
        action: #selector(closePane), keyEquivalent: pane.hasSplit ? "w" : "")
      close.target = self
      close.isEnabled = pane.enabled
      return menu
    }

    @objc private func splitRight() { split(.right) }
    @objc private func splitDown() { split(.down) }

    private func canSplit(_ direction: TerminalLayout.Direction) -> Bool {
      guard let pane, pane.enabled, pane.session.isRunning else { return false }
      let size = TerminalLayout.minimumPaneSize
      let required = direction.minimumSize(size, size)
      return bounds.width >= required.width && bounds.height >= required.height
    }

    private func split(_ direction: TerminalLayout.Direction) {
      guard canSplit(direction) else { return }
      pane?.split(direction)
    }

    @objc private func closePane() {
      guard let pane, pane.enabled else { return }
      pane.close()
    }

    private func fitTerminal() {
      // SwiftUI can briefly lay the host out at zero size during a tab change.
      guard bounds.width > 24, bounds.height > 24, let terminal = process?.view,
        terminal.superview === self, terminal.frame != bounds.insetBy(dx: 12, dy: 12)
      else { return }
      terminal.frame = bounds.insetBy(dx: 12, dy: 12)
    }

    func focusAfterUpdate() {
      guard window != nil, pane?.isFocused == true else { return }
      Task { @MainActor [weak self] in
        guard let self, let window, let pane, pane.isFocused, let process,
          process.view.superview === self, window.firstResponder !== process.view
        else { return }
        process.focus()
      }
    }
  }
}
