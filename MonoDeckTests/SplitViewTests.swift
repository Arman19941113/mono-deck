import AppKit
import SwiftUI
import Testing

@testable import MonoDeck

@MainActor struct SplitViewTests {
  @Test func dividerRemainsAdjustableAtMinimumWindowSize() {
    let split = makeSplit(size: MainWindowPlacement.minimumSize)
    let coordinator = WorkspaceSplitView<EmptyView, EmptyView>.Coordinator(
      sidebar: EmptyView(), detail: EmptyView())
    withExtendedLifetime(coordinator) {
      split.delegate = coordinator
      split.setPosition(300, ofDividerAt: 0)
      #expect(split.arrangedSubviews[0].frame.width == 300)
      split.resizeSubviews(withOldSize: split.bounds.size)
      #expect(split.arrangedSubviews[0].frame.width == 300)

      split.setPosition(480, ofDividerAt: 0)
      #expect(split.arrangedSubviews[1].frame.width == 480)
      split.setPosition(100, ofDividerAt: 0)
      #expect(split.arrangedSubviews[0].frame.width == 240)
    }
  }

  @Test func sidebarDragSavesOnlyTheFinalWidthAndRestoresIt() throws {
    let suite = "MonoDeckTests.SplitView.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { TestEnvironment.removePreferences(named: suite) }
    defaults.set(300.0, forKey: "sidebarWidth")
    let split = makeSplit(defaults: defaults)
    #expect(split.arrangedSubviews[0].frame.width == 300)

    for width in [320.0, 400.0] {
      split.setPosition(width, ofDividerAt: 0)
      split.rememberDividerPosition()
      split.resizeSubviews(withOldSize: split.bounds.size)
      #expect(abs(split.arrangedSubviews[0].frame.width - width) < 0.001)
      #expect(defaults.double(forKey: "sidebarWidth") == 300)
    }
    split.saveDividerPosition()
    #expect(defaults.double(forKey: "sidebarWidth") == 400)
    #expect(makeSplit(defaults: defaults).arrangedSubviews[0].frame.width == 400)
  }

  private func makeSplit(
    defaults: UserDefaults? = nil, size: NSSize = NSSize(width: 1_200, height: 600)
  ) -> MonoDeckSplitView {
    let split = MonoDeckSplitView(frame: NSRect(origin: .zero, size: size))
    split.isVertical = true
    split.defaults = defaults
    split.addArrangedSubview(NSView())
    split.addArrangedSubview(NSView())
    split.resizeSubviews(withOldSize: .zero)
    return split
  }
}
