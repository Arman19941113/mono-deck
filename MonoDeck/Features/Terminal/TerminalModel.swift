import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class TerminalModel {
  enum StartError: Error {
    case directoryUnavailable
    case endingPreviousSession
  }

  @MainActor @Observable
  final class Session: Identifiable {
    let id = UUID()
    var resource: Resource { key.resource }
    let directory: URL
    let process: any TerminalProcess
    fileprivate let key: Key
    fileprivate let directoryIdentity: DirectoryIdentity
    fileprivate(set) var exit: TerminalProcessExit?
    fileprivate var stopTask: Task<Void, Error>?

    var isEnding: Bool { stopTask != nil }
    var isRunning: Bool { !isEnding && process.shellIsRunning }
    fileprivate var isActive: Bool { exit == nil || isEnding || process.needsCleanup }

    fileprivate init(
      key: Key, directory: URL, directoryIdentity: DirectoryIdentity, process: any TerminalProcess
    ) {
      self.key = key
      self.directory = directory
      self.directoryIdentity = directoryIdentity
      self.process = process
    }
  }

  private var sessions: [Key: Session] = [:]
  private var inputSuspended = false
  private let makeProcess: @MainActor () -> any TerminalProcess

  init(makeProcess: (@MainActor () -> any TerminalProcess)? = nil) {
    self.makeProcess = makeProcess ?? { SwiftTermProcess() }
  }

  func session(in root: URL, for resource: Resource) -> Session? {
    let key = Key(workspace: PathSafety.identity(root), resource: resource)
    guard let session = sessions[key], matchesDirectory(session) else { return nil }
    return session
  }

  @discardableResult
  func open(
    in directory: URL, workspace root: URL, resource: Resource,
    process: (any TerminalProcess)? = nil,
    canStart: @MainActor () -> Bool = { true }
  ) async throws -> Session {
    func checkCanStart() throws {
      try Task.checkCancellation()
      guard !inputSuspended, canStart() else { throw CancellationError() }
    }

    try checkCanStart()
    let key = Key(workspace: PathSafety.identity(root), resource: resource)
    guard let identity = DirectoryIdentity(directory) else { throw StartError.directoryUnavailable }
    if let previous = sessions[key], !previous.isRunning, let cleanup = requestEnd(previous) {
      try await cleanup.value
      try checkCanStart()
      guard DirectoryIdentity(directory) == identity else { throw StartError.directoryUnavailable }
    }
    if let session = sessions[key], session.isActive {
      guard session.directoryIdentity == identity, session.isRunning else {
        throw StartError.endingPreviousSession
      }
      return session
    }

    let process = process ?? makeProcess()
    let session = Session(
      key: key, directory: directory, directoryIdentity: identity, process: process)
    sessions[key] = session
    process.start(in: directory) { [weak session] exit in session?.exit = exit }
    return session
  }

  func activePaths(in root: URL? = nil, resources: Set<Resource>? = nil) -> [String] {
    scopedSessions(in: root, resources: resources).filter(\.isActive)
      .map(\.resource.path).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  func sidebarSessions(in root: URL?, expandedGroups: Set<String>) -> [Resource: [Session]] {
    guard let root, !sessions.isEmpty else { return [:] }
    let active = scopedSessions(in: root, resources: nil).filter {
      $0.exit == nil && !$0.isEnding && $0.process.showsSidebarActivity && matchesDirectory($0)
    }
    return Dictionary(grouping: active) { session in
      if case .member(let group, _) = session.resource, !expandedGroups.contains(group) {
        return .group(group)
      }
      return session.resource
    }
  }

  func sessionsWithForegroundTasks(excluding confirmed: Set<UUID>) -> [Session] {
    sessions.values.filter {
      !confirmed.contains($0.id) && !$0.isEnding && $0.process.hasForegroundTask
    }.sorted { $0.resource.path.localizedStandardCompare($1.resource.path) == .orderedAscending }
  }

  func setInputSuspended(_ suspended: Bool) {
    inputSuspended = suspended
    for session in sessions.values { session.process.setInputSuspended(suspended) }
  }

  func endSessions(
    in root: URL? = nil, resources: Set<Resource>? = nil, scope: TerminalStopScope = .session
  ) async throws {
    try await end(scopedSessions(in: root, resources: resources), scope: scope)
  }

  func reconcile(_ record: WorkspaceRecord) async throws {
    let workspaceSessions = scopedSessions(in: record.rootURL, resources: nil)
    guard !workspaceSessions.isEmpty else { return }
    let registered = Set(record.registeredResources)
    let removed = workspaceSessions.filter {
      !registered.contains($0.resource) || !matchesDirectory($0)
    }
    try await end(removed, scope: .session)
  }

  private func end(_ targets: [Session], scope: TerminalStopScope) async throws {
    let requests = targets.compactMap { requestEnd($0, scope: scope) }
    var firstError: Error?
    for request in requests {
      do { try await request.value } catch { firstError = firstError ?? error }
    }
    if let firstError { throw firstError }
  }

  private func requestEnd(_ session: Session, scope: TerminalStopScope = .session)
    -> Task<Void, Error>?
  {
    guard sessions[session.key] === session else { return nil }
    if let task = session.stopTask { return task }
    guard session.isActive else {
      sessions[session.key] = nil
      return nil
    }
    let task = Task {
      defer { session.stopTask = nil }
      try await session.process.stop(scope: scope)
      sessions[session.key] = nil
    }
    session.stopTask = task
    return task
  }

  private func scopedSessions(in root: URL?, resources: Set<Resource>?) -> [Session] {
    let root = root.map(PathSafety.identity)
    return sessions.values.filter {
      (root == nil || $0.key.workspace == root)
        && (resources?.contains($0.resource) ?? true)
    }
  }

  private func matchesDirectory(_ session: Session) -> Bool {
    DirectoryIdentity(session.directory) == session.directoryIdentity
  }

  fileprivate struct Key: Hashable {
    let workspace: String
    let resource: Resource
  }

  fileprivate struct DirectoryIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
    let created: Date?

    init?(_ directory: URL) {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
        attributes[.type] as? FileAttributeType == .typeDirectory,
        let device = attributes[.systemNumber] as? NSNumber,
        let inode = attributes[.systemFileNumber] as? NSNumber
      else { return nil }
      self.device = device.uint64Value
      self.inode = inode.uint64Value
      created = attributes[.creationDate] as? Date
    }
  }
}
