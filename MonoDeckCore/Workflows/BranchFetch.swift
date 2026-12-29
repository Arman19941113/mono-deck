import Foundation

public struct BranchRefreshResult: Sendable {
  public let remoteSource: String?
  public fileprivate(set) var needsRefresh = false
  public fileprivate(set) var defaultSource: String?
  public fileprivate(set) var defaultError: MonoDeckError?
  public fileprivate(set) var remoteError: MonoDeckError?
}

extension WorkspaceService {
  public func refreshBranches(in context: ResourceReadContext, comparing summary: GitSummary)
    async -> BranchRefreshResult
  {
    let current = summary.currentOriginBranch
    var refresh = BranchRefreshResult(remoteSource: current?.trackingName)
    let repository: FetchRepository
    do {
      guard let main = try await refreshRepository(in: context) else { return refresh }
      repository = main
    } catch {
      let failure = MonoDeckError.wrap(error)
      refresh.defaultError = failure
      if let remote = refresh.remoteSource, remote != summary.base { refresh.remoteError = failure }
      return refresh
    }

    func recordFailure(_ error: Error) -> MonoDeckError {
      guard let failure = error as? RemoteFetchFailure else { return .wrap(error) }
      // A failed fetch can still move a tracking ref, including before origin/HEAD is updated.
      if !failure.effects.isEmpty { refresh.needsRefresh = true }
      return failure.error
    }

    var advertised: OriginBranch?
    do {
      let result = try await fetchDefaultBranch(in: repository, advertised: &advertised)
      refresh.needsRefresh =
        result.changed || result.defaultChanged || summary.base != result.branch.trackingName
        || summary.baseOID != result.oid
    } catch {
      refresh.defaultError = recordFailure(error)
    }

    // Compare against the advertised default, which may differ from the cached origin/HEAD.
    refresh.defaultSource = advertised?.trackingName
    guard let current, current != advertised, !Task.isCancelled else { return refresh }
    do {
      try validateReadContext(context)
      var effects: [Effect] = []
      let result = try await fetchOriginBranch(current, in: repository, effects: &effects)
      let changed = result?.changed == true || result?.oid != summary.remoteOID || !effects.isEmpty
      refresh.needsRefresh = refresh.needsRefresh || changed
    } catch {
      refresh.remoteError = recordFailure(error)
    }
    return refresh
  }

  private func refreshRepository(in context: ResourceReadContext) async throws -> FetchRepository? {
    try checkCancellation()
    let record = try store.load(context.workspace.rootURL)
    guard context.isValid(in: record) else {
      throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
    }
    // All linked worktrees share the main worktree's remote-tracking refs.
    let main = try record.checkedMainWorktreeURL(for: context.resource)
    guard let origin = try await resolvedOriginURL(at: main) else { return nil }
    if let repository = record.repositories.first(where: { $0.id == context.resource.repositoryID })
    {
      try await git.checkFetchOrigin(repository.url, at: main)
    } else if try await git.configuredFetchOriginURL(at: main) == nil {
      return nil
    }
    try validateReadContext(context)
    return try FetchRepository(path: main, origin: origin)
  }

  func fetchDefaultBranch(at path: URL, origin: String) async throws -> FetchedBranch {
    let repository = try FetchRepository(path: path, origin: origin)
    var advertised: OriginBranch?
    return try await fetchDefaultBranch(in: repository, advertised: &advertised)
  }

  private func fetchDefaultBranch(in repository: FetchRepository, advertised: inout OriginBranch?)
    async throws -> FetchedBranch
  {
    let path = repository.path
    try await repository.validate(using: self)
    let previous = try await remoteHEAD(at: path)
    let headRef = "refs/remotes/origin/HEAD"
    let directOID = previous == nil ? try await git.oid(headRef, at: path) : nil
    let target = try await remoteDefault("origin", at: path)
    advertised = target
    let trackingRef = target.trackingRef
    var fetched = try await fetch(target, in: repository)
    do {
      try await repository.validate(using: self)
      guard try await remoteHEAD(at: path) == previous else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      if previous != trackingRef {
        let update: String
        if let previous {
          update = "symref-update \(headRef) \(trackingRef) ref \(previous)"
        } else if let directOID {
          update = "symref-update \(headRef) \(trackingRef) oid \(directOID)"
        } else {
          update = "symref-create \(headRef) \(trackingRef)"
        }
        let transaction = "verify \(trackingRef) \(fetched.oid)\n\(update)\n"
        try checkCancellation()
        let output = try await git.run(
          ["update-ref", "--no-deref", "--stdin"], at: path, allowFailure: true,
          cancellable: false, input: Data(transaction.utf8))
        guard output.status == 0 else {
          throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
        }
        fetched.defaultChanged = true
        fetched.previousDefault = previous.map {
          $0.hasPrefix("refs/remotes/") ? String($0.dropFirst("refs/remotes/".count)) : $0
        }
      }
      return fetched
    } catch {
      throw RemoteFetchFailure(error: .wrap(error), effects: fetched.effects(at: path))
    }
  }

