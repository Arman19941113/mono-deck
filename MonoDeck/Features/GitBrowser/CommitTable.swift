import AppKit
import MonoDeckCore
import SwiftUI

// Reuse the four selectable text fields instead of creating them as each row enters the viewport.
struct CommitTable: NSViewRepresentable {
  let content: GitBrowserPresentation.Commits
  let position: Position

  @MainActor final class Position {
    var originY: CGFloat?
    var anchor: (id: String, offset: CGFloat)?
  }

  func makeNSView(context: Context) -> ScrollView {
    ScrollView(content: content, position: position)
  }

  func updateNSView(_ view: ScrollView, context: Context) { view.update(content) }

  static func dismantleNSView(_ view: ScrollView, coordinator: ()) {
    view.savePosition()
  }

  final class ScrollView: NSScrollView, NSTableViewDelegate, NSTableViewDataSource {
    private let table = NSTableView()
    private let position: Position
    private var content: GitBrowserPresentation.Commits
    private var needsPositionRestore = true

    init(content: GitBrowserPresentation.Commits, position: Position) {
      self.content = content
      self.position = position
      super.init(frame: .zero)
      drawsBackground = false
      hasVerticalScroller = true
      autohidesScrollers = true
      automaticallyAdjustsContentInsets = false
      contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
      table.style = .plain
      table.headerView = nil
      table.backgroundColor = .clear
      table.rowHeight = DesignStyle.workspaceRowHeight
      table.intercellSpacing = .zero
      table.selectionHighlightStyle = .none
      table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
      table.addTableColumn(NSTableColumn(identifier: Cell.reuseID))
      table.delegate = self
      table.dataSource = self
      documentView = table
    }

    required init?(coder: NSCoder) { nil }

    func update(_ content: GitBrowserPresentation.Commits) {
      guard self.content != content else { return }
      savePosition()
      self.content = content
      table.reloadData()
      needsPositionRestore = true
      needsLayout = true
    }

    func savePosition() {
      guard !needsPositionRestore else { return }
      let origin = contentView.bounds.origin
      position.originY = origin.y
      let row = table.row(at: origin)
      if content.rows.indices.contains(row) {
        position.anchor = (content.rows[row].id, origin.y - table.rect(ofRow: row).minY)
      } else {
        position.anchor = nil
      }
    }

    override func layout() {
      super.layout()
      guard needsPositionRestore, contentView.bounds.height > 0 else { return }
      needsPositionRestore = false
      // Rewritten history can remove the anchor. Keep the previous offset in that case.
      var y = position.originY ?? -contentInsets.top
      if let anchor = position.anchor,
        let row = content.rows.firstIndex(where: { $0.id == anchor.id })
      {
        y = table.rect(ofRow: row).minY + anchor.offset
      }
      table.scroll(NSPoint(x: 0, y: y))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { content.rows.count }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int)
      -> NSView?
    {
      let cell = tableView.makeView(withIdentifier: Cell.reuseID, owner: nil) as? Cell ?? Cell()
      cell.update(content, index: row)
      return cell
    }
  }

  private final class Cell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("Commit")
    private let subject = NSTextField(labelWithString: "")
    private let author = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let hashLabel = NSTextField(labelWithString: "")
    private var authorWidth: CGFloat = 0
    private var dateWidth: CGFloat = 0
    private var hashWidth: CGFloat = 0
    private var lane = Path()
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
      super.init(frame: frame)
      identifier = Self.reuseID
      for label in [subject, author, date, hashLabel] {
        label.isSelectable = true
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        label.font = .systemFont(ofSize: 12)
        label.textColor = NSColor(DesignStyle.secondary)
        addSubview(label)
      }
      subject.font = .systemFont(ofSize: 13)
      subject.textColor = .labelColor
      hashLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      hashLabel.alignment = .right
    }

    required init?(coder: NSCoder) { nil }

    func update(_ content: GitBrowserPresentation.Commits, index: Int) {
      let row = content.rows[index]
      let commit = row.commit
      lane =
        CommitLaneView(
          index: index, count: content.rows.count, rowHeight: DesignStyle.workspaceRowHeight
        ).path
      authorWidth = content.authorWidth
      dateWidth = content.dateWidth
      hashWidth = content.hashWidth
      subject.stringValue = commit.subject
      subject.toolTip = commit.subject
      author.stringValue = commit.author
      author.toolTip = commit.author
      date.stringValue = row.date
      date.toolTip = commit.date
      hashLabel.stringValue = String(commit.id.prefix(7))
      hashLabel.toolTip = commit.id
      needsLayout = true
      needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
      guard let context = NSGraphicsContext.current?.cgContext else { return }
      context.saveGState()
      context.translateBy(x: 4, y: 0)
      NSColor(DesignStyle.commitIndicator).setFill()
      context.addPath(lane.cgPath)
      context.fillPath()
      context.restoreGState()
    }

    override func layout() {
      super.layout()
      let spacing = min(36, max(8, 12 + (bounds.width - 640) / 20))
      var right = bounds.width - 12
      func place(_ label: NSTextField, _ width: CGFloat) {
        let height = label.intrinsicContentSize.height
        // NSTextField adds two points of padding on each side.
        label.frame = NSRect(
          x: right - width - 2, y: floor((bounds.height - height) / 2),
          width: width + 4, height: height)
        right -= width + spacing
      }
      place(hashLabel, hashWidth)
      place(date, dateWidth)
      place(author, min(authorWidth, bounds.width * 0.18))
      place(subject, max(0, right - 29))
    }
  }
}
