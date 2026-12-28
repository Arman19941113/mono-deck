import Foundation

extension WorkspaceService {
  public func inspect(
    _ root: URL, scope: InspectionScope = .all, excluding excluded: Resource? = nil,
    content: InspectionContent = .withSummary
  ) async -> OperationResult {
    do {
      return await inspect(
        try await read(root), scope: scope, excluding: excluded, content: content)
    } catch {
      return .init(
        command: "workspace.inspect", workspace: root.path, status: .failed, error: .wrap(error))
    }
  }

  public func inspect(
    _ record: WorkspaceRecord, scope: InspectionScope = .all, excluding excluded: Resource? = nil,
    content: InspectionContent = .withSummary, visibility: GitChangeVisibility = .all,
    concurrency: Int = 1, including included: Set<Resource>? = nil,
    publish: @Sendable (ResourceSnapshot) async -> Void = { _ in }
  ) async -> OperationResult {
    var result = OperationResult(command: "workspace.inspect", workspace: record.root)
    do { try store.checkBoundary(record.rootURL) } catch {
      return .init(
        command: result.command, workspace: record.root, status: .failed, error: .wrap(error))
    }
    let reader = inspectionService()
    var workspace = ItemResult(.workspace())
    do {
      try await reader.git.checkRepository(record.rootURL, main: true)
      workspace.data = ["root": record.root]
    } catch { fail(&workspace, error) }
    let resources = record.registeredResources.filter {
      $0 != excluded && scope.includes($0) && (included?.contains($0) ?? true)
    }
    let session = InspectionSession(service: reader, record: record)
    let items = await inspectResources(resources, concurrency: concurrency, publish: publish) {
      resource in
      await reader.inspectResource(
        resource, in: record, session: session, content: content, visibility: visibility)
    }
    result.items = [workspace] + items
    result.summarize(cancelled: result.items.contains { $0.status == .cancelled })
    return result
  }

  public func inspectStates(
    _ record: WorkspaceRecord, including included: Set<Resource>, concurrency: Int = 2,
    session: ResourceReadSession? = nil, revalidateConfiguration: Bool = false,
    comparingTo comparisons: [Resource: RepositoryHistoryReader.Inputs] = [:],
    publish: @Sendable (ResourceState, Bool) async -> Void = { _, _ in }
  ) async -> OperationResult {
    var result = OperationResult(command: "workspace.inspect", workspace: record.root)
    do { try store.checkBoundary(record.rootURL) } catch {
      return .init(
        command: result.command, workspace: record.root, status: .failed, error: .wrap(error))
    }
    let reader = inspectionService()
    let configured = record.registeredResources.filter(included.contains)
    let cycle = InspectionSession(service: reader, record: record)
    let items = await inspectResources(
      configured, concurrency: concurrency,
      publish: { await publish($0.state, $0.comparisonChanged) },
      inspect: { resource in
        await reader.inspectState(
          resource, in: record, cycle: cycle, session: session,
          revalidateConfiguration: revalidateConfiguration, comparingTo: comparisons[resource])
      })
    result.items = items
    result.summarize(cancelled: Task.isCancelled || items.contains { $0.status == .cancelled })
    return result
  }

  private func inspectResources<Value: Sendable>(
    _ resources: [Resource], concurrency: Int, publish: @Sendable (Value) async -> Void,
    inspect: @escaping @Sendable (Resource) async -> (Value, ItemResult)
  ) async -> [ItemResult] {
    await withTaskGroup(of: (Int, (Value, ItemResult)).self) { group in
      func enqueue(_ index: Int) {
        group.addTask { (index, await inspect(resources[index])) }
      }

      var items = [ItemResult?](repeating: nil, count: resources.count)
      var next = min(max(1, concurrency), 6, resources.count)
      for index in 0..<next { enqueue(index) }
      while let (index, (value, item)) = await group.next() {
        items[index] = item
        if !Task.isCancelled { await publish(value) }
        if next < resources.count, !Task.isCancelled {
          enqueue(next)
          next += 1
        }
      }
      return items.enumerated().map { index, item in
        item
          ?? ItemResult(
            resources[index], status: .cancelled,
            error: MonoDeckError("cancelled", .operationCancelled))
      }
    }
  }

