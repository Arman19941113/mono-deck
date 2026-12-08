import Foundation

extension WorkspaceService {
  func isUpdateAncestor(
    _ ancestor: String, of descendant: String, at path: URL, cancellable: Bool = true
  ) async throws -> Bool {
    let result = try await git.run(
      ["merge-base", "--is-ancestor", ancestor, descendant], at: path, allowFailure: true,
      cancellable: cancellable)
    switch result.status {
    case 0: return true
    case 1: return false
    default:
      throw MonoDeckError(
        "git-failed",
        .gitFailed(
          "merge-base", Int(result.status),
          .diagnostic(Git.sanitize(String(decoding: result.stderr, as: UTF8.self)))))
    }
  }

  func updateOperationInProgress(in gitDirectory: URL) -> Bool {
    rebaseInProgress(gitDirectory)
      || ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "sequencer", "BISECT_START"].contains {
        PathSafety.exists(gitDirectory.appending(path: $0))
      }
  }

  func rebaseInProgress(_ gitDirectory: URL) -> Bool {
    ["rebase-merge", "rebase-apply"].contains {
      PathSafety.exists(gitDirectory.appending(path: $0))
    }
  }

  func fetchDefaultBranch(at path: URL, origin: String) async throws -> FetchedBranch {
    let repository = try FetchRepository(path: path, origin: origin)
    try await repository.validate(using: self)
    let previous = try await remoteHEAD(at: path)
    let headRef = "refs/remotes/origin/HEAD"
    let directOID = previous == nil ? try await git.oid(headRef, at: path) : nil
    let branch = try await remoteDefault("origin", at: path)
    let target = OriginBranch(branch: branch)
    var fetched = try await fetch(target, in: repository)
    do {
      try await repository.validate(using: self)
      guard try await remoteHEAD(at: path) == previous else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      if previous != target.ref {
        let update: String
        if let previous {
          update = "symref-update \(headRef) \(target.ref) ref \(previous)"
        } else if let directOID {
          update = "symref-update \(headRef) \(target.ref) oid \(directOID)"
        } else {
          update = "symref-create \(headRef) \(target.ref)"
        }
        let transaction = "verify \(target.ref) \(fetched.oid)\n\(update)\n"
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
    guard value.status == 0 else {
      throw MonoDeckError(
        "git-failed",
        .gitFailed(
          "remote get-url", Int(value.status),
          .diagnostic(Git.sanitize(String(decoding: value.stderr, as: UTF8.self)))))
    }
    let url = value.text
    // A relative local transport URL resolves against the worktree that runs fetch.
    if !url.hasPrefix("/"), !url.prefix(while: { $0 != "/" }).contains(":") {
      return path.appending(path: url).standardizedFileURL.path
    }
    return url
  }

  func fetchOriginBranch(_ target: OriginBranch, at path: URL, origin: String) async throws
    -> FetchedBranch?
  {
    let repository = try FetchRepository(path: path, origin: origin)
    try await repository.validate(using: self)
    try await checkRemoteBoundary("origin", at: path)
    // A successful empty advertisement means the branch was deleted. Transport errors must propagate.
    let listing = try await git.run(
      ["ls-remote", "--refs", "--", "origin", target.source], at: path)
    guard
      listing.text.split(separator: "\n").contains(where: { $0.hasSuffix("\t" + target.source) })
    else {
      try await repository.validate(using: self)
      return nil
    }
    return try await fetch(target, in: repository)
  }

  private func fetch(_ target: OriginBranch, in repository: FetchRepository) async throws
    -> FetchedBranch
  {
    let path = repository.path
    try await repository.validate(using: self)
    try await checkRemoteBoundary("origin", at: path)
    // Fetch only into a direct remote-tracking ref, never through a symbolic alias or into a local branch.
    guard target.ref != "refs/remotes/origin/HEAD",
      try await git.run(["check-ref-format", target.ref], at: path, allowFailure: true).status == 0,
      try await git.run(["symbolic-ref", "--quiet", target.ref], at: path, allowFailure: true)
        .status != 0
    else { throw MonoDeckError("invalid-remote-ref", .remoteDefaultBranchIsInvalid) }
    let before = try await git.oid(target.ref, at: path)
    do {
      let output = try await git.run(
        [
          "-c", "remote.origin.followRemoteHEAD=never", "fetch",
          "--porcelain", "--verbose", "--no-recurse-submodules", "--no-tags", "--no-prune",
          "--no-write-fetch-head", "--refmap=", "--", "origin",
          "+\(target.source):\(target.ref)",
        ], at: path)
      try repository.validateIdentity()
      // A concurrent fetch may move this shared ref before we read it. Pin our own fetch result.
      guard
        let update = output.text.split(separator: "\n")
          .map({ $0.split(separator: " ") }).first(where: { $0.last == Substring(target.ref) }),
        update.count >= 3
      else {
        throw MonoDeckError("base-unavailable", .fetchedBaseBranchIsUnavailable)
      }
      let oid = String(update[update.count - 2])
      guard try await git.oid(target.ref, at: path) == oid else {
        throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
      }
      try await repository.validate(using: self)
      return FetchedBranch(ref: target.ref, name: target.name, oid: oid, changed: before != oid)
    } catch {
      let state: String?
      if (try? repository.validateIdentity()) == nil {
        state = "unknown"
      } else if let actual = try? await git.oid(target.ref, at: path, cancellable: false) {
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

struct OriginBranch: Hashable, Sendable {
  let branch: String
  var source: String { "refs/heads/" + branch }
  var name: String { "origin/" + branch }
  var ref: String { "refs/remotes/" + name }
}

struct FetchedBranch: Sendable {
  let ref: String
  let name: String
  let oid: String
  let changed: Bool
  var previousDefault: String?
  var defaultChanged = false

  func recordEffects(in item: inout ItemResult, at path: URL) {
    item.effects.append(contentsOf: effects(at: path))
    if defaultChanged {
      item.data = item.data ?? [:]
      item.data?["base"] = name
      item.data?["previous-base"] = previousDefault
    }
  }

  fileprivate func effects(at path: URL) -> [Effect] {
    var result: [Effect] = []
    if changed { result.append(.init("update-refs", path.path)) }
    if defaultChanged { result.append(.init("update-default-branch", name)) }
    return result
  }
}

struct RemoteFetchFailure: Error {
  let error: MonoDeckError
  let effects: [Effect]
}

private struct FetchRepository {
  let path: URL
  let origin: String
  let directory: RepositoryDirectory
  let gitDirectory: RepositoryDirectory

  init(path: URL, origin: String) throws {
    self.path = path
    self.origin = origin
    directory = try RepositoryDirectory(path)
    gitDirectory = try RepositoryDirectory(path.appending(path: ".git"))
  }

  func validate(using service: WorkspaceService) async throws {
    try validateIdentity()
    guard try await service.resolvedOriginURL(at: path) == origin else {
      throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate)
    }
  }

  func validateIdentity() throws {
    do {
      try directory.validate()
      try gitDirectory.validate()
    } catch { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
  }
}
