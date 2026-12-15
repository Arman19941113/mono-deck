import Foundation

extension WorkspaceService {
  public func addRepository(
    _ repository: Repository, at root: URL, dryRun: Bool = false,
    progress: ProgressHandler = { _ in }
  ) async -> OperationResult {
    if dryRun { return await previewRepositoryAddition(repository, at: root) }
    var result = OperationResult(command: "repo.add", workspace: root.path)
    var staging: RepositoryStaging?
    do {
      _ = try RepositoryIdentity(repository.url)
      result.items = [try await add(repository, at: root, staging: &staging, progress: progress)]
    } catch {
      result = .init(
        command: result.command, workspace: root.path, status: .failed, error: .wrap(error))
    }
    finishRepositoryStaging(staging, items: &result.items)
    if !result.items.isEmpty {
      result.summarize(cancelled: result.items.contains { $0.status == .cancelled })
    }
    return result
  }

  private func previewRepositoryAddition(_ repository: Repository, at root: URL) async
    -> OperationResult
  {
    var result = OperationResult(command: "repo.add", workspace: root.path)
    do {
      _ = try RepositoryIdentity(repository.url)
      let record = try await read(root)
      try await checkRepositoryWorkspace(root)
      if try await isRepositoryRegistered(repository, in: record) {
        result.plan = .init()
      } else {
        let resource = Resource.repository(repository.id)
        let target = try PathSafety.child(resource.path, of: root)
        guard !PathSafety.exists(target) else {
          throw MonoDeckError("path-conflict", .repositoryTargetAlreadyExists(target.path))
        }
        result.plan = .init(actions: [
          .init("clone", resource: resource, target: repository.url),
          .init("save-workspace-record", resource: resource, target: target.path),
        ])
      }
      result.plan?.actions.append(
        .init(
          "maintain-workspace-ignore", resource: .workspace(),
          target: root.appending(path: ".gitignore").path))
    } catch {
      result = .init(
        command: result.command, workspace: root.path, status: .failed, error: .wrap(error))
    }
    result.dryRun = true
    return result
  }

  func add(
    _ repository: Repository, at root: URL, staging: inout RepositoryStaging?,
    progress: ProgressHandler
  ) async throws -> ItemResult {
    let start = try await beginRepositoryAddition(
      repository, at: root, staging: &staging, progress: progress)
    let container: RepositoryStaging
    switch start {
    case .finished(let item): return item
    case .prepare(let staging): container = staging
    }
    let preparation = await prepareRepository(repository, in: container, progress: progress)
    switch preparation {
    case .failed(let item): return item
    case .ready(let prepared):
      var item: ItemResult
      do {
        let lease = try await store.lock(root)
        defer { lease.unlock() }
        var record = try store.load(root)
        item = await publishRepository(prepared, record: &record, progress: progress)
      } catch {
        item = ItemResult(.repository(repository.id))
        fail(&item, error)
      }
      cleanupRepositoryPreparation(
        prepared, item: &item, reportEffects: item.status != .success, progress: progress)
      return item
    }
  }

  private func beginRepositoryAddition(
    _ repository: Repository, at root: URL, staging: inout RepositoryStaging?,
    progress: ProgressHandler
  ) async throws -> RepositoryAdditionStart {
    let lease = try await store.lock(root)
    defer { lease.unlock() }
    let record = try store.load(root)
    var item = ItemResult(.repository(repository.id))
    do {
      try checkCancellation()
      progress(.init(repository.id, .checkingRepository))
      try await checkRepositoryWorkspace(root)
      if let existing = await existingRepository(
        repository, in: record, commitIgnore: true, progress: progress)
      {
        return .finished(existing)
      }
      let target = try PathSafety.child("repositories/\(repository.id)", of: root)
      guard !PathSafety.exists(target) else {
        throw MonoDeckError("path-conflict", .repositoryTargetAlreadyExists(target.path))
      }
      let container: RepositoryStaging
      if let existing = staging {
        container = existing
      } else {
        container = try RepositoryStaging(at: root)
        staging = container
      }
      try container.validate()
      return .prepare(container)
    } catch {
      fail(&item, error)
      return .finished(item)
    }
  }

