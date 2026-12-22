import SwiftUI

struct ToolBarView: View {
  var tools: [ExternalTool]
  var preferredToolIDs: [String: String]
  var text: InterfaceText
  var open: (ExternalTool) -> Void
  var category: String?
  var availableWidth: CGFloat
  private var selectedTools: [ExternalTool] {
    (category.map { [$0] } ?? ["Git GUI", "Terminal", "Editor", "Agent"]).compactMap { category in
      let available = tools.filter { $0.category == category }
      return available.first { $0.id == preferredToolIDs[category] } ?? available.first
    }
  }

  var body: some View {
    let selectedTools = self.selectedTools
    if !selectedTools.isEmpty {
      let width = ToolBarLayout.buttonWidth(
        count: selectedTools.count, availableWidth: availableWidth)
      HStack(spacing: ToolBarLayout.spacing) {
        ForEach(selectedTools) { tool in
          button(tool: tool, width: width)
        }
      }
    }
  }

  private func button(tool: ExternalTool, width: CGFloat) -> some View {
    let compact = category == nil
    let height: CGFloat = compact ? 32 : 36
    let iconSize: CGFloat = compact ? 20 : 24
    let name = Text(tool.name).font(
      .system(size: compact ? 13 : ToolBarLayout.labelFontSize, weight: .medium))
    return HStack(spacing: 0) {
      Button {
        open(tool)
      } label: {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: ToolBarLayout.labelSpacing) {
            Image("ToolIcons/\(tool.icon)").resizable().scaledToFit()
              .frame(width: iconSize, height: iconSize).accessibilityHidden(true)
            name
          }
          name
        }
        .lineLimit(1).padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .leading).contentShape(
          Rectangle())
      }.buttonStyle(HoverPlainButtonStyle(shape: Rectangle())).help(tool.name)
      Rectangle().fill(DesignStyle.border).frame(width: 1, height: height)
      ToolMenuButton(
        tools: tools.filter { $0.category == tool.category }, width: width,
        label: text.string(.uiChooseTool(text.statusText(tool.category))),
        open: { open($0) }
      )
      .frame(width: ToolBarLayout.menuButtonWidth, height: height)
      .modifier(ButtonHoverBackground(shape: Rectangle()))
    }
    .toolBarButtonFrame(width: width, height: height)
  }
}

extension View {
  func toolBarButtonFrame(width: CGFloat, height: CGFloat = 36) -> some View {
    let shape = RoundedRectangle(cornerRadius: 10)
    return frame(width: width, height: height)
      .background(DesignStyle.background, in: shape)
      .clipShape(shape)
      .overlay(shape.strokeBorder(DesignStyle.border, lineWidth: 1))
  }
}