  private func inspectState(
    _ resource: Resource, in record: WorkspaceRecord, cycle: InspectionSession,
    session: ResourceReadSession?, revalidateConfiguration: Bool,
    comparingTo inputs: RepositoryHistoryReader.Inputs?
  ) async -> ((state: ResourceState, comparisonChanged: Bool), ItemResult) {
    var item = ItemResult(resource)
    do {
      try checkCancellation()
      let context: ResourceReadContext
      if let session {
        context = try await session.prepare(
          resource, in: record, revalidateConfiguration: revalidateConfiguration
        ) {
          try await cycle.repository(for: resource)
        }
      } else {
        let repository = try await cycle.repository(for: resource)
        context = try await prepareResourceRead(resource, in: record, repository: repository)
      }
      guard context.isValid(in: record) else {
        throw MonoDeckError("resource-unavailable", .gitDetailsAreUnavailable)
      }
      let dirty = try await git.hasVisibleChanges(at: context.path, visibility: .application)
      let changed =
        (try? await comparisonChanged(since: inputs, in: context, session: session)) ?? true
      try checkCancellation()
      item.data = ["path": context.path.path, "working-tree": dirty ? "dirty" : "clean"]
      return ((.init(resource: resource, available: true, dirty: dirty), changed), item)
    } catch {
      fail(&item, error)
      let state = ResourceState(
        resource: resource, available: false, reason: item.message, reasonMessage: item.userMessage)
      return ((state, false), item)
    }
  }

  private func comparisonChanged(
    since inputs: RepositoryHistoryReader.Inputs?, in context: ResourceReadContext,
    session: ResourceReadSession?
  ) async throws -> Bool {
    guard let inputs else { return false }
    let summary = inputs.summary
    guard try await git.oid("HEAD", at: context.path) == summary.headOID else { return true }
    let base = try await git.localOriginHEAD(at: context.path)
    if base?.branch.trackingName != summary.base || base?.oid != summary.baseOID { return true }
    guard let history = inputs.history else { return false }
    let session = session ?? ResourceReadSession(service: self)
    return try await historyCacheState(context, session: session) != history
  }

  private func inspectResource(
    _ resource: Resource, in record: WorkspaceRecord, session: InspectionSession,
    content: InspectionContent, visibility: GitChangeVisibility
  ) async -> (ResourceSnapshot, ItemResult) {
    var item = ItemResult(resource)
    var snapshot = ResourceSnapshot(resource: resource)
    do {
      try checkCancellation()
      let repository = try await session.repository(for: resource)
      let context = try await prepareResourceRead(resource, in: record, repository: repository)
      snapshot = try await localSnapshot(context, content: content, visibility: visibility)
      try applyInspectionSnapshot(snapshot, content: content, to: &item, at: context.path)
    } catch {
      fail(&item, error)
      if snapshot.changes == nil { snapshot.changesError = .wrap(error) }
      if case .withSummary = content, snapshot.summary == nil {
        snapshot.summaryError = .wrap(error)
      }
    }
    return (snapshot, item)
  }

  private func applyInspectionSnapshot(
    _ snapshot: ResourceSnapshot, content: InspectionContent, to item: inout ItemResult,
    at path: URL
  ) throws {
    item.data = ["path": path.path]
    if let error = snapshot.changesError { throw error }
    item.data?["working-tree"] = snapshot.changes?.isEmpty == true ? "clean" : "dirty"
    guard case .withSummary = content else { return }
    if let error = snapshot.summaryError { throw error }
    guard let summary = snapshot.summary else {
      throw MonoDeckError("resource-unavailable", .gitDetailsAreUnavailable)
    }
    item.data?["head"] = summary.head
    item.data?["head-oid"] = summary.headOID
    item.data?["base"] = summary.base
    item.data?["base-oid"] = summary.baseOID
    item.data?["base-error"] = summary.baseError
  }
}

private actor InspectionSession {
  let service: WorkspaceService
  let record: WorkspaceRecord
  var repositories: [String: Task<RepositoryInspection, Error>] = [:]

  init(service: WorkspaceService, record: WorkspaceRecord) {
    self.service = service
    self.record = record
  }

  func repository(for resource: Resource) async throws -> RepositoryInspection {
    try Task.checkCancellation()
    let key = resource.repositoryID ?? ""
    let task: Task<RepositoryInspection, Error>
    if let existing = repositories[key] {
      task = existing
    } else {
      task = Task { try await service.checkedRepository(for: resource, in: record) }
      repositories[key] = task
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }
}
