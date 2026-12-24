import AppKit
import SwiftUI

struct TerminalSplitView: NSViewRepresentable {
  let divider: TerminalLayout.Divider
  let first: AnyView
  let second: AnyView
  let firstMinimum: CGFloat
  let secondMinimum: CGFloat

  func makeNSView(context: Context) -> SplitView {
    let split = SplitView()
    split.isVertical = divider.direction == .right
    split.dividerStyle = .thin
    split.divider = divider
    split.delegate = context.coordinator
    for host in [context.coordinator.first, context.coordinator.second] {
      host.sizingOptions = []
      split.addArrangedSubview(host.view)
    }
    return split
  }

  func updateNSView(_ split: SplitView, context: Context) {
    split.firstMinimum = firstMinimum
    split.secondMinimum = secondMinimum
    context.coordinator.first.rootView = first
    context.coordinator.second.rootView = second
  }

  func makeCoordinator() -> Coordinator { Coordinator(first: first, second: second) }

  final class Coordinator: NSObject, NSSplitViewDelegate {
    let first: NSHostingController<AnyView>
    let second: NSHostingController<AnyView>

    init(first: AnyView, second: AnyView) {
      self.first = NSHostingController(rootView: first)
      self.second = NSHostingController(rootView: second)
    }

    func splitView(
      _ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
      ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
      (splitView as? SplitView)?.constrain(proposedPosition) ?? proposedPosition
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
      guard notification.userInfo?["NSSplitViewUserResizeKey"] as? Bool == true,
        let split = notification.object as? SplitView, let first = split.arrangedSubviews.first,
        split.available > 0
      else { return }
      split.divider?.fraction =
        (split.isVertical ? first.frame.width : first.frame.height) / split.available
    }
  }

  final class SplitView: NSSplitView {
    var divider: TerminalLayout.Divider?
    var firstMinimum: CGFloat = 0
    var secondMinimum: CGFloat = 0
    var available: CGFloat {
      max(0, (isVertical ? bounds.width : bounds.height) - dividerThickness)
    }

    override var isFlipped: Bool { true }
    override var dividerThickness: CGFloat { DesignStyle.workspaceDividerThickness }

    override func drawDivider(in rect: NSRect) {
      NSColor(DesignStyle.cardBorder).setFill()
      backingAlignedRect(rect, options: .alignAllEdgesNearest).fill()
    }

    func constrain(_ proposed: CGFloat) -> CGFloat {
      // A later window resize can leave less space than the nested panes require.
      if available < firstMinimum + secondMinimum {
        return available * firstMinimum / (firstMinimum + secondMinimum)
      }
      return min(max(proposed, firstMinimum), available - secondMinimum)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
      guard let divider, arrangedSubviews.count == 2, available > 0 else { return }
      let position = constrain((available * divider.fraction).rounded())
      let edge: CGRectEdge = isVertical ? .minXEdge : .minYEdge
      let (first, rest) = bounds.divided(atDistance: position, from: edge)
      arrangedSubviews[0].frame = first
      arrangedSubviews[1].frame = rest.divided(atDistance: dividerThickness, from: edge).remainder
    }
  }
}

extension TerminalLayout {
  static let minimumPaneSize = CGSize(width: 180, height: 100)

  var minimumSize: CGSize {
    switch self {
    case .pane: Self.minimumPaneSize
    case .split(let divider, let first, let second):
      divider.direction.minimumSize(first.minimumSize, second.minimumSize)
    }
  }
}

extension TerminalLayout.Direction {
  func minimumSize(_ a: CGSize, _ b: CGSize) -> CGSize {
    let thickness = DesignStyle.workspaceDividerThickness
    return switch self {
    case .right: CGSize(width: a.width + b.width + thickness, height: max(a.height, b.height))
    case .down: CGSize(width: max(a.width, b.width), height: a.height + b.height + thickness)
    }
  }
}
