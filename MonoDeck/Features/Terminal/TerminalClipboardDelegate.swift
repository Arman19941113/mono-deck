import Foundation
import SwiftTerm

// SwiftTerm's local view is its own delegate and its OSC 52 read method is not open.
@MainActor final class TerminalClipboardDelegate: TerminalViewDelegate {
  private weak var upstream: (any TerminalViewDelegate)?

  init(forwarding upstream: any TerminalViewDelegate) {
    self.upstream = upstream
  }

  func clipboardRead(source: TerminalView) -> Data? { nil }

  func clipboardCopy(source: TerminalView, content: Data) {
    upstream?.clipboardCopy(source: source, content: content)
  }

  func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
    upstream?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
  }

  func setTerminalTitle(source: TerminalView, title: String) {
    upstream?.setTerminalTitle(source: source, title: title)
  }

  func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
    upstream?.hostCurrentDirectoryUpdate(source: source, directory: directory)
  }

  func send(source: TerminalView, data: ArraySlice<UInt8>) {
    upstream?.send(source: source, data: data)
  }

  func scrolled(source: TerminalView, position: Double) {
    upstream?.scrolled(source: source, position: position)
  }

  func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
    upstream?.requestOpenLink(source: source, request: request)
  }

  func bell(source: TerminalView, style: BellStyle) {
    upstream?.bell(source: source, style: style)
  }

  func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
    upstream?.rangeChanged(source: source, startY: startY, endY: endY)
  }
}
