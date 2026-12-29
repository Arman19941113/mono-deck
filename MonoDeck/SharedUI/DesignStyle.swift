import AppKit
import SwiftUI

enum DesignStyle {
  static let sheetWidth: CGFloat = 460
  static let workspaceDividerThickness: CGFloat = 1
  static let workspaceRowHeight: CGFloat = 24
  static let sidebarStatusWidth: CGFloat = 24
  static let workspaceIndent: CGFloat = 14
  static let workspaceCornerRadius: CGFloat = 6
  static let windowTitle = Font.system(size: 17, weight: .semibold)
  static let welcomeTitle = Font.system(size: 19, weight: .semibold)
  static let background = adaptive(light: 0xffffff, dark: 0x202020)
  static let sidebar = adaptive(light: 0xf9f9f9, dark: 0x252525)
  static let sidebarHover = adaptive(light: 0xeeeeef, dark: 0x343436)
  static let sidebarSelection = adaptive(light: 0xdce9fa, dark: 0x294966)
  static let sidebarHeader = adaptive(light: 0x6c6c70, dark: 0xa5a5aa)
  static let border = adaptive(light: 0xe8e8ed, dark: 0x48484a)
  static let cardBorder = adaptive(light: 0xe3e3e3, dark: 0x48484a)
  static let field = adaptive(light: 0xf5f5f5, dark: 0x303030)
  static let secondary = adaptive(light: 0x7c7c80, dark: 0xa5a5aa)
  static let workspaceLabel = adaptive(light: 0x363638, dark: 0xdcdce0)
  static let gitSecondary = adaptive(light: 0x6c6c70, dark: 0xa5a5aa)
  static let gitActionHover = adaptive(light: 0x3676ad, dark: 0x80b3df)
  static let terminalActivity = adaptive(light: 0x68b77f, dark: 0x609e75)
  static let commitIndicator = adaptive(light: 0xd68b45, dark: 0xed9d59)
  static let branchBehind = adaptive(light: 0x925628, dark: 0xffb680)
  static let branchBehindTint = adaptive(light: 0xd9873d, dark: 0xff8e48)
  static let buttonHover = LinearGradient(
    colors: [
      Color(.sRGB, red: 225.0 / 255, green: 227.0 / 255, blue: 229.0 / 255, opacity: 1),
      Color(.sRGB, red: 241.0 / 255, green: 242.0 / 255, blue: 242.0 / 255, opacity: 1),
    ], startPoint: .top, endPoint: .bottom)

  private static func adaptive(light: UInt32, dark: UInt32) -> Color {
    Color(
      nsColor: NSColor(name: nil) { appearance in
        let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(
          srgbRed: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
          blue: Double(value & 255) / 255, alpha: 1)
      })
  }
}

extension View {
  func detailCard() -> some View {
    let shape = RoundedRectangle(cornerRadius: DesignStyle.workspaceCornerRadius)
    return clipShape(shape)
      .background(DesignStyle.background, in: shape)
  }

  func formPlate() -> some View {
    background(DesignStyle.field, in: RoundedRectangle(cornerRadius: 10))
      .overlay(
        RoundedRectangle(cornerRadius: 10).strokeBorder(DesignStyle.cardBorder, lineWidth: 0.5))
  }
}

struct DesignIcon: View {
  let name: String
  var size: CGFloat = 16
  var body: some View {
    Image("DesignIcons/\(name)").resizable().scaledToFit()
      .frame(width: size, height: size).accessibilityHidden(true)
  }
}

struct SidebarButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.foregroundStyle(.primary).opacity(enabled ? 1 : 0.4)
  }
}

struct SidebarRowBackground: ViewModifier {
  let selected: Bool
  let hovered: Bool

  func body(content: Content) -> some View {
    let background =
      selected ? DesignStyle.sidebarSelection : (hovered ? DesignStyle.sidebarHover : .clear)
    content
      .background {
        RoundedRectangle(cornerRadius: 4).fill(background)
          .animation(nil, value: background)
      }
  }
}

struct ButtonHoverBackground<Background: Shape>: ViewModifier {
  let shape: Background
  var foreground: Color = .primary
  var hoverForeground: Color = .black
  @Environment(\.isEnabled) private var enabled
  @State var hovered = false

  func body(content: Content) -> some View {
    let highlighted = enabled && hovered
    content
      .foregroundStyle(highlighted ? hoverForeground : foreground)
      .background(DesignStyle.buttonHover.opacity(highlighted ? 1 : 0), in: shape)
      .onHover { hovered = $0 }
  }
}

struct HoverPlainButtonStyle<Background: Shape>: ButtonStyle {
  let shape: Background
  var foreground: Color = .primary
  var hoverForeground: Color = .black
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .modifier(
        ButtonHoverBackground(
          shape: shape, foreground: foreground, hoverForeground: hoverForeground)
      )
      .opacity(enabled ? 1 : 0.4)
  }
}
