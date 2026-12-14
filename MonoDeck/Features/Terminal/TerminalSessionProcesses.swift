import Darwin
import Foundation
import Synchronization

nonisolated final class TerminalSessionProcesses: Sendable {
  struct Identity: Hashable, Sendable {
    let pid: pid_t
    private let seconds: UInt64
    private let microseconds: UInt64

    init(_ info: proc_bsdinfo) {
      pid = pid_t(info.pbi_pid)
      seconds = info.pbi_start_tvsec
      microseconds = info.pbi_start_tvusec
    }
  }

  private static let environmentKey = "MONODECK_TERMINAL_SESSION_ID"
  // PROC_PIDUNIQIDENTIFIERINFO, defined in XNU's proc_info_private.h.
  private static let uniqueIdentifierFlavor: Int32 = 17
  private static let includeZombieProcesses: UInt64 = 1
  private static let processEvents = DispatchQueue(label: "monodeck.terminal.process-events")
  private let sessionTag = UUID().uuidString
  private let startedAt = time(nil)
  private let descendants = Mutex(Descendants())
  private let scans = DispatchSource.makeUserDataAddSource(queue: processEvents)

  init() { scans.activate() }

  deinit {
    scans.cancel()
    descendants.withLock { state in
      for observer in state.observers.values { observer.cancel() }
    }
  }

  func configure(_ environment: inout [String: String]) {
    environment[Self.environmentKey] = sessionTag
  }

  func trackDescendants(
    of leader: Identity,
    onChange: @escaping @MainActor @Sendable (_ hasAttachedChildren: Bool) -> Void
  ) {
    guard let lineage = Self.lineage(of: leader.pid), Self.currentIdentity(of: leader.pid) == leader
    else { return }
    // Detached services cannot take the foreground of this terminal.
    scans.setEventHandler { [weak self] in
      guard let self else { return }
      let attached = self.processSnapshot().children.contains { getsid($0.pid) == leader.pid }
      DispatchQueue.main.async { onChange(attached) }
    }
    descendants.withLock { state in
      state.root = lineage.uniqueID
      state.observers[lineage.uniqueID] = observeProcess(lineage.pid)
    }
  }

  func children(ledBy leader: Identity?, shellPID: pid_t, exitObservedAt: UInt64?) -> Set<Identity>
  {
    var snapshot = processSnapshot()
    let entry = Array("\(Self.environmentKey)=\(sessionTag)".utf8)
    var buffer: UnsafeMutableRawBufferPointer?
    defer { if let buffer { Self.releaseArgumentBuffer(buffer) } }

    // One snapshot covers missed forks, disowned jobs and detached helpers. Only look for the
    // inherited tag if neither ancestry nor the original terminal session proves ownership.
    for pid in snapshot.pids where pid != shellPID {
      guard let info = Self.processInfo(pid), info.pbi_start_tvsec >= startedAt else { continue }
      let child = Identity(info)
      guard !snapshot.children.contains(child) else { continue }
      if !Self.belongsToSession(pid, ledBy: leader, exitObservedAt: exitObservedAt) {
        if buffer == nil { buffer = Self.makeArgumentBuffer() }
        guard let buffer, Self.hasEnvironmentEntry(entry, in: pid, buffer: buffer) else { continue }
      }
      if isRunning(child) { snapshot.children.insert(child) }
    }
    return snapshot.children
  }

  private func processSnapshot() -> (pids: ArraySlice<pid_t>, children: Set<Identity>) {
    // Darwin's original parent ID survives reparenting, and exec preserves the process ID.
    return descendants.withLock { state in
      let pids = Self.processIDs(kind: UInt32(PROC_UID_ONLY), matching: geteuid())
      guard let root = state.root else { return (pids, []) }
      let lineages = pids.compactMap { Self.lineage(of: $0) }
      let byParent = Dictionary(grouping: lineages, by: \.parentUniqueID)
      var parents = [root] + Array(state.live) + Array(state.recent)
      var family = Set<UInt64>()
      while let parent = parents.popLast() {
        guard family.insert(parent).inserted else { continue }
        parents += (byParent[parent] ?? []).map(\.uniqueID)
      }

      var observed = Set<UInt64>()
      var watching = Set<UInt64>()
      var members = Set<Identity>()
      for lineage in lineages where family.contains(lineage.uniqueID) {
        let id = lineage.uniqueID
        if id != root { observed.insert(id) }
        guard let identity = Self.currentIdentity(of: lineage.pid),
          Self.lineage(of: lineage.pid)?.uniqueID == id
        else { continue }
        if id != root { members.insert(identity) }
        watching.insert(id)
        if state.observers[id] == nil { state.observers[id] = observeProcess(lineage.pid) }
      }
      // Keep one scan of departed parents for races between a fork and the process snapshot.
      state.recent = state.live.subtracting(observed)
      state.live = observed
      for (id, observer) in state.observers where !watching.contains(id) {
        observer.cancel()
        state.observers.removeValue(forKey: id)
      }
      return (pids, members)
    }
  }

  private func observeProcess(_ pid: pid_t) -> any DispatchSourceProcess {
    let observer = DispatchSource.makeProcessSource(
      identifier: pid, eventMask: [.fork, .exec, .exit], queue: Self.processEvents)
    observer.setRegistrationHandler { [scans] in scans.add(data: 1) }
    observer.setEventHandler { [scans] in scans.add(data: 1) }
    observer.activate()
    return observer
  }

  static func hasOtherProcesses(on device: UInt32, besides shell: pid_t) -> Bool {
    guard device != UInt32.max else { return false }
    return processIDs(kind: UInt32(PROC_TTY_ONLY), matching: device).contains {
      $0 > 1 && $0 != shell
    }
  }

  static func hasRunningMember(in group: pid_t, session: pid_t) -> Bool {
    guard group > 1, group != session else { return false }
    func member(_ pid: pid_t) -> Bool {
      guard let info = processInfo(pid) else { return false }
      return info.pbi_pgid == UInt32(group) && info.pbi_status != UInt32(SSTOP)
        && getsid(pid) == session
    }
    if member(group) { return true }
    // The first stage of a pipeline can exit while a later stage owns the terminal.
    let pids = processIDs(kind: UInt32(PROC_PGRP_ONLY), matching: UInt32(group))
    return pids.contains(where: member)
  }

  func isRunning(_ process: Identity) -> Bool {
    Self.currentIdentity(of: process.pid) == process
  }

  func signal(_ signal: Int32, to children: Set<Identity>) {
    for child in children where isRunning(child) { kill(child.pid, signal) }
  }

  static func arguments(in pid: pid_t) -> [String]? {
    guard let buffer = makeArgumentBuffer() else { return nil }
    defer { releaseArgumentBuffer(buffer) }
    guard let arguments = readArguments(of: pid, into: buffer), arguments.count > 0 else {
      return nil
    }

    var values: [String] = []
    var offset = arguments.start
    for _ in 0..<arguments.count {
      guard let end = arguments.bytes[offset...].firstIndex(of: 0) else { return nil }
      values.append(String(decoding: arguments.bytes[offset..<end], as: UTF8.self))
      offset = end + 1
    }
    return values
  }

  private static func processIDs(kind: UInt32, matching value: UInt32) -> ArraySlice<pid_t> {
    let pidSize = MemoryLayout<pid_t>.stride
    var snapshot: ArraySlice<pid_t> = []
    for _ in 0..<2 {
      let capacity = Int(proc_listpids(kind, value, nil, 0))
      guard capacity >= pidSize else { return snapshot }
      var pids = [pid_t](repeating: 0, count: capacity / pidSize)
      let written = pids.withUnsafeMutableBytes {
        proc_listpids(kind, value, $0.baseAddress, Int32($0.count))
      }
      guard written > 0 else { return snapshot }
      let count = Int(written) / pidSize
      snapshot = pids.prefix(count)
      if count < pids.count { return snapshot }
    }
    return snapshot
  }

  private static func belongsToSession(
    _ pid: pid_t, ledBy leader: Identity?, exitObservedAt: UInt64?
  )
    -> Bool
  {
    guard let leader, getsid(pid) == leader.pid else { return false }
    if let exitObservedAt {
      guard let start = startTime(of: pid), start <= exitObservedAt else { return false }
    }
    let session = getsid(leader.pid)
    // Darwin keeps the session ID reserved while any process group still belongs to it.
    // Reject a reused leader PID even when it belongs to a different user.
    return (exitObservedAt != nil && session == -1 && errno == ESRCH)
      || (session == leader.pid && currentIdentity(of: leader.pid) == leader)
  }

  private static func startTime(of pid: pid_t) -> UInt64? {
    var usage = rusage_info_v0()
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
      }
    }
    return status == 0 ? usage.ri_proc_start_abstime : nil
  }

  private static func currentIdentity(of pid: pid_t) -> Identity? {
    processInfo(pid).map(Identity.init)
  }

  private static func lineage(of pid: pid_t) -> Lineage? {
    guard pid > 1, pid != getpid() else { return nil }
    // Check exited intermediate parents that are still visible until reaped.
    var info = ProcessUniqueIdentifierInfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard size == 56,
      proc_pidinfo(pid, uniqueIdentifierFlavor, includeZombieProcesses, &info, size) == size,
      info.uniqueID != 0
    else { return nil }
    return Lineage(pid: pid, uniqueID: info.uniqueID, parentUniqueID: info.parentUniqueID)
  }

  static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
    guard pid > 1, pid != getpid() else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
      info.pbi_pid == UInt32(pid), info.pbi_status != UInt32(SZOMB),
      info.pbi_uid == geteuid(), info.pbi_ruid == getuid()
    else { return nil }
    return info
  }

  private static func hasEnvironmentEntry(
    _ entry: [UInt8], in pid: pid_t, buffer: UnsafeMutableRawBufferPointer
  ) -> Bool {
    guard let arguments = readArguments(of: pid, into: buffer) else { return false }
    let bytes = arguments.bytes
    var offset = arguments.start
    for _ in 0..<arguments.count {
      guard let argumentEnd = bytes[offset...].firstIndex(of: 0) else { return false }
      offset = argumentEnd + 1
    }
    while offset < bytes.count, bytes[offset] != 0,
      let entryEnd = bytes[offset...].firstIndex(of: 0)
    {
      if entryEnd - offset == entry.count, bytes[offset..<entryEnd].elementsEqual(entry) {
        return true
      }
      offset = entryEnd + 1
    }
    return false
  }

  private static func makeArgumentBuffer() -> UnsafeMutableRawBufferPointer? {
    let argumentLimit = sysconf(_SC_ARG_MAX)
    guard argumentLimit > 0 else { return nil }
    return UnsafeMutableRawBufferPointer.allocate(
      byteCount: argumentLimit + MemoryLayout<CInt>.size, alignment: MemoryLayout<CInt>.alignment)
  }

  private static func releaseArgumentBuffer(_ buffer: UnsafeMutableRawBufferPointer) {
    bzero(buffer.baseAddress, buffer.count)
    buffer.deallocate()
  }

  private static func readArguments(of pid: pid_t, into buffer: UnsafeMutableRawBufferPointer)
    -> (bytes: UnsafeRawBufferPointer, start: Int, count: Int)?
  {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    let mibCount = UInt32(mib.count)
    var size = buffer.count
    guard sysctl(&mib, mibCount, buffer.baseAddress, &size, nil, 0) == 0,
      size > MemoryLayout<CInt>.size, size <= buffer.count
    else { return nil }

    // Darwin packs argc, the executable path with NUL padding, argv, then any visible environment.
    let bytes = UnsafeRawBufferPointer(start: buffer.baseAddress, count: size)
    let headerSize = MemoryLayout<CInt>.size
    let argumentCount = Int(bytes.load(as: CInt.self))
    guard argumentCount >= 0, argumentCount <= size - headerSize,
      let executableEnd = bytes[headerSize...].firstIndex(of: 0)
    else { return nil }

    var offset = executableEnd + 1
    while offset < size, bytes[offset] == 0 { offset += 1 }
    return (bytes, offset, argumentCount)
  }

  private struct Descendants {
    var root: UInt64?
    var live: Set<UInt64> = []
    var recent: Set<UInt64> = []
    var observers: [UInt64: any DispatchSourceProcess] = [:]
  }

  private struct Lineage {
    let pid: pid_t
    let uniqueID: UInt64
    let parentUniqueID: UInt64
  }

  // The kernel ABI is struct proc_uniqidentifierinfo in XNU's proc_info_private.h.
  private struct ProcessUniqueIdentifierInfo {
    var executableUUID: (UInt64, UInt64) = (0, 0)
    var uniqueID: UInt64 = 0
    var parentUniqueID: UInt64 = 0
    var pidVersion: Int32 = 0
    var originalParentPIDVersion: Int32 = 0
    var reserved: (UInt64, UInt64) = (0, 0)
  }
}
