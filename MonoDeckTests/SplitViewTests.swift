import AppKit
import Testing

@testable import MonoDeck

@MainActor struct SplitViewTests {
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

  private func makeSplit(defaults: UserDefaults) -> MonoDeckSplitView {
    let split = MonoDeckSplitView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 600))
    split.isVertical = true
    split.defaults = defaults
    split.addArrangedSubview(NSView())
    split.addArrangedSubview(NSView())
    split.resizeSubviews(withOldSize: .zero)
    return split
  }
}
