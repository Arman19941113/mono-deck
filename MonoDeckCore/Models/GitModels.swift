import Foundation

struct OriginBranch: Hashable, Sendable {
  let name: String
  var ref: String { "refs/heads/" + name }
  var trackingName: String { "origin/" + name }
  var trackingRef: String { "refs/remotes/" + trackingName }
}

public enum GitChangeVisibility: Sendable {
  case all, application
}

public struct GitWorkingState: Sendable, Equatable {
  public let changes: [FileChange]
  public let headOID: String?
  public let branch: String?
  public var head: String { branch ?? detachedHead(at: headOID ?? "").label }
}

public struct FileChange: Codable, Identifiable, Sendable, Equatable {
  public var path: String
  public var originalPath: String?
  public var index: String
  public var workingTree: String
  public init(path: String, originalPath: String? = nil, index: String, workingTree: String) {
    self.path = path
    self.originalPath = originalPath
    self.index = index
    self.workingTree = workingTree
  }
  public var id: String { path }
  public var conflict: Bool {
    index == "U" || workingTree == "U" || ["AA", "DD"].contains(index + workingTree)
  }
  public static func label(_ status: String) -> String {
    switch status {
    case "A", "C": "Added"
    case "R": "Moved"
    case "M", "T": "Modified"
    case "D": "Deleted"
    case "?": "Untracked"
    case "U": "Conflict"
    case " ", ".": "—"
    default: "Unknown (\(status))"
    }
  }
}
public struct GitCommit: Codable, Identifiable, Sendable, Equatable {
  public var id: String
  public var subject: String
  public var author: String
  public var date: String
  public init(id: String, subject: String, author: String, date: String) {
    self.id = id
    self.subject = subject
    self.author = author
    self.date = date
  }
}
public struct GitSummary: Sendable, Equatable {
  public var head: String
  public var headOID: String
  public var hasRemotes = true
  public var base: String?
  public var baseOID: String?
  public var baseError: String?
  public var baseMessage: UserMessage? = nil
  public var remoteOID: String?
  public var remoteMessage: UserMessage?
  public init(
    head: String, headOID: String, hasRemotes: Bool = true, base: String? = nil,
    baseOID: String? = nil, baseError: String? = nil, remoteOID: String? = nil
  ) {
    self.head = head
    self.headOID = headOID
    self.hasRemotes = hasRemotes
    self.base = base
    self.baseOID = baseOID
    self.baseError = baseError
    self.remoteOID = remoteOID
  }

  // The update source is known even before its remote-tracking ref exists locally.
  public var remote: String? { currentOriginBranch?.trackingName }
  var currentOriginBranch: OriginBranch? {
    detachedHeadShortOID == nil ? OriginBranch(name: head) : nil
  }

  // Cached summaries store the same HEAD label as CLI inspection.
  public var detachedHeadShortOID: String? {
    let detached = detachedHead(at: headOID)
    return head == detached.label ? detached.shortOID : nil
  }
}

private func detachedHead(at oid: String) -> (label: String, shortOID: String) {
  let shortOID = String(oid.prefix(8))
  return ("Detached at \(shortOID)", shortOID)
}

public struct ResourceState: Sendable, Equatable {
  public var resource: Resource
  public var available: Bool
  public var dirty: Bool?
  public var reason: String?
  public var reasonMessage: UserMessage?
  public init(
    resource: Resource, available: Bool, dirty: Bool? = nil, reason: String? = nil,
    reasonMessage: UserMessage? = nil
  ) {
    self.resource = resource
    self.available = available
    self.dirty = dirty
    self.reason = reason
    self.reasonMessage = reasonMessage
  }
}
