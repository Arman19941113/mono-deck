import Foundation

enum ToolBarLayout {
  static let labelFontSize: CGFloat = 14
  static let labelSpacing: CGFloat = 6
  static let menuButtonWidth: CGFloat = 26
  static let spacing: CGFloat = 8

  static func buttonWidth(count: Int, availableWidth: CGFloat) -> CGFloat {
    let gaps = CGFloat(count - 1) * spacing
    return min(220, max(0, availableWidth - gaps) / CGFloat(count))
  }
}
