import SwiftUI

struct ToolBarView: View {
  var tools: [ExternalTool]
  var preferredToolIDs: [String: String]
  var text: InterfaceText
  var open: (ExternalTool) -> Void
  var workspaceHome = false

  private var toolGroups: [(selected: ExternalTool, choices: [ExternalTool])] {
    let categories = ["Agent", "Editor", "Git GUI"] + (workspaceHome ? [] : ["Terminal"])
    return categories.compactMap { category in
      let choices = tools.filter { $0.category == category }
      guard let first = choices.first else { return nil }
      let selected = choices.first { $0.id == preferredToolIDs[category] } ?? first
      return (selected, choices)
    }
  }

  var body: some View {
    let groups = toolGroups
    if !groups.isEmpty {
      HStack(spacing: workspaceHome ? 12 : ToolBarLayout.spacing) {
        ForEach(groups, id: \.selected.id) { group in
          button(tool: group.selected, choices: group.choices)
        }
      }
    }
  }

  private func button(tool: ExternalTool, choices: [ExternalTool]) -> some View {
    let compact = !workspaceHome
    let width = compact ? nil : ToolBarLayout.workspaceButtonWidth
    let dividerWidth: CGFloat = 1
    let minimumLabelWidth =
      (width ?? ToolBarLayout.minimumButtonWidth) - ToolBarLayout.menuButtonWidth - dividerWidth
    let height: CGFloat = compact ? 28 : 32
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
        .frame(minWidth: minimumLabelWidth, minHeight: height, alignment: .leading).contentShape(
          Rectangle())
      }.buttonStyle(HoverPlainButtonStyle(shape: Rectangle())).help(tool.name)
      Rectangle().fill(DesignStyle.border).frame(width: dividerWidth, height: height)
    }
    .padding(.trailing, ToolBarLayout.menuButtonWidth)
    .overlay {
      GeometryReader { geometry in
        ToolMenuButton(
          tools: choices, width: geometry.size.width,
          label: text.string(.uiChooseTool(text.statusText(tool.category))),
          open: open
        )
        .frame(width: ToolBarLayout.menuButtonWidth, height: height)
        .modifier(ButtonHoverBackground(shape: Rectangle()))
        .frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .toolBarButtonFrame(
      width: width, height: height, cornerRadius: DesignStyle.workspaceCornerRadius)
  }
}

extension View {
  func toolBarButtonFrame(width: CGFloat?, height: CGFloat = 36, cornerRadius: CGFloat = 10)
    -> some View
  {
    let shape = RoundedRectangle(cornerRadius: cornerRadius)
    return frame(width: width, height: height)
      .background(DesignStyle.background, in: shape)
      .clipShape(shape)
      .overlay(shape.strokeBorder(DesignStyle.border, lineWidth: 1))
  }
}