  func prepareRepository(
    _ repository: Repository, in staging: RepositoryStaging, reportCleanupEffects: Bool = true,
    progress: ProgressHandler
  ) async -> RepositoryPreparation {
    var item = ItemResult(.repository(repository.id))
    var directory: RepositoryDirectory?
    do {
      try checkCancellation()
      try staging.validate()
      let branch = try await remoteDefault(repository.url, at: staging.workspace.url)
      let clone = try staging.makeDirectory(repository.id)
      directory = clone
      progress(.init(repository.id, .cloning))
      _ = try await git.run(
        [
          "clone", "--no-recurse-submodules", "--no-checkout", "--origin", "origin", "--",
          repository.url, clone.url.path,
        ], at: staging.workspace.url, timeout: 1800)
      try staging.validate()
      try clone.validate()
      guard try await git.oid(branch.trackingRef, at: clone.url) != nil else {
        throw MonoDeckError("remote-head-unavailable", .remoteDefaultBranchDoesNotIdentifyCommit)
      }
      _ = try await git.run(
        ["symbolic-ref", "refs/remotes/origin/HEAD", branch.trackingRef], at: clone.url
      )
      _ = try await git.run(
        ["checkout", "-B", branch.name, branch.trackingRef], at: clone.url)
      _ = try await git.run(
        ["branch", "--set-upstream-to=\(branch.trackingName)", "--", branch.name], at: clone.url)
      try checkCancellation()
      try staging.validate()
      try clone.validate()
      return .ready(.init(repository: repository, staging: staging, directory: clone))
    } catch {
      fail(&item, error)
      if let directory {
        cleanupRepositoryPreparation(
          .init(repository: repository, staging: staging, directory: directory), item: &item,
          reportEffects: reportCleanupEffects, progress: progress)
      }
      return .failed(item)
    }
  }

  func publishRepository(
    _ prepared: PreparedRepository, record: inout WorkspaceRecord, commitIgnore: Bool = true,
    progress: ProgressHandler
  ) async -> ItemResult {
    let repository = prepared.repository
    let repositoryID = repository.id
    var item = ItemResult(.repository(repositoryID))
    var published: RepositoryDirectory?
    do {
      try checkCancellation()
      try prepared.staging.validate()
      try prepared.directory.validate()
      try await checkRepositoryWorkspace(record.rootURL)
      if let existing = await existingRepository(
        repository, in: record, commitIgnore: commitIgnore, progress: progress)
      {
        return existing
      }
      let target = try PathSafety.child("repositories/\(repositoryID)", of: record.rootURL)
      guard !PathSafety.exists(target) else {
        throw MonoDeckError("path-conflict", .repositoryTargetIsOccupied)
      }
      try await git.checkRepository(prepared.directory.url, origin: repository.url, main: true)
      try await git.checkRepositoryIgnoreCommit(repositoryID, at: record.rootURL)
      try checkCancellation()
      try prepared.staging.validate()
      try prepared.directory.validate()
      progress(.init(repositoryID, .saving, cancellable: false))
      try FileManager.default.moveItem(at: prepared.directory.url, to: target)
      published = prepared.directory.relocated(to: target)
      var candidate = record
      candidate.repositories.append(repository)
      try persist(candidate, into: &record)
      published = nil
      item.effects.append(.init("clone", target.path))
      item.effects.append(.init("save-workspace-record", repositoryID))
      item.data = ["disposition": "added"]
      try await finishRepositoryIgnore(
        repositoryID, at: record.rootURL, commit: commitIgnore, item: &item)
      progress(.init(repositoryID, .added, snapshot: record))
    } catch {
      fail(&item, error)
      if let published, PathSafety.exists(published.url) {
        if item.reasonCode == "save-outcome-unknown" {
          item.reportRetainedResource(.repositoryCloneRetainedAt(published.url.path))
          item.effects.append(.init("clone", published.url.path, state: "unknown"))
        } else {
          progress(.init(item.resource.path, .cleaningUp, cancellable: false))
          do {
            try published.validate()
            item.trashPath = try trashDirectory(published.url).path
            item.effects.append(.init("clone", published.url.path, state: "reverted"))
          } catch { repositoryCleanupFailed(&item, error: error, path: published.url) }
        }
      }
    }
    return item
  }

