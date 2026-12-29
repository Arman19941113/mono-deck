import SwiftUI

struct CommitLaneView: View {
  let index: Int
  let count: Int
  let rowHeight: CGFloat

  private let width: CGFloat = 24

  var body: some View {
    path.fill(DesignStyle.commitIndicator)
      .frame(width: width, height: rowHeight)
      .accessibilityHidden(true)
  }

  var path: Path {
    let diameter: CGFloat = 4.6
    let lineWidth: CGFloat = 1.4
    let midX = width / 2
    let midY = rowHeight / 2
    // Draw both shapes in one path so pixel rounding can't shift the line off center.
    return Path { path in
      path.addEllipse(
        in: CGRect(
          x: midX - diameter / 2, y: midY - diameter / 2, width: diameter, height: diameter))
      if count > 1 {
        let top = index == 0 ? midY : 0
        let bottom = index == count - 1 ? midY : rowHeight
        path.addRect(
          CGRect(x: midX - lineWidth / 2, y: top, width: lineWidth, height: bottom - top))
      }
    }
  }
}
