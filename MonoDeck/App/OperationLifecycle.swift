import Foundation
import MonoDeckCore
import Observation

@MainActor @Observable
final class OperationLifecycle {
  enum Kind { case workspace, management, setup }
  private(set) var kind: Kind?
  private(set) var branchUpdate: BranchUpdate?
  private(set) var cancelling = false
  private(set) var progress: OperationProgress?
  private(set) var task: Task<Void, Never>?
  private var generation = 0
  @ObservationIgnored var onBusyChange: ((Bool) -> Void)?
  private var cancellationAllowed = true
  var busy: Bool { kind != nil }
  var canCancel: Bool { busy && cancellationAllowed && !cancelling }

  func begin(_ kind: Kind, cancellable: Bool = true, branchUpdate: BranchUpdate? = nil) -> Int? {
    guard !busy else { return nil }
    generation += 1
    cancellationAllowed = cancellable
    self.kind = kind
    self.branchUpdate = branchUpdate
    cancelling = false
    progress = branchUpdate?.initialProgress
    onBusyChange?(true)
    return generation
  }

  func attach(_ task: Task<Void, Never>?, to generation: Int) {
    guard isCurrent(generation) else { return }
    self.task = task
    if cancelling { task?.cancel() }
  }

  func report(_ progress: OperationProgress, for generation: Int) {
    guard isCurrent(generation) else { return }
    // Batch progress callbacks can reach the main actor out of order.
    if branchUpdate != nil {
      guard progress.completed >= (self.progress?.completed ?? 0) else { return }
      // Finished members still show the previous comparison until the batch releases reads.
      branchUpdate?.startedResources.formUnion(progress.activeResources)
    }
    self.progress = progress
  }

  func isCurrent(_ generation: Int) -> Bool { self.generation == generation && busy }

  func cancel() {
    guard canCancel else { return }
    cancelling = true
    task?.cancel()
  }

  func finish(_ generation: Int) {
    guard self.generation == generation else { return }
    kind = nil
    branchUpdate = nil
    cancelling = false
    progress = nil
    task = nil
    onBusyChange?(false)
  }
}

struct BranchUpdate {
  let command: BranchUpdateCommand
  let target: BranchUpdateTarget
  var startedResources = Set<Resource>()

  func source(in summary: GitSummary) -> String? {
    target.source(for: command, fallback: summary)
  }

  var sidebarScope: BranchUpdateScope {
    // A root-only update from Git Browser shares the group row with the batch action.
    if case .single(let resource) = target.scope { return .init(row: resource) }
    return target.scope
  }

  var initialProgress: OperationProgress {
    if case .single(let resource) = target.scope {
      return .init(resource.path, command.phase, total: 1, activeResources: [resource])
    }
    let total = target.record.map { target.scope.targets(in: $0).count } ?? 0
    return .init("", command.phase, total: total)
  }
}
