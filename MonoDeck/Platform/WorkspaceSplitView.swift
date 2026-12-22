import AppKit
import SwiftUI

struct WorkspaceSplitView<Sidebar: View, Detail: View>: NSViewRepresentable {
  var sidebar: Sidebar
  var detail: Detail
  let defaults: UserDefaults

  func makeNSView(context: Context) -> MonoDeckSplitView {
    let split = MonoDeckSplitView()
    split.isVertical = true
    split.defaults = defaults
    split.dividerStyle = .thin
    let coordinator = context.coordinator
    // NSSplitView owns the pane frames; hosting-view intrinsic constraints must not reset them.
    coordinator.sidebar.sizingOptions = []
    coordinator.detail.sizingOptions = []
    split.addArrangedSubview(coordinator.sidebar.view)
    split.addArrangedSubview(coordinator.detail.view)
    // NSSplitView forwards sidebar action queries to its delegate; it must not delegate to itself.
    split.delegate = coordinator
    return split
  }

  func updateNSView(_ split: MonoDeckSplitView, context: Context) {
    context.coordinator.sidebar.rootView = sidebar
    context.coordinator.detail.rootView = detail
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(sidebar: sidebar, detail: detail)
  }

  final class Coordinator: NSObject, NSSplitViewDelegate {
    let sidebar: NSHostingController<Sidebar>
    let detail: NSHostingController<Detail>

    init(sidebar: Sidebar, detail: Detail) {
      self.sidebar = NSHostingController(rootView: sidebar)
      self.detail = NSHostingController(rootView: detail)
    }

    func splitView(
      _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
      ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
      MonoDeckSplitView.sidebarWidths(in: splitView).lowerBound
    }

    func splitView(
      _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
      ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
      MonoDeckSplitView.sidebarWidths(in: splitView).upperBound
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
      guard notification.userInfo?["NSSplitViewUserResizeKey"] as? Bool == true else { return }
      (notification.object as? MonoDeckSplitView)?.rememberDividerPosition()
    }
  }
}

final class MonoDeckSplitView: NSSplitView {
  private static let minimumSidebarWidth: CGFloat = 240
  private static let maximumSidebarWidth: CGFloat = 480
  private static let minimumDetailWidth: CGFloat = 480

  static func sidebarWidths(in splitView: NSSplitView) -> ClosedRange<CGFloat> {
    let available = max(0, splitView.bounds.width - splitView.dividerThickness)
    let minimum = min(minimumSidebarWidth, available)
    let maximum = min(maximumSidebarWidth, available - minimumDetailWidth)
    return minimum...max(minimum, maximum)
  }

  var defaults: UserDefaults?
  private var positioned = false
  private var resizing = false
  private var pendingSidebarWidth: Double?

  override var dividerThickness: CGFloat { DesignStyle.workspaceDividerThickness }

  override func drawDivider(in rect: NSRect) {
    NSColor(DesignStyle.cardBorder).setFill()
    backingAlignedRect(rect, options: .alignAllEdgesNearest).fill()
  }

  override func mouseDown(with event: NSEvent) {
    // NSSplitView tracks the divider until mouse-up; persist once after tracking finishes.
    defer { saveDividerPosition() }
    super.mouseDown(with: event)
  }

  override func resizeSubviews(withOldSize oldSize: NSSize) {
    guard arrangedSubviews.count == 2, bounds.width > 0, bounds.height > 0 else { return }
    let preferred =
      !positioned || oldSize.width <= 0
      ? defaults?.object(forKey: "sidebarWidth") as? CGFloat
        ?? (bounds.width < 1100 ? Self.minimumSidebarWidth : 338)
      : arrangedSubviews[0].frame.width + (bounds.width - oldSize.width) * 98 / 300
    let available = max(0, bounds.width - dividerThickness)
    let widths = Self.sidebarWidths(in: self)
    let sidebarWidth = min(widths.upperBound, max(widths.lowerBound, preferred))
    resizing = true
    arrangedSubviews[0].frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
    arrangedSubviews[1].frame = NSRect(
      x: sidebarWidth + dividerThickness, y: 0, width: available - sidebarWidth,
      height: bounds.height)
    positioned = true
    resizing = false
  }

  func rememberDividerPosition() {
    guard positioned, !resizing, arrangedSubviews.count == 2 else { return }
    pendingSidebarWidth = Double(arrangedSubviews[0].frame.width)
  }

  func saveDividerPosition() {
    guard let pending = pendingSidebarWidth else { return }
    pendingSidebarWidth = nil
    if defaults?.object(forKey: "sidebarWidth") as? Double != pending {
      defaults?.set(pending, forKey: "sidebarWidth")
    }
  }
}
