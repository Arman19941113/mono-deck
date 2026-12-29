import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class GitBrowserModel {
  private let service: WorkspaceService
  private let defaults: UserDefaults
  private let makeHistoryReader: () -> RepositoryHistoryReader
  @ObservationIgnored private lazy var historyReader = makeHistoryReader()
  private let now: @MainActor () -> ContinuousClock.Instant
  private let date: @MainActor () -> Date
  private let diskCache: (any RepositoryDetailCaching)?
  private let readSession: ResourceReadSession
  private let diagnostics: RepositoryReadDiagnostics?
  let presentationCache: GitBrowserPresentation
  private var workspace: WorkspaceRecord?
  private var selection: Resource?
  private(set) var selectedTab: GitBrowserTab = .changes
  var collapsedPaths = Set<String>() {
    didSet {
      guard let key = collapsedPathsPreferenceKey else { return }
      let paths = collapsedPaths.sorted()
      if defaults.stringArray(forKey: key) != paths { defaults.set(paths, forKey: key) }
    }
  }
  private(set) var detail = GitBrowserState()
  var refreshingUpdateSource: String? {
    selection.flatMap { sidebarStates[$0]?.refreshingUpdateSource }
  }
  private(set) var pendingFailure: GitBrowserFailure?
  private(set) var snapshotLoading = false
  private(set) var sidebarIndicatorsReady = false
  var hasActiveReads: Bool {
    detailTask != nil || detailPreloadTask != nil || snapshotPreloadTask != nil
      || cancellationDrain != nil
  }
  var needsCacheTermination: Bool { diskCache != nil }
  var detailLoading: Bool { detailTask != nil }
  var manualRefreshLoading: Bool { detailLoading && manualRefresh }
  func state(for resource: Resource) -> ResourceState? { sidebarStates[resource]?.value }

  func checkoutIdentity(for resource: Resource) -> ResourceDetailCacheIdentity? {
    resources[resource]?.identity
  }

  func branchSummary(for resource: Resource) -> GitSummary? {
    guard let state = sidebarStates[resource], state.value?.available == true else { return nil }
    return state.summary
  }

  func behindStatuses(for resource: Resource) -> [(base: String, count: Int)] {
    guard let state = sidebarStates[resource], state.value?.available == true,
      !state.refreshingAfterUpdate
    else { return [] }
    return state.behind
  }

  func behindStatus(for resource: Resource) -> (base: String, count: Int)? {
    behindStatuses(for: resource).first
  }

  func refreshingSidebarAfterUpdate(for resource: Resource) -> Bool {
    sidebarStates[resource]?.refreshingAfterUpdate == true
  }

  func finishBranchUpdate(_ update: BranchUpdate, items: [ItemResult]) {
    for item in items where item.status == .success {
      let resource = item.resource
      guard let state = sidebarStates[resource], resource == selection || !state.behind.isEmpty
      else { continue }
      let summary = resource == selection ? detail.summary : resources[resource]?.summary
      state.refreshingUpdateSource = summary.flatMap(update.source) ?? item.data?["base"]
      guard !state.behind.isEmpty else { continue }
      // Only the initiating row replaces its arrow with a spinner.
      state.refreshingAfterUpdate = update.sidebarScope == .init(row: resource)
    }
  }

  func clearUpdateRefresh() {
    for state in sidebarStates.values { state.clearUpdateRefresh() }
  }

  private(set) var detailTask: Task<Void, Never>?
  private(set) var detailPreloadTask: Task<Void, Never>?
  private(set) var snapshotPreloadTask: Task<Void, Never>?
  private var pendingRefresh = false
  private var manualRefresh = false
  var defersFetch = false
  private var revalidateConfiguration = false
  private var userInitiatedRefresh = false
  private var presentedFailure: GitBrowserFailure?
  private var cancellationDrain: Task<Void, Never>?
  private var drainID = UUID()
  private var generation = 0
  private var preloadGeneration = 0
  private var preloadScope = Set<Resource>()
  // Both pending sets stay within the current scope, including when it shrinks.
  private var pendingPreload = Set<Resource>()
  private var pendingSnapshots = Set<Resource>()
  private var comparedResources = Set<Resource>()
  private var runningPreload = Set<Resource>()
  private var visiblePreloadResources = Set<Resource>()
  private var configurationPreload = Set<Resource>()
  private var runningSnapshot: Resource?
  private var snapshotPreloadGeneration = 0
  private var suspended = false
  private var active = true
  private var detailWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  @ObservationIgnored private var resourceIdentities: [Resource: ResourceIdentity] = [:]
  @ObservationIgnored private var resources: [Resource: ResourceCacheEntry] = [:]
  private var sidebarStates: [Resource: SidebarState] = [:]
  private var pendingDetailInvalidations = Set<ResourceDetailCacheIdentity>()
  private var pendingSessionInvalidations = Set<Resource>()
  @ObservationIgnored var onIdle: (() -> Void)?
  private var selectedTabPreferenceKey: String? {
    workspace.map { "detail.\($0.root).selectedTab" }
  }

  private var collapsedPathsPreferenceKey: String? {
    guard let workspace, let selection else { return nil }
    return "detail.\(workspace.root).\(selection.id).collapsedPaths"
  }

  init(
    service: WorkspaceService, defaults: UserDefaults,
    readCommits: RepositoryHistoryReader.ReadCommits? = nil,
    cache: (any RepositoryDetailCaching)? = nil,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
    date: @escaping @MainActor () -> Date = { Date() },
    diagnostics: RepositoryReadDiagnostics? = nil
  ) {
    self.service = service
    self.defaults = defaults
    self.now = now
    self.diskCache = cache
    self.date = date
    self.diagnostics = diagnostics
    let session = ResourceReadSession(service: service, diagnostics: diagnostics)
    readSession = session
    makeHistoryReader = {
      RepositoryHistoryReader(
        service: service, session: session, cache: cache, readCommits: readCommits,
        diagnostics: diagnostics)
    }
    presentationCache = GitBrowserPresentation(diagnostics: diagnostics)
  }

  @discardableResult func applyWorkspace(_ workspace: WorkspaceRecord?) -> Bool {
    guard self.workspace != workspace else { return false }
    let rootChanged = self.workspace?.root != workspace?.root
    let previousIdentities = resourceIdentities
    let currentIdentities = identities(in: workspace)
    let contextChanged =
      rootChanged || selection.map { previousIdentities[$0] != currentIdentities[$0] } == true
    if contextChanged {
      cancelCurrent()
      pendingRefresh = selection != nil
    } else {
      cancelPreload()
    }
    if rootChanged {
      pendingSessionInvalidations.formUnion(resources.keys)
      resources = [:]
      historyReader = makeHistoryReader()
      pendingPreload = []
      preloadScope = []
      visiblePreloadResources = []
      sidebarIndicatorsReady = false
      configurationPreload = []
      pendingSnapshots = []
      clearDetail()
    } else {
      let configured = Set(currentIdentities.keys)
      for (resource, entry) in resources
      where !configured.contains(resource)
        || previousIdentities[resource] != currentIdentities[resource]
      {
        resources.removeValue(forKey: resource)
        if let identity = entry.identity { pendingDetailInvalidations.insert(identity) }
        pendingSessionInvalidations.insert(resource)
        if preloadScope.contains(resource) {
          pendingPreload.insert(resource)
          pendingSnapshots.insert(resource)
        }
      }
      pendingPreload.formIntersection(configured)
      pendingSnapshots.formIntersection(configured)
      preloadScope.formIntersection(configured)
      if let selection, let current = currentIdentities[selection],
        current != previousIdentities[selection]
      {
        clearDetail()
      }
    }
    if rootChanged || previousIdentities != currentIdentities
      || Set(sidebarStates.keys) != Set(currentIdentities.keys)
    {
      let previousStates = sidebarStates
      sidebarStates = Dictionary(
        uniqueKeysWithValues: currentIdentities.keys.map { resource in
          let retained =
            !rootChanged && previousIdentities[resource] == currentIdentities[resource]
            ? previousStates[resource] : nil
          return (resource, retained ?? SidebarState())
        })
    }
    resourceIdentities = currentIdentities
    self.workspace = workspace
    if rootChanged {
      selectedTab =
        selectedTabPreferenceKey.flatMap { defaults.string(forKey: $0) }
        .flatMap(GitBrowserTab.init(rawValue:)) ?? .changes
      collapsedPaths = Set(
        collapsedPathsPreferenceKey.flatMap { defaults.stringArray(forKey: $0) } ?? [])
    }
    return contextChanged
  }

  func selectTab(_ tab: GitBrowserTab) {
    guard let key = selectedTabPreferenceKey, tab != selectedTab else { return }
    let leftTerminal = selectedTab == .terminal
    selectedTab = tab
    defaults.set(tab.rawValue, forKey: key)
    if leftTerminal { refresh(selection, in: workspace) }
  }

  enum RefreshTrigger { case automatic, retry, manual }

  func refresh(
    _ selection: Resource?, in workspace: WorkspaceRecord?, trigger: RefreshTrigger = .automatic
  ) {
    let changedSelection = self.selection != selection
    applyWorkspace(workspace)
    if changedSelection {
      cancelCurrent()
      pendingRefresh = false
      revalidateConfiguration = false
      self.selection = selection
      let saved = selection.flatMap { resources[$0]?.lastSuccessfulDetail?.snapshot }
      if saved != nil { diagnostics?.record("detail.memory.hit") }
      detail = saved.map(GitBrowserState.init) ?? .init()
      collapsedPaths = Set(
        collapsedPathsPreferenceKey.flatMap { defaults.stringArray(forKey: $0) } ?? [])
      updatePreloadScope(visiblePreloadResources)
    }
    guard let selection, let workspace else {
      onIdle?()
      return
    }
    if changedSelection, trigger == .automatic, active, !suspended,
      hasRecentDetailAttempt(for: selection),
      resources[selection]?.lastDetailAttemptSucceeded == true,
      resources[selection]?.lastSuccessfulDetail != nil,
      let context = resources[selection]?.detailContext,
      context.isValid(in: workspace)
    {
      diagnostics?.record("detail.selection.hit")
      onIdle?()
      return
    }
    if trigger == .manual { manualRefresh = true }
    if trigger != .automatic { userInitiatedRefresh = true }
    diagnostics?.record("detail.request.refresh")
    requestRefresh()
  }

  func activate(_ selection: Resource?, in workspace: WorkspaceRecord?) {
    guard self.selection == selection, self.workspace == workspace else {
      refresh(selection, in: workspace)
      return
    }
    guard let selection else { return }
    guard detailTask == nil else {
      diagnostics?.record("detail.activation.join")
      return
    }
    if hasRecentDetailAttempt(for: selection) {
      diagnostics?.record("detail.activation.hit")
      return
    }
    diagnostics?.record("detail.request.activation")
    requestRefresh()
  }

  private func requestRefresh() {
    guard let selection, workspace != nil else { return }
    revalidateConfiguration = true
    markInvalidated(selection)
    cancelPreload()
    startRefresh()
  }

  func setActive(_ active: Bool, refresh: Bool = true) {
    let changed = self.active != active
    self.active = active
    if !active { cancelPreload() } else if changed && refresh { activate(selection, in: workspace) }
  }

  func pause(keepingCurrentDetail: Bool = false) {
    suspended = true
    if keepingCurrentDetail, detailTask == nil, !pendingRefresh, let selection,
      let entry = resources[selection],
      entry.lastDetailAttempt != nil, entry.currentInputs != nil,
      let workspace,
      entry.detailContext?.isValid(in: workspace) == true
    {
      cancelPreload()
      return
    }
    pendingRefresh = true
    cancelCurrent()
  }

  func resume() {
    if suspended, !pendingRefresh, let selection, let workspace,
      resources[selection]?.detailContext?.isValid(in: workspace) != true
    {
      pendingRefresh = true
      revalidateConfiguration = true
    }
    suspended = false
    startRefresh()
  }

  func stop() {
    suspended = true
    clearUpdateRefresh()
    pendingRefresh = false
    cancelCurrent()
  }

  func waitForDetail() async {
    guard detailTask != nil, !Task.isCancelled else { return }
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled, detailTask != nil else {
          continuation.resume()
          return
        }
        detailWaiters[id] = continuation
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.detailWaiters.removeValue(forKey: id)?.resume() }
    }
  }

  func waitForReads() async {
    while let drain = cancellationDrain { await drain.value }
    await invalidateDiskDetails()
    await invalidateSessionReads()
  }

  func flushCache() async { await diskCache?.flush() }

  var failureForPresentation: GitBrowserFailure? {
    guard let failure = pendingFailure, active, !suspended, !detailLoading, !pendingRefresh,
      isCurrent(failure.generation, resource: failure.resource, root: failure.workspace)
    else { return nil }
    return failure
  }

  func takeFailureForPresentation() -> GitBrowserFailure? {
    guard let failure = failureForPresentation else { return nil }
    pendingFailure = nil
    resources[failure.resource, default: .init()].lastPresentedError = failure.signature
    presentedFailure = failure
    return failure
  }

  func dismissFailure() { presentedFailure = nil }

  func cache(_ state: ResourceState, comparisonChanged: Bool = false) {
    guard selection != state.resource else { return }
    if let previous = self.state(for: state.resource),
      comparisonChanged || previous.available != state.available || previous.dirty != state.dirty
    {
      invalidateComparison(for: state.resource)
    }
    updateState(state)
  }

  func setPreloadScope(in workspace: WorkspaceRecord, including included: Set<Resource>) {
    applyWorkspace(workspace)
    updatePreloadScope(included)
  }

  func activatePreload(in workspace: WorkspaceRecord, including included: Set<Resource>) {
    setPreloadScope(in: workspace, including: included)
    enqueueStatePreloads(
      preloadScope.subtracting(runningPreload), maximumAge: .seconds(10),
      revalidatingConfiguration: true)
    drainPreload()
  }

  private func updatePreloadScope(_ included: Set<Resource>) {
    guard workspace != nil else { return }
    visiblePreloadResources = included
    let previous = preloadScope
    preloadScope = included.intersection(resourceIdentities.keys)
    if let selection { preloadScope.remove(selection) }
    pendingPreload.formIntersection(preloadScope)
    pendingSnapshots.formIntersection(preloadScope)
    configurationPreload.formIntersection(preloadScope)
    if detailPreloadTask != nil, previous != preloadScope { cancelStatePreload() }
    if let runningSnapshot, !preloadScope.contains(runningSnapshot) { cancelSnapshotPreload() }
    let added = preloadScope.subtracting(previous)
    let maximumAge = Duration.seconds(30)
    enqueueStatePreloads(added, maximumAge: maximumAge, revalidatingConfiguration: false)
    pendingSnapshots.formUnion(
      added.filter {
        !isRecent(resources[$0]?.lastDetailAttempt, for: $0, maximumAge: maximumAge)
      })
  }

  private func enqueueStatePreloads(
    _ included: Set<Resource>, maximumAge: Duration, revalidatingConfiguration: Bool
  ) {
    let needed = included.filter {
      !isRecent(resources[$0]?.lastStateAttempt, for: $0, maximumAge: maximumAge)
    }
    pendingPreload.formUnion(needed)
    if revalidatingConfiguration { configurationPreload.formUnion(needed) }
    if !needed.isEmpty {
      diagnostics?.record(
        revalidatingConfiguration ? "sidebar.request.activation" : "sidebar.request.scope",
        count: needed.count)
    }
  }

  func drainPreload() {
    guard let workspace, detailTask == nil, selection == nil || !pendingRefresh,
      detailPreloadTask == nil, !suspended, active
    else { return }
    let requested = pendingPreload
    if !requested.isEmpty, snapshotPreloadTask != nil { cancelSnapshotPreload() }
    guard cancellationDrain == nil else { return }
    guard !requested.isEmpty else {
      if !pendingSnapshots.isEmpty {
        startSnapshotPreload(in: workspace)
      } else {
        comparedResources.removeAll()
        // Reveal the first batch together so a late behind arrow never shifts a change dot.
        if !visiblePreloadResources.isEmpty { sidebarIndicatorsReady = true }
      }
      return
    }
    let revalidate = !configurationPreload.isDisjoint(with: requested)
    diagnostics?.record("sidebar.read", count: requested.count)
    let token = preloadGeneration
    runningPreload = requested
    detailPreloadTask = Task(priority: .utility) {
      await invalidateSessionReads()
      guard !Task.isCancelled, preloadGeneration == token else { return }
      var comparisons: [Resource: RepositoryHistoryReader.Inputs] = [:]
      for resource in requested.intersection(configurationPreload)
      where !pendingSnapshots.contains(resource) {
        if let inputs = resources[resource]?.currentInputs {
          comparisons[resource] = inputs
        } else if state(for: resource)?.available == true {
          // A failed history read can leave a valid working tree but no comparison to check.
          pendingSnapshots.insert(resource)
        }
      }
      let result = await service.inspectStates(
        workspace, including: requested, concurrency: 6, session: readSession,
        revalidateConfiguration: revalidate, comparingTo: comparisons
      ) { @MainActor [weak self] state, comparisonChanged in
        guard let self, !Task.isCancelled, self.preloadGeneration == token,
          self.workspace?.root == workspace.root, self.preloadScope.contains(state.resource)
        else { return }
        self.cache(state, comparisonChanged: comparisonChanged)
        self.diagnostics?.record("sidebar.completed")
        self.pendingPreload.remove(state.resource)
        self.configurationPreload.remove(state.resource)
      }
      guard !Task.isCancelled, preloadGeneration == token else { return }
      for resource in requested.intersection(pendingPreload) {
        let error = MonoDeckError(
          result.reasonCode ?? "resource-unavailable",
          result.message ?? "Repository state is unavailable.", userMessage: result.userMessage)
        updateState(resource, changes: nil, error: error)
        pendingPreload.remove(resource)
        configurationPreload.remove(resource)
      }
      detailPreloadTask = nil
      runningPreload = []
      onIdle?()
    }
  }

  func cancelPreload() {
    comparedResources.removeAll()
    cancelStatePreload()
    cancelSnapshotPreload()
  }

  private func cancelStatePreload() {
    let task = detailPreloadTask
    task?.cancel()
    detailPreloadTask = nil
    runningPreload = []
    preloadGeneration += 1
    if let task { drainCancelledTask(task) }
  }

  private func cancelSnapshotPreload() {
    let task = snapshotPreloadTask
    task?.cancel()
    snapshotPreloadTask = nil
    runningSnapshot = nil
    snapshotPreloadGeneration += 1
    if let task { drainCancelledTask(task) }
  }

  private func startSnapshotPreload(in workspace: WorkspaceRecord) {
    guard snapshotPreloadTask == nil else { return }
    let token = snapshotPreloadGeneration
    snapshotPreloadTask = Task(priority: .utility) {
      defer {
        if snapshotPreloadGeneration == token {
          snapshotPreloadTask = nil
          runningSnapshot = nil
          onIdle?()
        }
      }
      await invalidateDiskDetails()
      await invalidateSessionReads()
      guard !Task.isCancelled, snapshotPreloadGeneration == token else { return }
      while let resource = pendingSnapshots.min(by: {
        let firstMissing = resources[$0]?.lastSuccessfulDetail == nil
        let secondMissing = resources[$1]?.lastSuccessfulDetail == nil
        return firstMissing == secondMissing ? $0.id < $1.id : firstMissing
      }) {
        runningSnapshot = resource
        let revision = resources[resource]?.detailRevision ?? 0
        let valid = {
          self.isPreloading(token, resource: resource, root: workspace.root, revision: revision)
        }
        diagnostics?.record("detail.preload.read")
        guard
          var result = await readResourceDetail(
            resource, in: workspace, initial: .init(),
            revalidatingConfiguration: true, isValid: valid), valid()
        else { return }
        if result.needsRefresh {
          invalidateComparison(for: resource)
          continue
        }
        if let saved = result.detail.successfulSnapshot(observedAt: date()),
          let identity = result.identity, identity.isCurrent()
        {
          await diskCache?.saveDetail(saved, for: identity)
          guard valid() else { return }
          if identity.isCurrent() {
            resources[resource, default: .init()].lastSuccessfulDetail = (
              saved, result.comparisonInputs
            )
            resources[resource]?.lastPresentedError = nil
          } else {
            pendingDetailInvalidations.insert(identity)
            resources[resource]?.lastSuccessfulDetail = nil
            resources[resource]?.identity = nil
            result.detail.changes = nil
            result.detail.changesError = MonoDeckError(
              "repository-changed", "Repository identity changed while reading.")
            await invalidateDiskDetails()
            guard valid() else { return }
          }
        }
        guard valid() else { return }
        await invalidateDiskDetails()
        guard valid() else { return }
        recordDetailAttempt(resource, result: result)
        updateState(resource, changes: result.detail.changes, error: result.detail.changesError)
        pendingSnapshots.remove(resource)
        diagnostics?.record("detail.preload.completed")
        runningSnapshot = nil
        if pendingRefresh, selection != nil {
          startRefresh()
          return
        }
      }
    }
  }

  private func isPreloading(_ token: Int, resource: Resource, root: String, revision: Int) -> Bool {
    !Task.isCancelled && snapshotPreloadGeneration == token && workspace?.root == root && active
      && !suspended
      && selection != resource && preloadScope.contains(resource)
      && (resources[resource]?.detailRevision ?? 0) == revision
  }

  func invalidate(resources affected: Set<Resource>) {
    pendingSessionInvalidations.formUnion(affected)
    invalidateStates(resources: affected)
  }

  func invalidateStates(resources affected: Set<Resource>) {
    diagnostics?.record("reads.invalidated", count: affected.count)
    for resource in affected { markInvalidated(resource) }
    let visible = affected.intersection(preloadScope)
    pendingPreload.formUnion(visible)
    configurationPreload.formUnion(visible)
    if !runningPreload.isDisjoint(with: affected) || runningSnapshot.map(affected.contains) == true
    {
      cancelPreload()
    }
    if let selection, affected.contains(selection) {
      cancelCurrent()
      revalidateConfiguration = true
    }
  }

  func invalidateComparison(for resource: Resource) {
    sidebarStates[resource]?.summary = nil
    resources[resource, default: .init()].lastDetailAttempt = nil
    resources[resource, default: .init()].detailRevision += 1
    if resource == selection {
      pendingRefresh = true
    } else if preloadScope.contains(resource) {
      pendingSnapshots.insert(resource)
    }
  }

  private func startRefresh() {
    guard detailTask == nil, !suspended, active,
      pendingRefresh || (manualRefresh && !defersFetch),
      let selection, let workspace
    else {
      return
    }
    let token = generation
    snapshotLoading = pendingRefresh
    userInitiatedRefresh = userInitiatedRefresh || pendingFailure?.userInitiated == true
    pendingFailure = nil
    detailTask = Task(priority: .userInitiated) {
      await invalidateDiskDetails()
      await invalidateSessionReads()
      guard isCurrent(token, resource: selection, root: workspace.root) else { return }
      var fetch: BranchRefreshResult?
      while active, !suspended {
        if !pendingRefresh {
          guard manualRefresh, !defersFetch, fetch == nil,
            let entry = resources[selection], let context = entry.detailContext,
            let summary = entry.summary, summary.hasRemotes,
            let repository = entry.identity?.repository
          else { break }
          await cancellationDrain?.value
          guard isCurrent(token, resource: selection, root: workspace.root) else { return }
          diagnostics?.record("detail.fetch")
          let result = await service.refreshBranches(in: context, comparing: summary)
          // A cancelled fetch may have already updated shared refs before the selection changed.
          if result.needsRefresh, self.workspace?.root == workspace.root {
            refreshComparisons(for: repository)
            startRefresh()
          }
          guard isCurrent(token, resource: selection, root: workspace.root) else { return }
          fetch = result
          continue
        }
        pendingRefresh = false
        let revalidate = revalidateConfiguration
        revalidateConfiguration = false
        snapshotLoading = true
        diagnostics?.record("detail.read")
        await readSnapshot(
          selection, in: workspace, revalidatingConfiguration: revalidate, token: token)
        guard isCurrent(token, resource: selection, root: workspace.root) else { return }
      }
      guard isCurrent(token, resource: selection, root: workspace.root) else { return }
      if let fetch, !pendingRefresh, let error = refreshFailure(fetch) {
        enqueueFailure(error, resource: selection, root: workspace.root, token: token)
      }
      detailTask = nil
      snapshotLoading = false
      if fetch != nil || (active && !defersFetch) { manualRefresh = false }
      if !pendingRefresh && !manualRefresh { userInitiatedRefresh = false }
      finishDetail()
      onIdle?()
    }
  }

  private func refreshFailure(_ fetch: BranchRefreshResult) -> MonoDeckError? {
    guard let failure = fetch.defaultError ?? fetch.remoteError else { return nil }
    var messages = [pendingFailure?.error.userMessage].compactMap { $0 }
    let sources = [
      (fetch.defaultSource, fetch.defaultError), (fetch.remoteSource, fetch.remoteError),
    ]
    for (source, error) in sources {
      guard let error else { continue }
      let message = source.map { UserMessage.context($0, error.userMessage) } ?? error.userMessage
      let issue = MonoDeckError(error.code, message)
      if source == nil || source == detail.summary?.base {
        detail.behindCommitsError = issue
      } else if source == detail.summary?.remote {
        detail.remoteBehindCommitsError = issue
      }
      if !messages.contains(message) { messages.append(message) }
    }
    return MonoDeckError(
      pendingFailure?.error.code ?? failure.code,
      messages.count == 1 ? messages[0] : .joined(messages, separator: "\n"))
  }

  private func refreshComparisons(
    for repository: RepositoryCacheIdentity,
    unlessMatching current: RepositoryHistoryReader.Inputs? = nil
  ) {
    for (resource, entry) in resources where entry.identity?.repository == repository {
      if let current {
        let alreadyRead = comparedResources.contains(resource)
        guard entry.needsComparison(with: current, alreadyRead: alreadyRead) else { continue }
      }
      invalidateComparison(for: resource)
    }
  }

  private func readSnapshot(
    _ resource: Resource, in workspace: WorkspaceRecord, revalidatingConfiguration: Bool, token: Int
  ) async {
    let readStarted = ContinuousClock.now
    let revision = resources[resource]?.detailRevision ?? 0
    let valid = { self.isCurrent(token, resource: resource, root: workspace.root) }
    guard
      let result = await readResourceDetail(
        resource, in: workspace, initial: detail,
        revalidatingConfiguration: revalidatingConfiguration, isValid: valid,
        progress: { progress in
          switch progress {
          case .showingSnapshot(let saved):
            if self.refreshingUpdateSource == nil { self.detail = saved }
          case .summaryRead: self.snapshotLoading = false
          }
        }), valid()
    else { return }
    let next = result.detail
    if result.context == nil, result.discardsSavedDetail { clearDetail() }
    if result.needsRefresh {
      markInvalidated(resource)
    }
    if revision == resources[resource]?.detailRevision {
      sidebarStates[resource]?.refreshingUpdateSource = nil
      if let saved = next.successfulSnapshot(observedAt: date()), let identity = result.identity,
        identity.isCurrent()
      {
        resources[resource, default: .init()].lastSuccessfulDetail = (
          saved, result.comparisonInputs
        )
        detail = next
        pendingFailure = nil
        resources[resource]?.lastPresentedError = nil
        await diskCache?.saveDetail(saved, for: identity)
        guard valid() else { return }
      } else {
        detail = next.displayed(fallingBackTo: resources[resource]?.lastSuccessfulDetail?.snapshot)
      }
      if revision == resources[resource]?.detailRevision {
        recordDetailAttempt(resource, result: result)
      }
    }
    snapshotLoading = false
    await invalidateDiskDetails()
    guard valid() else { return }
    updateState(
      resource, changes: next.changes, error: next.changesError, invalidated: pendingRefresh)
    diagnostics?.record("detail.completed", duration: readStarted.duration(to: .now))
    if !pendingRefresh, let error = next.readError {
      enqueueFailure(error, resource: resource, root: workspace.root, token: token)
    }
    finishDetail()
  }

  private func readResourceDetail(
    _ resource: Resource, in workspace: WorkspaceRecord, initial: GitBrowserState,
    revalidatingConfiguration: Bool, isValid: () -> Bool,
    progress: (DetailReadProgress) -> Void = { _ in }
  ) async -> DetailReadResult? {
    guard isValid() else { return nil }
    var result = DetailReadResult()
    var snapshot = initial
    var freshChanges: [FileChange]?
    do {
      if resources[resource]?.lastSuccessfulDetail == nil, let diskCache,
        let identity = try? service.detailCacheIdentity(resource, in: workspace)
      {
        let saved = await diskCache.loadDetail(for: identity)
        guard isValid() else { return nil }
        if let saved, (try? service.detailCacheIdentity(resource, in: workspace)) == identity {
          if let previous = resources[resource]?.identity, previous != identity {
            pendingDetailInvalidations.insert(previous)
          }
          resources[resource, default: .init()].identity = identity
          resources[resource, default: .init()].lastSuccessfulDetail = (saved, nil)
          snapshot = GitBrowserState(saved)
          progress(.showingSnapshot(snapshot))
        }
      }
      let started = ContinuousClock.now
      let context = try await readSession.prepare(
        resource, in: workspace,
        revalidateConfiguration: revalidatingConfiguration)
      guard isValid() else { return nil }
      diagnostics?.record("detail.prepare", duration: started.duration(to: .now))
      let identity = try ResourceDetailCacheIdentity(context: context)
      result.identity = identity
      if resources[resource]?.identity != identity { resources[resource]?.lastPresentedError = nil }
      if let previous = resources[resource]?.identity, previous != identity {
        pendingDetailInvalidations.insert(previous)
        resources[resource]?.lastSuccessfulDetail = nil
        snapshot = .init()
        result.discardsSavedDetail = true
        await invalidateDiskDetails()
        guard isValid() else { return nil }
      }
      resources[resource, default: .init()].identity = identity
      if let saved = resources[resource]?.lastSuccessfulDetail?.snapshot {
        snapshot = GitBrowserState(saved)
      } else if let diskCache {
        let saved = await diskCache.loadDetail(for: identity)
        guard isValid() else { return nil }
        if let saved, identity.isCurrent() {
          resources[resource, default: .init()].lastSuccessfulDetail = (saved, nil)
          snapshot = GitBrowserState(saved)
        }
      }
      progress(.showingSnapshot(snapshot))
      let statusStarted = ContinuousClock.now
      let state = try await service.workingState(context, visibility: .application)
      diagnostics?.record("detail.status", duration: statusStarted.duration(to: .now))
      guard isValid() else { return nil }
      freshChanges = state.changes
      let summaryStarted = ContinuousClock.now
      let summary = try await service.summary(context, workingState: state)
      diagnostics?.record("detail.summary", duration: summaryStarted.duration(to: .now))
      guard isValid() else { return nil }
      progress(.summaryRead)
      guard let history = await historyReader.compare(summary, in: context, identity: identity),
        isValid()
      else { return nil }
      guard identity.isCurrent() else {
        throw MonoDeckError("repository-changed", "Repository identity changed while reading.")
      }
      result.detail = GitBrowserState(
        summary: summary, changes: state.changes,
        uniqueCommits: history.uniqueCommits, uniqueCommitsError: history.uniqueCommitsError,
        behindCommits: history.behindCommits, behindCommitsError: history.behindCommitsError,
        remoteBehindCommits: history.remoteBehindCommits,
        remoteBehindCommitsError: history.remoteBehindCommitsError)
      if result.detail.readError != nil, let previous = resources[resource]?.lastSuccessfulDetail,
        result.detail.invalidatesFallback(previous.snapshot)
      {
        resources[resource]?.lastSuccessfulDetail = nil
        pendingDetailInvalidations.insert(identity)
      }
      result.needsRefresh = history.needsRefresh
      result.comparisonInputs = history.inputs
      result.context = context
    } catch {
      guard isValid() else { return nil }
      let error = MonoDeckError.wrap(error)
      let path = workspace.rootURL.appending(path: resource.path)
      if error.code == "origin-mismatch" || resources[resource]?.identity?.isCurrent() == false
        || !PathSafety.exists(path) || !PathSafety.exists(path.appending(path: ".git"))
      {
        if let previous = resources[resource]?.identity {
          pendingDetailInvalidations.insert(previous)
        }
        resources[resource]?.lastSuccessfulDetail = nil
        resources[resource]?.identity = nil
        result.discardsSavedDetail = true
        freshChanges = nil
      }
      result.detail = GitBrowserState(
        summaryError: error, changes: freshChanges, changesError: freshChanges == nil ? error : nil,
        uniqueCommitsError: error)
    }
    guard isValid() else { return nil }
    return result
  }

  private func enqueueFailure(_ error: MonoDeckError, resource: Resource, root: String, token: Int)
  {
    let failure = GitBrowserFailure(
      workspace: root, resource: resource, generation: token,
      error: error, keepsPreviousResult: detail.isFallback,
      userInitiated: userInitiatedRefresh)
    if let presentedFailure, presentedFailure.workspace == root,
      presentedFailure.resource == resource,
      presentedFailure.signature == failure.signature
    {
      return
    }
    guard userInitiatedRefresh || resources[resource]?.lastPresentedError != failure.signature
    else { return }
    pendingFailure = failure
  }

  private func invalidateDiskDetails() async {
    guard let diskCache else {
      pendingDetailInvalidations = []
      return
    }
    while let identity = pendingDetailInvalidations.first {
      await diskCache.invalidateDetail(for: identity)
      guard !Task.isCancelled else { return }
      pendingDetailInvalidations.remove(identity)
    }
  }

  private func invalidateSessionReads() async {
    let affected = pendingSessionInvalidations
    guard !affected.isEmpty else { return }
    await readSession.invalidate(resources: affected)
    if !Task.isCancelled { pendingSessionInvalidations.subtract(affected) }
  }

  private func clearDetail() {
    detail = .init()
  }

  private func cancelCurrent() {
    pendingFailure = nil
    manualRefresh = false
    userInitiatedRefresh = false
    let task = detailTask
    task?.cancel()
    detailTask = nil
    cancelPreload()
    generation += 1
    snapshotLoading = false
    finishDetail()
    if let task { drainCancelledTask(task) }
  }

  private func drainCancelledTask(_ task: Task<Void, Never>) {
    let previous = cancellationDrain
    let id = UUID()
    drainID = id
    let drain = Task { [weak self] in
      await previous?.value
      await task.value
      guard let self, self.drainID == id else { return }
      self.cancellationDrain = nil
      self.onIdle?()
    }
    cancellationDrain = drain
  }

  private func isCurrent(_ token: Int, resource: Resource, root: String) -> Bool {
    !Task.isCancelled && generation == token && selection == resource && workspace?.root == root
  }

  private func identities(in workspace: WorkspaceRecord?) -> [Resource: ResourceIdentity] {
    guard let workspace else { return [:] }
    let repositoryURLs = Dictionary(
      workspace.repositories.map { ($0.id, $0.url) }, uniquingKeysWith: { first, _ in first })
    return Dictionary(
      workspace.registeredResources.map { resource in
        let group = resource.groupName.flatMap { workspace.groups[$0] }
        return (
          resource,
          ResourceIdentity(
            repositoryURL: resource.repositoryID.flatMap { repositoryURLs[$0] },
            groupCreatedAt: group?.createdAt,
            groupRepositoryIDs: resource.kind == .group ? Set(group?.repositoryIDs ?? []) : nil)
        )
      }, uniquingKeysWith: { first, _ in first })
  }

  private func finishDetail() {
    let waiters = detailWaiters
    detailWaiters = [:]
    for waiter in waiters.values { waiter.resume() }
  }

  private func statusIdentity(for resource: Resource) -> [PathStamp]? {
    guard let workspace else { return nil }
    let path = workspace.rootURL.appending(path: resource.path)
    let mainWorktreeURL =
      resource.repositoryID.map(workspace.repositoryDirectoryURL)
      ?? workspace.rootURL
    return try? [path, path.appending(path: ".git"), mainWorktreeURL.appending(path: ".git")].map(
      PathStamp.init)
  }

  private func updateState(_ state: ResourceState, invalidated: Bool = false) {
    resources[state.resource, default: .init()].lastStateAttempt =
      invalidated ? nil : readAttempt(for: state.resource)
    if let sidebarState = sidebarStates[state.resource] {
      sidebarState.update(state)
    } else {
      sidebarStates[state.resource] = SidebarState(value: state)
    }
  }

  private func updateState(
    _ resource: Resource, changes: [FileChange]?, error: MonoDeckError?, invalidated: Bool = false
  ) {
    updateState(
      ResourceState(
        resource: resource, available: error == nil, dirty: changes.map { !$0.isEmpty },
        reason: error?.message, reasonMessage: error?.userMessage), invalidated: invalidated)
  }

  private func markInvalidated(_ resource: Resource) {
    resources[resource, default: .init()].lastStateAttempt = nil
    invalidateComparison(for: resource)
  }

  private func hasRecentDetailAttempt(for resource: Resource) -> Bool {
    !pendingRefresh
      && isRecent(resources[resource]?.lastDetailAttempt, for: resource, maximumAge: .seconds(10))
  }

  private func isRecent(_ attempt: ReadAttempt?, for resource: Resource, maximumAge: Duration)
    -> Bool
  {
    guard let attempt, resources[resource]?.identity?.isCurrent() != false,
      attempt.paths == statusIdentity(for: resource)
    else { return false }
    return attempt.completedAt.duration(to: now()) < maximumAge
  }

  private func readAttempt(for resource: Resource) -> ReadAttempt {
    ReadAttempt(completedAt: now(), paths: statusIdentity(for: resource))
  }

  private func recordDetailAttempt(_ resource: Resource, result: DetailReadResult) {
    let detail = result.detail
    var entry = resources[resource] ?? .init()
    entry.lastDetailAttempt = readAttempt(for: resource)
    entry.lastDetailAttemptSucceeded = detail.readError == nil
    entry.detailContext = result.context
    entry.summary = detail.summary
    resources[resource] = entry
    comparedResources.insert(resource)
    // A failed log range does not invalidate the observed branch names.
    if let inputs = result.comparisonInputs, let repository = entry.identity?.repository {
      refreshComparisons(for: repository, unlessMatching: inputs)
    }
    let comparison = detail.displayed(fallingBackTo: entry.lastSuccessfulDetail?.snapshot)
    sidebarStates[resource]?.summary = detail.summary
    sidebarStates[resource]?.behind = comparison.behindStatuses
    sidebarStates[resource]?.clearUpdateRefresh()
  }

  private struct DetailReadResult {
    var detail = GitBrowserState()
    var comparisonInputs: RepositoryHistoryReader.Inputs?
    var context: ResourceReadContext?
    var identity: ResourceDetailCacheIdentity?
    var discardsSavedDetail = false
    var needsRefresh = false
  }

  private enum DetailReadProgress {
    case showingSnapshot(GitBrowserState)
    case summaryRead
  }

  @MainActor @Observable fileprivate final class SidebarState {
    private(set) var value: ResourceState?
    var summary: GitSummary?
    var behind: [(base: String, count: Int)] = []
    var refreshingAfterUpdate = false
    var refreshingUpdateSource: String?

    init(value: ResourceState? = nil) { self.value = value }

    func clearUpdateRefresh() {
      refreshingAfterUpdate = false
      refreshingUpdateSource = nil
    }

    func update(_ state: ResourceState) {
      guard value != state else { return }
      value = state
    }
  }

  private struct ResourceCacheEntry {
    var summary: GitSummary?
    var lastStateAttempt: ReadAttempt?
    var lastDetailAttempt: ReadAttempt?
    var lastDetailAttemptSucceeded = false
    var detailContext: ResourceReadContext?
    var detailRevision = 0
    var lastSuccessfulDetail:
      (snapshot: GitDetailSnapshot, inputs: RepositoryHistoryReader.Inputs?)?
    var identity: ResourceDetailCacheIdentity?
    var lastPresentedError: GitBrowserFailure.Signature?

    var currentInputs: RepositoryHistoryReader.Inputs? {
      lastDetailAttemptSucceeded ? lastSuccessfulDetail?.inputs : nil
    }

    func needsComparison(with current: RepositoryHistoryReader.Inputs, alreadyRead: Bool) -> Bool {
      // Retry a missing base or worktree-specific history only on a new pass.
      if alreadyRead, summary?.baseOID == nil { return false }
      if current.sharedReferencesChanged(since: summary) { return true }
      // A partial read can publish different refs from the last complete snapshot.
      guard !alreadyRead, let saved = lastSuccessfulDetail else { return false }
      return current.sharedReferencesChanged(
        since: saved.snapshot.summary, historyFrom: saved.inputs)
    }
  }

  private struct ReadAttempt {
    let completedAt: ContinuousClock.Instant
    let paths: [PathStamp]?
  }

  private struct ResourceIdentity: Equatable {
    let repositoryURL: String?
    let groupCreatedAt: String?
    let groupRepositoryIDs: Set<String>?
  }

  private struct PathStamp: Equatable {
    let path: String
    let device: UInt64?
    let inode: UInt64?
    let contents: Data?

    init(_ url: URL) throws {
      path = PathSafety.canonical(url).path
      guard PathSafety.exists(url) else {
        device = nil
        inode = nil
        contents = nil
        return
      }
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      device = (attributes[.systemNumber] as? NSNumber)?.uint64Value
      inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
      contents =
        attributes[.type] as? FileAttributeType == .typeRegular ? try Data(contentsOf: url) : nil
    }
  }
}
