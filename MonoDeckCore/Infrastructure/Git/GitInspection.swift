import Foundation

public struct WorktreeRegistration: Sendable {
  public var path: String
  public var oid = ""
  public var branch: String?
  public var locked = false
}

extension Git {
  public func registrations(at repository: URL, cancellable: Bool = true) async throws
    -> [WorktreeRegistration]
  {
    let output = try await run(
      ["worktree", "list", "--porcelain", "-z"], at: repository, cancellable: cancellable)
    var values: [WorktreeRegistration] = []
    for field in output.stdout.split(separator: 0, omittingEmptySubsequences: false).map({
      String(decoding: $0, as: UTF8.self)
    }) {
      if field.hasPrefix("worktree ") {
        values.append(.init(path: String(field.dropFirst(9))))
      } else if !values.isEmpty {
        if field.hasPrefix("HEAD ") {
          values[values.count - 1].oid = String(field.dropFirst(5))
        } else if field.hasPrefix("branch refs/heads/") {
          values[values.count - 1].branch = String(field.dropFirst(18))
        } else if field == "locked" || field.hasPrefix("locked ") {
          values[values.count - 1].locked = true
        }
      }
    }
    guard !values.isEmpty else {
      throw MonoDeckError("git-failed", .gitReturnedNoWorktreeRegistrations)
    }
    return values
  }
  func branchOccupant(
    _ branch: String, at repository: URL, excluding worktree: URL? = nil,
    registrations knownRegistrations: [WorktreeRegistration]? = nil
  ) async throws -> String? {
    let entries: [WorktreeRegistration]
    if let knownRegistrations {
      entries = knownRegistrations
    } else {
      entries = try await registrations(at: repository)
    }
    let common = try await run(
      ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: repository
    ).text
    let heads = URL(fileURLWithPath: common).appending(path: "refs/heads")
    let target = PathSafety.identity(heads.appending(path: branch))
    func matches(_ name: String) -> Bool {
      name == branch || PathSafety.identity(heads.appending(path: name)) == target
    }
    let excluded = worktree.map(PathSafety.identity)
    let eligible = entries.filter { PathSafety.identity(URL(fileURLWithPath: $0.path)) != excluded }
    if let entry = eligible.first(where: { $0.branch.map(matches) == true }) { return entry.path }

    let commonDirectory = URL(fileURLWithPath: common)
    var directories: [(path: String, directory: URL)] = []
    if let main = entries.first { directories.append((main.path, commonDirectory)) }
    let worktrees = commonDirectory.appending(path: "worktrees")
    if PathSafety.exists(worktrees) {
      // The administrative directory survives a missing or moved checkout.
      for directory in try FileManager.default.contentsOfDirectory(
        at: worktrees, includingPropertiesForKeys: nil)
      {
        let gitdir = directory.appending(path: "gitdir")
        guard PathSafety.exists(gitdir) else { continue }
        let name = try String(contentsOf: gitdir, encoding: .utf8).trimmingCharacters(in: .newlines)
        let file =
          name.hasPrefix("/") ? URL(fileURLWithPath: name) : directory.appending(path: name)
        directories.append((file.deletingLastPathComponent().path, directory))
      }
    }
    let paths = Dictionary(
      eligible.map { (PathSafety.identity(URL(fileURLWithPath: $0.path)), $0.path) },
      uniquingKeysWith: { first, _ in first })
    // Rebase and bisect can reserve a branch even while the checkout's HEAD is detached.
    for (path, directory) in directories {
      guard let checkout = paths[PathSafety.identity(URL(fileURLWithPath: path))] else { continue }
      for name in ["rebase-merge/head-name", "rebase-apply/head-name", "BISECT_START"] {
        let file = directory.appending(path: name)
        guard PathSafety.exists(file) else { continue }
        let value = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)
        if value.hasPrefix("refs/heads/") {
          if matches(String(value.dropFirst("refs/heads/".count))) { return checkout }
        } else if name == "BISECT_START", matches(value) {
          return checkout
        }
      }
      let updateRefs = directory.appending(path: "rebase-merge/update-refs")
      if PathSafety.exists(updateRefs) {
        let contents = try String(contentsOf: updateRefs, encoding: .utf8)
        if contents.split(separator: "\n").contains(where: {
          $0.hasPrefix("refs/heads/") && matches(String($0.dropFirst("refs/heads/".count)))
        }) {
          return checkout
        }
      }
    }
    return nil
  }
  public func checkRepository(_ path: URL, origin: String? = nil, main: Bool = false) async throws {
    try PathSafety.directory(path)
    let top = try await run(["rev-parse", "--show-toplevel"], at: path).text
    try await checkRepository(path, origin: origin, main: main, topLevel: top)
  }
  func checkRepository(_ path: URL, origin: String?, main: Bool = false, topLevel: String)
    async throws
  {
    guard PathSafety.identity(URL(fileURLWithPath: topLevel)) == PathSafety.identity(path) else {
      throw MonoDeckError("resource-unavailable", .notRepositoryRoot2(path.path))
    }
    if main { try PathSafety.directory(path.appending(path: ".git")) }
    if let origin {
      let actual = try await run(["config", "--get", "remote.origin.url"], at: path).text
      guard actual == origin else {
        throw MonoDeckError(
          "origin-mismatch", .repositoryOriginDoesNotMatchWorkspaceRecord(path.path))
      }
    }
  }
  func checkFetchOrigin(_ expected: String, at path: URL) async throws {
    guard try await configuredFetchOriginURL(at: path) == expected else {
      throw MonoDeckError(
        "origin-mismatch", .repositoryOriginDoesNotMatchWorkspaceRecord(path.path))
    }
  }
  func configuredFetchOriginURL(at path: URL) async throws -> String? {
    let urls = try await run(
      ["config", "--null", "--get-all", "remote.origin.url"], at: path, allowFailure: true)
    if urls.status == 1 {
      throw MonoDeckError("remote-unavailable", .worktreeRemoteUnavailable("origin"))
    }
    guard urls.status == 0 else { throw Self.failure("config", urls) }
    // An empty entry clears earlier URLs. Compare the first remaining URL before insteadOf rewriting.
    var fetchURL: String?
    for value in urls.stdout.split(separator: 0, omittingEmptySubsequences: false).dropLast() {
      if value.isEmpty {
        fetchURL = nil
      } else if fetchURL == nil {
        fetchURL = String(decoding: value, as: UTF8.self)
      }
    }
    return fetchURL
  }
  func repositoryMetadata(at path: URL, validateHEAD: Bool = false) async throws -> (
    topLevel: String, commonDirectory: String
  )? {
    try PathSafety.directory(path)
    var arguments = ["rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir"]
    if validateHEAD { arguments += ["--verify", "--end-of-options", "HEAD^{commit}"] }
    let output = try await run(arguments, at: path, allowFailure: true)
    guard !Task.isCancelled else { throw MonoDeckError("cancelled", .operationCancelled) }
    // Ambiguous paths or failed HEAD checks must retain the original validation and errors.
    guard output.status == 0, output.stdout.last == 10 else { return nil }
    let fields = output.stdout.dropLast().split(separator: 10, omittingEmptySubsequences: false).map
    { String(decoding: $0, as: UTF8.self) }
    guard fields.count == (validateHEAD ? 3 : 2), fields[0].hasPrefix("/"), fields[1].hasPrefix("/")
    else { return nil }
    if validateHEAD, !Self.isObjectID(fields[2]) { return nil }
    return (fields[0], fields[1])
  }
  public func validateRef(_ branch: String, at root: URL) async throws {
    try GitBranchName.validate(branch)
    guard
      try await run(["check-ref-format", "refs/heads/\(branch)"], at: root, allowFailure: true)
        .status == 0
    else { throw MonoDeckError("invalid-input", .invalidGroupBranchName(branch)) }
  }
  public func oid(_ ref: String, at root: URL, cancellable: Bool = true) async throws -> String? {
    let output = try await run(
      ["rev-parse", "--verify", "--end-of-options", "\(ref)^{commit}"], at: root,
      allowFailure: true, cancellable: cancellable)
    return output.status == 0 ? output.text : nil
  }
  func creationReferences(_ target: OriginBranch, at repository: URL, commonDirectory: String)
    async throws -> [String: String]?
  {
    let names = [target.ref, target.trackingRef, "refs/remotes/origin/HEAD"]
    let output = try await run(
      ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(objecttype)%00%(symref)", "--"]
        + names, at: repository, allowFailure: true)
    guard output.status == 0 else { return nil }
    var references: [String: String] = [:]
    for line in output.stdout.split(separator: 10) {
      let fields = line.split(separator: 0, omittingEmptySubsequences: false).map {
        String(decoding: $0, as: UTF8.self)
      }
      guard fields.count == 4 else { return nil }
      let name = fields[0]
      guard names.contains(name) else { continue }
      guard fields[2] == "commit", Self.isObjectID(fields[1]) else { return nil }
      if name == "refs/remotes/origin/HEAD", !fields[3].hasPrefix("refs/remotes/origin/") {
        return nil
      }
      references[name] = fields[1]
    }
    // Loose refs can resolve through filesystem case aliases that ref enumeration does not match.
    let common = URL(fileURLWithPath: commonDirectory)
    guard
      !names.contains(where: { name in
        let path = common.appending(path: name)
        guard references[name] == nil, PathSafety.exists(path) else { return false }
        let type =
          (try? FileManager.default.attributesOfItem(atPath: path.path)[.type])
          as? FileAttributeType
        return type != .typeDirectory
      })
    else { return nil }
    return references
  }
  public func changes(at path: URL) async throws -> [FileChange] {
    try Self.parseChanges(await changeStatus(at: path))
  }
  public func workingState(at path: URL, visibility: GitChangeVisibility = .all) async throws
    -> GitWorkingState
  {
    var arguments = [
      "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z", "--untracked-files=all",
    ]
    if case .application = visibility { arguments.append("--ignore-submodules=dirty") }
    return try Self.parseWorkingState(await run(arguments, at: path).stdout, visibility: visibility)
  }
  func workingStateForUpdate(at path: URL) async throws -> GitWorkingState {
    let status = try await run(
      [
        "status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z",
        "--untracked-files=normal", "--ignore-submodules=none",
      ], at: path)
    return try Self.parseWorkingState(status.stdout)
  }
  public func hasVisibleChanges(at path: URL, visibility: GitChangeVisibility = .application)
    async throws -> Bool
  {
    try await lightweightStatus(at: path, visibility: visibility, includingBranch: false).dirty
  }

  // Only branch headers populate the working state. The dirty flag avoids decoding file paths.
  func lightweightStatus(
    at path: URL, visibility: GitChangeVisibility = .application, includingBranch: Bool
  ) async throws -> (dirty: Bool, state: GitWorkingState) {
    let start = ContinuousClock.now
    defer { runner.diagnostics?.record("status.lightweight", duration: start.duration(to: .now)) }
    var arguments = [
      "status", "--porcelain=v2", "--no-ahead-behind", "-z", "--untracked-files=normal",
    ]
    if includingBranch { arguments.append("--branch") }
    if case .application = visibility { arguments.append("--ignore-submodules=dirty") }
    return try Self.parseStatus(
      await run(arguments, at: path).stdout, visibility: visibility, includingChanges: false)
  }

  public static func parseHasVisibleChanges(
    _ data: Data, visibility: GitChangeVisibility = .application
  ) throws -> Bool {
    try parseStatus(data, visibility: visibility, includingChanges: false).dirty
  }

  public static func parseWorkingState(_ data: Data, visibility: GitChangeVisibility = .all) throws
    -> GitWorkingState
  {
    try parseStatus(data, visibility: visibility, includingChanges: true).state
  }

  private static func parseStatus(
    _ data: Data, visibility: GitChangeVisibility, includingChanges: Bool
  ) throws -> (dirty: Bool, state: GitWorkingState) {
    var dirty = false
    var changes: [FileChange] = []
    var head: String?
    var branch: String?
    func change(
      _ path: Data.SubSequence, original: Data.SubSequence?, index: UInt8, workingTree: UInt8
    ) {
      dirty = true
      guard includingChanges else { return }
      changes.append(
        .init(
          path: String(decoding: path, as: UTF8.self),
          originalPath: original.map { String(decoding: $0, as: UTF8.self) },
          index: index == 46 ? " " : String(UnicodeScalar(index)),
          workingTree: workingTree == 46 ? " " : String(UnicodeScalar(workingTree))))
    }

    let fields = data.split(separator: 0, omittingEmptySubsequences: true)
    var index = 0
    while index < fields.count {
      let field = fields[index]
      index += 1
      if field.starts(with: Data("# ".utf8)) {
        let value = String(decoding: field, as: UTF8.self)
        if value.hasPrefix("# branch.oid ") {
          let oid = String(value.dropFirst(13))
          guard oid == "(initial)" || isObjectID(oid) else {
            throw MonoDeckError("git-output-invalid", .invalidGitStatusRecord)
          }
          head = oid == "(initial)" ? nil : oid
        } else if value.hasPrefix("# branch.head ") {
          let name = String(value.dropFirst(14))
          branch = name == "(detached)" ? nil : name
        }
        continue
      }
      if field.starts(with: Data("? ".utf8)) {
        guard field.count > 2 else {
          throw MonoDeckError("git-output-invalid", .invalidGitStatusRecord)
        }
        change(field.dropFirst(2), original: nil, index: 32, workingTree: 63)
        continue
      }
      let count: Int
      switch field.first {
      case UInt8(ascii: "1"): count = 8
      case UInt8(ascii: "2"): count = 9
      case UInt8(ascii: "u"): count = 10
      default: throw MonoDeckError("git-output-invalid", .invalidGitStatusRecord)
      }
      let parts = field.split(separator: 32, maxSplits: count, omittingEmptySubsequences: false)
      guard parts.count == count + 1, parts[1].count == 2, !parts[count].isEmpty else {
        throw MonoDeckError("git-output-invalid", .invalidGitStatusRecord)
      }
      let status = Array(parts[1])
      var original: Data.SubSequence?
      if field.first == UInt8(ascii: "2") {
        guard index < fields.count else {
          throw MonoDeckError("git-output-invalid", .missingRenameSourcePath)
        }
        original = fields[index]
        index += 1
      }
      if case .application = visibility, field.first != UInt8(ascii: "u") {
        let modes = parts[3...5]
        let hasGitlink = modes.contains { $0.elementsEqual("160000".utf8) }
        let hasOrdinaryFile = modes.contains {
          !$0.elementsEqual("160000".utf8) && !$0.elementsEqual("000000".utf8)
        }
        if parts[2].first == UInt8(ascii: "S") || hasGitlink, !hasOrdinaryFile,
          !status.contains(UInt8(ascii: "T"))
        {
          continue
        }
      }
      change(parts[count], original: original, index: status[0], workingTree: status[1])
    }
    changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    return (dirty, .init(changes: changes, headOID: head, branch: branch))
  }

  func changeCount(at path: URL) async throws -> Int {
    try Self.countChanges(await changeStatus(at: path))
  }
  private func changeStatus(at path: URL) async throws -> Data {
    try await run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], at: path).stdout
  }
  public static func parseChanges(_ data: Data) throws -> [FileChange] {
    var result: [FileChange] = []
    _ = try readChanges(data) { field, originalField in
      let x = String(UnicodeScalar(field[field.startIndex]))
      let y = String(UnicodeScalar(field[field.startIndex + 1]))
      let path = String(decoding: field.dropFirst(3), as: UTF8.self)
      let original = originalField.map { String(decoding: $0, as: UTF8.self) }
      result.append(
        .init(path: path, originalPath: original, index: x == "?" ? " " : x, workingTree: y))
    }
    return result.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
  }
  static func countChanges(_ data: Data) throws -> Int {
    try readChanges(data) { _, _ in }
  }
  private static func readChanges(
    _ data: Data, consume: (Data.SubSequence, Data.SubSequence?) -> Void
  ) throws -> Int {
    let fields = data.split(separator: 0, omittingEmptySubsequences: true)
    var index = 0
    var count = 0
    while index < fields.count {
      let field = fields[index]
      index += 1
      guard field.count >= 4, field[field.startIndex + 2] == 32 else {
        throw MonoDeckError("git-output-invalid", .invalidGitStatusRecord)
      }
      let x = field[field.startIndex]
      let y = field[field.startIndex + 1]
      var original: Data.SubSequence?
      if x == UInt8(ascii: "R") || x == UInt8(ascii: "C") || y == UInt8(ascii: "R")
        || y == UInt8(ascii: "C")
      {
        guard index < fields.count else {
          throw MonoDeckError("git-output-invalid", .missingRenameSourcePath)
        }
        original = fields[index]
        index += 1
      }
      consume(field, original)
      count += 1
    }
    return count
  }
  func summary(at path: URL, workingState: GitWorkingState, includingRemote: Bool) async throws
    -> GitSummary
  {
    guard let head = workingState.headOID else {
      throw MonoDeckError("resource-unavailable", .headDoesNotIdentifyCommit)
    }
    var state = workingState
    // Git's porcelain placeholders are also legal names for local branches.
    if includingRemote, state.branch == nil || state.branch == "(null)" {
      let ref = try await checkedOutLocalBranchRef(at: path)
      state = GitWorkingState(
        changes: state.changes, headOID: head,
        branch: ref.map { String($0.dropFirst("refs/heads/".count)) })
    }
    var summary = GitSummary(head: state.head, headOID: head)
    do {
      summary.hasRemotes = !(try await run(["remote"], at: path).text.isEmpty)
      guard summary.hasRemotes else { return summary }
      guard let base = try await localOriginHEAD(at: path) else {
        throw MonoDeckError("base-unavailable", .originHEADDoesNotIdentifyCommit)
      }
      summary.base = base.branch.trackingName
      summary.baseOID = base.oid
    } catch {
      let failure = MonoDeckError.wrap(error)
      summary.baseError = failure.message
      summary.baseMessage = failure.userMessage
    }
    if includingRemote, let branch = summary.currentOriginBranch,
      branch.trackingName != summary.base
    {
      do {
        summary.remoteOID = try await directTrackingOID(branch, at: path)
      } catch {
        summary.remoteMessage = MonoDeckError.wrap(error).userMessage
      }
    }
    return summary
  }

  func directTrackingOID(_ target: OriginBranch, at path: URL) async throws -> String? {
    // A loose ref can resolve via a filesystem case alias. Require the exact, direct ref.
    let ref = target.trackingRef
    guard ref.lowercased() != "refs/remotes/origin/head" else { return nil }
    let output = try await run(
      ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)", "--", ref], at: path)
    for line in output.stdout.split(separator: 10) {
      let fields = line.split(separator: 0, omittingEmptySubsequences: false)
      if fields.count == 3, fields[0].elementsEqual(ref.utf8), fields[2].isEmpty {
        return String(decoding: fields[1], as: UTF8.self)
      }
    }
    return nil
  }

  func localOriginHEAD(at path: URL) async throws -> (branch: OriginBranch, oid: String)? {
    let prefix = "refs/remotes/origin/"
    let ref = try await run(
      ["symbolic-ref", "--quiet", "\(prefix)HEAD"], at: path, allowFailure: true)
    guard ref.status == 0, ref.text.hasPrefix(prefix), let oid = try await oid(ref.text, at: path)
    else { return nil }
    return (OriginBranch(name: String(ref.text.dropFirst(prefix.count))), oid)
  }

  public func commits(at path: URL, head: String, base: String, skip: Int = 0, limit: Int? = 30)
    async throws -> [GitCommit]
  {
    guard Self.isObjectID(head), Self.isObjectID(base) else {
      throw MonoDeckError("invalid-input", .invalidCommitObjectID)
    }
    let count = limit.map { ["--max-count=\(max(0, $0))"] } ?? []
    let output = try await run(
      ["log", "-z", "--format=%H%x00%s%x00%an%x00%aI"] + count + [
        "--skip=\(max(0, skip))", "\(base)..\(head)", "--",
      ], at: path)
    let fields = output.stdout.split(separator: 0, omittingEmptySubsequences: false).map {
      String(decoding: $0, as: UTF8.self)
    }
    var result: [GitCommit] = []
    var index = 0
    while index + 3 < fields.count {
      result.append(
        .init(
          id: fields[index], subject: fields[index + 1], author: fields[index + 2],
          date: fields[index + 3]))
      index += 4
    }
    return result
  }

  private static func isObjectID(_ value: String) -> Bool {
    value.range(of: #"^[0-9a-f]{40,64}$"#, options: .regularExpression) != nil
  }
}
