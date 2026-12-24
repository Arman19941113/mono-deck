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
    let process: any TerminalProcess
    fileprivate let key: Key
    fileprivate(set) var exit: TerminalProcessExit?
    fileprivate var stopTask: Task<Void, Error>?
    private(set) var lastFocus = ContinuousClock.now

    var isEnding: Bool { stopTask != nil }
    var isRunning: Bool { !isEnding && process.shellIsRunning }
    fileprivate var isActive: Bool { exit == nil || isEnding }
    fileprivate var showsActivity: Bool { exit == nil && !isEnding && process.showsSidebarActivity }

    fileprivate init(key: Key, process: any TerminalProcess) {
      self.key = key
      self.process = process
    }

    func didFocus() { lastFocus = .now }
  }

  @MainActor @Observable
  final class Tab {
    let directory: URL
    fileprivate let identity: DirectoryIdentity
    // A tab with no panes was explicitly closed. Only an unseen tab auto-starts a shell.
    fileprivate(set) var layout: TerminalLayout?
    var sessions: [Session] { layout?.sessions ?? [] }
    var activePaneCount: Int { sessions.count(where: \.showsActivity) }

    fileprivate init(directory: URL, identity: DirectoryIdentity) {
      self.directory = directory
      self.identity = identity
    }

    fileprivate var matchesDirectory: Bool { DirectoryIdentity(directory) == identity }

    func contains(_ session: Session) -> Bool { sessions.contains { $0 === session } }

    fileprivate func startDirectory(inheriting source: Session? = nil) throws -> URL {
      guard matchesDirectory else { throw WorkspaceActionIssue.targetUnavailable }
      try checkActionDirectory(directory)
      if let current = source?.process.workingDirectory, (try? checkActionDirectory(current)) != nil
      {
        return current
      }
      return directory
    }
  }

  private var tabs: [Key: Tab] = [:]
  private var inputSuspended = false
  private let makeProcess: @MainActor () -> any TerminalProcess

  init(makeProcess: (@MainActor () -> any TerminalProcess)? = nil) {
    self.makeProcess = makeProcess ?? { SwiftTermProcess() }
  }

  func tab(in root: URL, for resource: Resource) -> Tab? {
    let key = Key(workspace: PathSafety.identity(root), resource: resource)
    guard let tab = tabs[key], tab.matchesDirectory else { return nil }
    return tab
  }

  func session(in root: URL, for resource: Resource) -> Session? {
    tab(in: root, for: resource)?.layout?.focused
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
    if let previous = tabs[key]?.layout?.focused, !previous.isRunning,
      let cleanup = requestEnd(previous)
    {
      try await cleanup.value
      try checkCanStart()
      guard DirectoryIdentity(directory) == identity else { throw StartError.directoryUnavailable }
    }
    if let tab = tabs[key], let session = tab.layout?.focused {
      guard tab.identity == identity, session.isRunning else {
        throw StartError.endingPreviousSession
      }
      return session
    }

    let tab = Tab(directory: directory, identity: identity)
    let session = Session(key: key, process: process ?? makeProcess())
    tab.layout = .pane(session)
    tabs[key] = tab
    start(session, in: directory)
    return session
  }

  @discardableResult
  func split(_ source: Session, toward direction: TerminalLayout.Direction) throws -> Session {
    guard !inputSuspended, source.isRunning, let tab = tabs[source.key], tab.contains(source),
      let layout = tab.layout
    else { throw CancellationError() }
    let directory = try tab.startDirectory(inheriting: source)
    let session = Session(key: source.key, process: makeProcess())
    tab.layout = layout.replacing(
      source, with: .split(.init(direction), .pane(source), .pane(session)))
    start(session, in: directory)
    return session
  }

  func retry(_ failed: Session) throws {
    guard !inputSuspended, case .failed = failed.exit, !failed.isEnding, let tab = tabs[failed.key],
      tab.contains(failed)
    else { throw CancellationError() }
    let directory = try tab.startDirectory()
    let session = Session(key: failed.key, process: makeProcess())
    tab.layout = tab.layout?.replacing(failed, with: .pane(session))
    start(session, in: directory)
  }

  func close(_ session: Session) async throws {
    try await requestEnd(session)?.value
  }

  private func start(_ session: Session, in directory: URL) {
    session.process.start(in: directory) { [weak self, weak session] exit in
      guard let session else { return }
      session.exit = exit
      if case .exited = exit, !session.isEnding {
        self?.remove(session)
      }
    }
  }

  func activePaths(in root: URL? = nil, resources: Set<Resource>? = nil) -> [String] {
    Set(openSessions(in: root, resources: resources).map(\.resource.path))
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  func openSessions(in root: URL? = nil, resources: Set<Resource>? = nil) -> [Session] {
    scopedTabs(in: root, resources: resources).values.flatMap(\.sessions).filter(\.isActive)
  }

  func sidebarSessions(in root: URL?, expandedGroups: Set<String>) -> [Resource: [Session]] {
    guard let root, !tabs.isEmpty else { return [:] }
    let active = scopedTabs(in: root, resources: nil).values.flatMap { tab in
      let sessions = tab.sessions.filter(\.showsActivity)
      return !sessions.isEmpty && tab.matchesDirectory ? sessions : []
    }.sorted { $0.lastFocus > $1.lastFocus }
    return Dictionary(grouping: active) { session in
      if case .member(let group, _) = session.resource, !expandedGroups.contains(group) {
        return .group(group)
      }
      return session.resource
    }
  }

  func setInputSuspended(_ suspended: Bool) {
    inputSuspended = suspended
    for session in tabs.values.flatMap(\.sessions) {
      session.process.setInputSuspended(suspended || session.isEnding)
    }
  }

  func endSessions(
    in root: URL? = nil, resources: Set<Resource>? = nil, preservingTabs: Bool = false
  ) async throws {
    try await end(scopedTabs(in: root, resources: resources), preservingTabs: preservingTabs)
  }

  func reconcile(_ record: WorkspaceRecord) async throws {
    let registered = Set(record.registeredResources)
    let removed = scopedTabs(in: record.rootURL, resources: nil).filter { key, tab in
      !registered.contains(key.resource) || !tab.matchesDirectory
    }
    try await end(removed, preservingTabs: false)
  }

  private func end(_ targets: [Key: Tab], preservingTabs: Bool) async throws {
    let requests = targets.values.flatMap(\.sessions).compactMap { requestEnd($0) }
    var firstError: Error?
    for request in requests {
      do { try await request.value } catch { firstError = firstError ?? error }
    }
    // If quitting fails, keep closed tabs empty when the user returns to them.
    if !preservingTabs {
      for (key, tab) in targets where tabs[key] === tab && tab.layout == nil {
        tabs[key] = nil
      }
    }
    if let firstError { throw firstError }
  }

  private func requestEnd(_ session: Session) -> Task<Void, Error>? {
    guard tabs[session.key]?.contains(session) == true else { return nil }
    if let task = session.stopTask { return task }
    guard session.isActive else {
      remove(session)
      return nil
    }
    let task = Task {
      defer { session.stopTask = nil }
      do {
        try await session.process.stop()
      } catch {
        if case .exited = session.exit { remove(session) }
        session.process.setInputSuspended(inputSuspended)
        throw error
      }
      remove(session)
    }
    session.stopTask = task
    session.process.setInputSuspended(true)
    return task
  }

  private func remove(_ session: Session) {
    guard let tab = tabs[session.key] else { return }
    tab.layout = tab.layout?.replacing(session, with: nil)
  }

  private func scopedTabs(in root: URL?, resources: Set<Resource>?) -> [Key: Tab] {
    let root = root.map(PathSafety.identity)
    return tabs.filter {
      (root == nil || $0.key.workspace == root)
        && (resources?.contains($0.key.resource) ?? true)
    }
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
