import Darwin
import Foundation

nonisolated final class TerminalSessionProcesses {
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

  private var observer: (any DispatchSourceProcess)?

  deinit { observer?.cancel() }

  func observeShell(_ shell: Identity, onChange: @escaping @MainActor @Sendable () -> Void) {
    // Shell events wake the foreground watcher, including when exec replaces the shell.
    let source = DispatchSource.makeProcessSource(
      identifier: shell.pid, eventMask: [.fork, .exec], queue: .main)
    let refresh = { MainActor.assumeIsolated { onChange() } }
    source.setRegistrationHandler(handler: refresh)
    source.setEventHandler(handler: refresh)
    observer = source
    source.activate()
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
}