  func cleanupRepositoryPreparation(
    _ prepared: PreparedRepository, item: inout ItemResult, reportEffects: Bool,
    causeCode: String? = nil, progress: ProgressHandler
  ) {
    var cleanupPath = prepared.staging.directory.url
    do {
      try prepared.staging.validate()
      guard PathSafety.exists(prepared.directory.url) else { return }
      cleanupPath = prepared.directory.url
      try prepared.directory.validate()
      progress(.init(item.resource.path, .cleaningUp, cancellable: false))
      let trash = try trashDirectory(prepared.directory.url)
      if reportEffects {
        item.trashPath = trash.path
        item.effects.append(.init("clone", prepared.directory.url.path, state: "reverted"))
      }
    } catch {
      repositoryCleanupFailed(&item, error: error, path: cleanupPath, causeCode: causeCode)
    }
  }

  func finishRepositoryStaging(
    _ staging: RepositoryStaging?, items: inout [ItemResult], causeCode: String? = nil
  ) {
    guard let staging, !items.contains(where: { $0.reasonCode == "cleanup-failed" }) else { return }
    do { try staging.removeEmptyContainer() } catch {
      if items.isEmpty { items.append(.init(.workspace())) }
      repositoryCleanupFailed(
        &items[items.count - 1], error: error, path: staging.directory.url, causeCode: causeCode)
    }
  }

  private func existingRepository(
    _ repository: Repository, in record: WorkspaceRecord, commitIgnore: Bool,
    progress: ProgressHandler
  ) async -> ItemResult? {
    let repositoryID = repository.id
    var item = ItemResult(.repository(repositoryID))
    do {
      guard try await isRepositoryRegistered(repository, in: record) else { return nil }
      item.data = ["disposition": "already-exists"]
      progress(.init(repositoryID, .saving, cancellable: false))
      try await finishRepositoryIgnore(
        repositoryID, at: record.rootURL, commit: commitIgnore, item: &item)
    } catch { fail(&item, error) }
    return item
  }

  private func isRepositoryRegistered(_ repository: Repository, in record: WorkspaceRecord)
    async throws -> Bool
  {
    let repositoryID = repository.id
    guard
      let existing = record.repositories.first(where: {
        $0.id.lowercased() == repositoryID.lowercased()
      })
    else { return false }
    guard existing.url == repository.url,
      repository.displayNameOverride == nil
        || existing.displayNameOverride == repository.displayNameOverride
    else {
      throw MonoDeckError("repository-conflict", .repositoryIDIsAlreadyRegistered(repositoryID))
    }
    _ = try await checked(.repository(existing.id), in: record)
    return true
  }

  private func checkRepositoryWorkspace(_ root: URL) async throws {
    do { try await git.checkRepository(root, main: true) } catch let error as MonoDeckError
      where error.code == "cancelled"
    { throw error } catch {
      throw MonoDeckError(
        "workspace-unavailable",
        .workspaceRepositoryIsUnavailable(MonoDeckError.wrap(error).userMessage))
    }
  }

  private func repositoryCleanupFailed(
    _ item: inout ItemResult, error: Error, path: URL, causeCode: String? = nil
  ) {
    let cause = item.reasonCode == "cleanup-failed" ? item.causeCode : causeCode ?? item.reasonCode
    item.recordCleanupFailure(error, causeCode: cause)
    item.effects.append(.init("clone", path.path, state: "unknown"))
  }

  private func finishRepositoryIgnore(
    _ repositoryID: String, at root: URL, commit: Bool, item: inout ItemResult
  ) async throws {
    if try await git.ensureIgnore([repositoryID], at: root, cancellable: false) {
      item.effects.append(.init("update-ignore", root.appending(path: ".gitignore").path))
    }
    if commit,
      let oid = try await git.commitWorkspaceFiles(
        [".gitignore"], message: "chore: ignore MonoDeck repository \(repositoryID)", at: root)
    {
      item.effects.append(.init("commit-workspace-files", oid))
    }
  }
}
