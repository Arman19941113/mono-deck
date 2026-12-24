import Foundation

@MainActor
enum TerminalLayout {
  typealias Session = TerminalModel.Session

  case pane(Session)
  indirect case split(Divider, TerminalLayout, TerminalLayout)

  enum Direction { case right, down }

  final class Divider {
    let direction: Direction
    var fraction = 0.5

    init(_ direction: Direction) { self.direction = direction }
  }

  var sessions: [Session] {
    switch self {
    case .pane(let session): [session]
    case .split(_, let first, let second): first.sessions + second.sessions
    }
  }

  var focused: Session {
    switch self {
    case .pane(let session): return session
    case .split(_, let first, let second):
      let a = first.focused
      let b = second.focused
      return a.lastFocus > b.lastFocus ? a : b
    }
  }

  func replacing(_ target: Session, with replacement: TerminalLayout?) -> TerminalLayout? {
    switch self {
    case .pane(let session):
      return session === target ? replacement : self
    case .split(let divider, let first, let second):
      guard let left = first.replacing(target, with: replacement) else { return second }
      guard let right = second.replacing(target, with: replacement) else { return first }
      return .split(divider, left, right)
    }
  }
}