  func resolvedOriginURL(at path: URL) async throws -> String? {
    let value = try await git.run(
      ["remote", "get-url", "--", "origin"], at: path, allowFailure: true)
    if value.status == 2 { return nil }
    guard value.status == 0 else { throw Git.failure("remote get-url", value) }
    let url = value.text
    // A relative local transport URL resolves against the worktree that runs fetch.
    if !url.hasPrefix("/"), !url.prefix(while: { $0 != "/" }).contains(":") {
      return path.appending(path: url).standardizedFileURL.path
    }
    return url
  }

  func fetchOriginBranch(
    _ target: OriginBranch, at path: URL, origin: String, effects: inout [Effect]
  ) async throws -> FetchedBranch? {
    let repository = try FetchRepository(path: path, origin: origin)
    return try await fetchOriginBranch(target, in: repository, effects: &effects)
  }

  private func fetchOriginBranch(
    _ target: OriginBranch, in repository: FetchRepository, effects: inout [Effect]
  ) async throws -> FetchedBranch? {
    let path = repository.path
    try await repository.validate(using: self)
    try await checkRemoteBoundary("origin", at: path)
    let previous = try await git.directTrackingOID(target, at: path)
    // Only a successful query can establish that the remote branch is absent.
    let listing = try await git.run(
      ["ls-remote", "--refs", "--", "origin", target.ref], at: path)
    guard
      listing.text.split(separator: "\n").contains(where: { $0.hasSuffix("\t" + target.ref) })
    else {
      try await repository.validate(using: self)
      if let previous, try await removeStaleTrackingRef(target, previous: previous, at: path) {
        effects.append(.init("update-refs", path.path))
      }
      return nil
    }
    return try await fetch(target, in: repository)
  }

  private func removeStaleTrackingRef(_ target: OriginBranch, previous: String, at path: URL)
    async throws -> Bool
  {
    let ref = target.trackingRef
    let head = "refs/remotes/origin/HEAD"
    // Keep a still-referenced default intact, including when default branch discovery failed.
    let base = try await git.run(["symbolic-ref", "--quiet", head], at: path, allowFailure: true)
    var transaction = ["option no-deref"]
    if base.status == 0 {
      guard base.text.lowercased() != ref.lowercased() else { return false }
      transaction += ["symref-verify \(head)", base.text]
    } else {
      let lookup = try await git.run(["show-ref", "--exists", head], at: path, allowFailure: true)
      guard lookup.status == 2 else { return false }
      transaction += ["verify \(head)", ""]
    }
    guard try await git.directTrackingOID(target, at: path) == previous else { return false }
    transaction += ["option no-deref", "delete \(ref)", previous]
    try checkCancellation()
    _ = try await git.run(
      ["update-ref", "--stdin", "-z"], at: path, cancellable: false,
      input: Data((transaction.joined(separator: "\0") + "\0").utf8))
    return true
  }

  func remoteDefault(_ url: String, at root: URL) async throws -> OriginBranch {
    try await checkRemoteBoundary(url, at: root)
    let output = try await git.run(["ls-remote", "--symref", "--", url, "HEAD"], at: root)
    let prefix = "ref: refs/heads/"
    let suffix = "\tHEAD"
    guard
      let line = output.text.split(separator: "\n").first(where: {
        $0.hasPrefix(prefix) && $0.hasSuffix(suffix)
      })
    else { throw MonoDeckError("remote-head-unavailable", .remoteHasNoValidDefaultBranch) }
    let branch = OriginBranch(name: String(line.dropFirst(prefix.count).dropLast(suffix.count)))
    guard
      try await git.run(["check-ref-format", branch.ref], at: root, allowFailure: true).status == 0
    else { throw MonoDeckError("remote-head-unavailable", .remoteDefaultBranchIsInvalid) }
    return branch
  }

  private func checkRemoteBoundary(_ url: String, at root: URL) async throws {
    guard let boundary = store.directoryBoundary else { return }
    let resolved = try await git.run(["ls-remote", "--get-url", "--", url], at: root).text
    guard let remote = URL(string: resolved), remote.isFileURL else {
      throw MonoDeckError(
        "unsafe-path", .repositoryRemoteMustResolveLocalPathInsideTemporary(boundary.path))
    }
    try PathSafety.confined(remote, to: boundary)
  }

  private func fetch(_ target: OriginBranch, in repository: FetchRepository) async throws
    -> FetchedBranch
  {
    let path = repository.path
    let trackingRef = target.trackingRef
    try await repository.validate(using: self)
    try await checkRemoteBoundary("origin", at: path)
    // Fetch only into a direct remote-tracking ref, never through a symbolic alias or into a local branch.
    guard trackingRef != "refs/remotes/origin/HEAD",
      try await git.run(["check-ref-format", trackingRef], at: path, allowFailure: true)
        .status == 0,
      try await git.run(["symbolic-ref", "--quiet", trackingRef], at: path, allowFailure: true)
        .status != 0
    else { throw MonoDeckError("invalid-remote-ref", .remoteDefaultBranchIsInvalid) }
    let before = try await git.oid(trackingRef, at: path)
    do {
      let output = try await git.run(
        [
          "-c", "remote.origin.followRemoteHEAD=never", "fetch",
          "--porcelain", "--verbose", "--no-recurse-submodules", "--no-tags", "--no-prune",
          "--no-write-fetch-head", "--refmap=", "--", "origin",
          "+\(target.ref):\(trackingRef)",
        ], at: path)
      try repository.context.validateIdentity()
      // A concurrent fetch may move this shared ref before we read it. Pin our own fetch result.
      guard
        let update = output.text.split(separator: "\n")
          .map({ $0.split(separator: " ") }).first(where: { $0.last == Substring(trackingRef) }),
        update.count >= 3
      else {
        throw MonoDeckError("base-unavailable", .fetchedBaseBranchIsUnavailable)
      }
      let oid = String(update[update.count - 2])
      guard try await git.oid(trackingRef, at: path) == oid else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      try await repository.validate(using: self)
      return FetchedBranch(branch: target, oid: oid, changed: before != oid)
    } catch {
      let state: String?
      if (try? repository.context.validateIdentity()) == nil {
        state = "unknown"
      } else if let actual = try? await git.oid(trackingRef, at: path, cancellable: false) {
        state = actual == before ? nil : "applied"
      } else {
        state = before == nil ? nil : "unknown"
      }
      throw RemoteFetchFailure(
        error: .wrap(error),
        effects: state.map { [.init("update-refs", path.path, state: $0)] } ?? [])
    }
  }

  private func remoteHEAD(at path: URL) async throws -> String? {
    let value = try await git.run(
      ["symbolic-ref", "--quiet", "--no-recurse", "refs/remotes/origin/HEAD"], at: path,
      allowFailure: true)
    return value.status == 0 ? value.text : nil
  }
}

struct FetchedBranch: Sendable {
  let branch: OriginBranch
  let oid: String
  let changed: Bool
  var previousDefault: String?
  var defaultChanged = false

  var fastForwardArguments: [String] {
    [
      "-c", "submodule.recurse=false", "merge", "--ff-only", "--no-squash", "--no-autostash",
      "--no-overwrite-ignore", oid,
    ]
  }

  func recordEffects(in item: inout ItemResult, at path: URL) {
    item.effects.append(contentsOf: effects(at: path))
    if defaultChanged {
      item.data = item.data ?? [:]
      item.data?["base"] = branch.trackingName
      item.data?["previous-base"] = previousDefault
    }
  }

  fileprivate func effects(at path: URL) -> [Effect] {
    var result: [Effect] = []
    if changed { result.append(.init("update-refs", path.path)) }
    if defaultChanged { result.append(.init("update-default-branch", branch.trackingName)) }
    return result
  }
}

struct RemoteFetchFailure: Error {
  let error: MonoDeckError
  let effects: [Effect]
}

private struct FetchRepository {
  let context: RepositoryUpdateContext
  let origin: String
  var path: URL { context.directory.url }

  init(path: URL, origin: String) throws {
    context = try RepositoryUpdateContext(path: path)
    self.origin = origin
  }

  func validate(using service: WorkspaceService) async throws {
    try context.validateIdentity()
    guard try await service.resolvedOriginURL(at: path) == origin else {
      throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
    }
  }
}
