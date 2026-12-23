import Foundation
import MonoDeckCore

extension OperationResult {
  var resultTableHeading: LocalizedStringResource? {
    if let branchUpdateCommand {
      return branchUpdateCommand.targetsWorktrees ? .uiWorktreeUpdateTarget : .uiRepository
    }
    guard items.count > 1, status != .confirmationRequired else { return nil }
    return switch command {
    case "repo.import": .uiRepository
    case "workspace.configuration.import": .uiResource
    case "group.edit": .uiWorktreeUpdateTarget
    default: nil
    }
  }
}

extension InterfaceText {
  func resultTitle(_ result: OperationResult, isWorkspaceMaintenance: Bool = false) -> String {
    if let command = result.branchUpdateCommand, !result.items.isEmpty, result.status != .cancelled
    {
      return string(command.title)
    }
    if isWorkspaceMaintenance, result.command == "workspace.open" {
      if result.status == .failed { return string(.resultWorkspaceMaintenanceFailed) }
      if result.status == .cancelled { return string(.resultWorkspaceMaintenanceCancelled) }
    }
    if result.command == "workspace.configuration.import", result.status == .success,
      result.items.allSatisfy({
        $0.status == .skipped && $0.data?["disposition"] == "already-exists"
      })
    {
      return string(.resultWorkspaceImportUnchanged)
    }
    if result.command == "repo.add", result.status == .failed,
      result.items.first?.data?["disposition"] == "added"
    {
      return string(.uiRepositoryAddedWithIssue)
    }
    let title: LocalizedStringResource
    if result.status == .success, result.hasWarnings {
      title = Self.resultWarningTitles[result.command] ?? .resultOperationWarnings
    } else {
      title =
        Self.resultTitles[result.command]?[result.status]
        ?? Self.defaultResultTitle(for: result.status)
    }
    return string(title)
  }

  func resultSummaryText(_ result: OperationResult) -> String? {
    guard result.resultTableHeading == nil else { return nil }
    let items = resultDisplayItems(result)
    guard items.count > 1 else { return nil }
    var counts: [String: Int] = [:]
    for item in items {
      let status: String
      if item.reasonCode == "not-processed" {
        status = "not-processed"
      } else if item.status == .success, item.hasWarning {
        status = "warning"
      } else {
        status = item.status.rawValue
      }
      counts[status, default: 0] += 1
    }
    let order = ["warning", "success", "skipped", "failed", "cancelled", "not-processed"]
    return order.compactMap { status -> String? in
      guard let count = counts[status], count > 0 else { return nil }
      let label = status == "warning" ? string(.uiWarnings) : statusText(status)
      return label + " " + number(count)
    }.joined(separator: " · ")
  }

  func resultDiagnostics(_ result: OperationResult) -> String {
    let messages = [result.message].compactMap { $0 } + result.items.compactMap(\.message)
    return Git.sanitize(messages.joined(separator: "\n"))
  }

  func resultDisplayItems(_ result: OperationResult) -> [ItemResult] {
    if result.branchUpdateCommand != nil {
      return result.items.filter {
        $0.status != .success || $0.hasWarning || !$0.effects.isEmpty
          || $0.data?["disposition"] != "up-to-date"
      }
    }
    if result.resultTableHeading != nil || result.command == "workspace.configuration.import" {
      return result.items
    }
    guard result.status != .success || result.hasWarnings else { return result.items }
    return result.items.filter { $0.status != .success || $0.hasWarning }
  }

  func resultStatus(_ item: ItemResult) -> String {
    if item.reasonCode == "not-processed" { return statusText("not-processed") }
    if item.reasonCode == "rebase-conflict" { return string(.uiRebaseConflictNeedsAttention) }
    guard let disposition = item.data?["disposition"], disposition != item.status.rawValue else {
      return statusText(item.status.rawValue)
    }
    if item.status == .failed, disposition == "added" {
      return string(.uiRepositoryAddedWithIssue)
    }
    if item.status == .success {
      let applied = item.effects.filter { $0.state == "applied" }.map(\.action)
      if disposition == "up-to-date" {
        if applied.contains("update-default-branch") { return string(.uiUpdatedDefaultBranch) }
        if applied.contains("update-refs") { return string(.uiUpdatedRemoteRefs) }
      }
      if disposition == "updated", applied.contains("fast-forward") {
        return string(.uiFastForwarded)
      }
      return statusText(disposition)
    }
    return statusText(item.status.rawValue) + " · " + statusText(disposition)
  }

  func batchStatus(_ item: ItemResult) -> String {
    if item.status == .failed, item.data?["disposition"] == "added" {
      return string(.uiAddedSetupIncomplete)
    }
    if item.status == .success {
      let actions = item.effects.filter { $0.state == "applied" }.map(\.action)
      if item.resource.kind == .workspace, actions.contains("commit-workspace-files") {
        return string(.uiConfigurationCommitted)
      }
      if actions.contains("create-worktree") { return string(.uiCreated) }
      if actions.contains("remove-record-entry") { return string(.uiOperationDeleted) }
    }
    if let code = item.reasonCode, let reason = Self.batchReasons[code],
      item.status == .skipped || item.status == .failed, item.data?["disposition"] == nil
    {
      return statusText(item.status.rawValue) + " · " + string(reason)
    }
    return resultStatus(item)
  }

  private static let batchReasons: [String: LocalizedStringResource] = [
    "repository-conflict": .uiRepositoryNameConflict,
    "duplicate-url": .uiDuplicateURL,
    "path-conflict": .uiPathConflict,
    "remote-head-unavailable": .uiDefaultBranchUnavailable,
    "authentication-failed": .uiAuthenticationFailed,
  ]

  func updateStatus(_ item: ItemResult) -> String {
    guard let skip = updateSkip(item) else { return resultStatus(item) }
    return statusText(item.status.rawValue) + " · " + string(skip.reason)
  }

  func updateSkip(_ item: ItemResult) -> UpdateSkip? {
    guard item.status == .skipped, let code = item.reasonCode else { return nil }
    return Self.updateSkips[code]
  }

  struct UpdateSkip {
    let reason: LocalizedStringResource
    let detail: LocalizedStringResource
    let advice: LocalizedStringResource
  }

  func resultMessage(_ item: ItemResult, overallMessage: String?) -> String? {
    guard let raw = item.message, !raw.isEmpty,
      ![overallMessage, item.status.rawValue, item.data?["disposition"]].contains(raw)
    else { return nil }
    if item.userMessage == nil, item.status == .success, let data = item.data,
      data["warning-code"] == "branch-behind-base", let branch = data["reused-branch"],
      let base = data["comparison-base"], let value = data["behind-count"], let count = Int(value)
    {
      return message(
        .branchReuseBehind(branch, count, base, isWorkspace: item.resource.kind == .group))
    }
    return message(item)
  }

  func effectSummaries(_ item: ItemResult, workspace: String?) -> [String] {
    let fullPath = workspace.map {
      URL(fileURLWithPath: $0).appending(path: item.resource.path).path
    }
    let separator = locale == .simplifiedChinese ? "；" : "; "
    return Dictionary(grouping: item.effects, by: \.state).sorted { $0.key < $1.key }.map {
      state, effects in
      let actions = effects.map { effect in
        let repeatsPath =
          !effect.action.hasSuffix("-branch")
          && (effect.target == item.resource.path || effect.target == fullPath)
        let action = statusText(effect.action)
        return repeatsPath ? action : string(.messageContext(action, effect.target))
      }
      return string(.messageContext(statusText(state), actions.joined(separator: separator)))
    }
  }

  private static let updateSkips: [String: UpdateSkip] = [
    "rebase-merges": .init(
      reason: .uiUpdateSkipMergesReason,
      detail: .uiUpdateSkipMergesDetail, advice: .uiUpdateSkipMergesAdvice),
    "require-force-push": .init(
      reason: .uiUpdateSkipForcePushReason,
      detail: .uiUpdateSkipForcePushDetail, advice: .uiUpdateSkipForcePushAdvice),
    "unrelated-histories": .init(
      reason: .uiUpdateSkipUnrelatedReason,
      detail: .uiUpdateSkipUnrelatedDetail, advice: .uiUpdateSkipUnrelatedAdvice),
    "path-conflict": .init(
      reason: .uiUpdateSkipProtectedPathsReason,
      detail: .uiUpdateSkipProtectedPathsDetail, advice: .uiUpdateSkipProtectedPathsAdvice),
    "ignored-files-at-risk": .init(
      reason: .uiUpdateSkipIgnoredFilesReason,
      detail: .uiUpdateSkipIgnoredFilesDetail, advice: .uiUpdateSkipIgnoredFilesAdvice),
    "working-tree-dirty": .init(
      reason: .uiUpdateSkipDirtyReason, detail: .uiUpdateSkipDirtyDetail,
      advice: .uiUpdateSkipDirtyAdvice),
    "git-operation-in-progress": .init(
      reason: .uiUpdateSkipInProgressReason, detail: .uiUpdateSkipInProgressDetail,
      advice: .uiUpdateSkipInProgressAdvice),
    "detached-head": .init(
      reason: .uiUpdateSkipDetachedReason, detail: .uiUpdateSkipDetachedDetail,
      advice: .uiUpdateSkipDetachedAdvice),
    "branch-in-use": .init(
      reason: .uiUpdateSkipBranchInUseReason, detail: .uiUpdateSkipBranchInUseDetail,
      advice: .uiUpdateSkipBranchInUseAdvice),
    "remote-unavailable": .init(
      reason: .uiUpdateSkipRemoteReason, detail: .uiUpdateSkipRemoteDetail,
      advice: .uiUpdateSkipRemoteAdvice),
    "worktree-changed": .init(
      reason: .uiUpdateSkipChangedReason, detail: .uiUpdateSkipChangedDetail,
      advice: .uiUpdateSkipChangedAdvice),
    "resource-missing": .init(
      reason: .uiUpdateSkipDirectoryReason, detail: .uiUpdateSkipDirectoryDetail,
      advice: .uiUpdateSkipDirectoryAdvice),
    "local-branch-missing": .init(
      reason: .uiUpdateSkipLocalBranchReason, detail: .uiUpdateSkipLocalBranchDetail,
      advice: .uiUpdateSkipLocalBranchAdvice),
    "not-fast-forward": .init(
      reason: .uiUpdateSkipFastForwardReason, detail: .uiUpdateSkipFastForwardDetail,
      advice: .uiUpdateSkipFastForwardAdvice),
  ]

  private static let resultTitles: [String: [OperationStatus: LocalizedStringResource]] = [
    "repo.add": [
      .success: .resultRepoAddSuccess,
      .failed: .resultRepoAddFailed,
      .cancelled: .resultRepoAddCancelled,
    ],
    BranchUpdateCommand.syncDefaultBranch.rawValue: [
      .success: .resultRepoUpdateSuccess,
      .partialSuccess: .resultRepoUpdatePartialSuccess,
      .failed: .resultRepoUpdateFailed,
      .skipped: .resultRepoUpdateSkipped,
      .cancelled: .resultRepoUpdateCancelled,
      .confirmationRequired: .resultRepoUpdateConfirmationRequired,
    ],
    BranchUpdateCommand.followDefaultBranch.rawValue: [
      .success: .resultWorktreeUpdateComplete,
      .partialSuccess: .resultWorktreeUpdatePartial,
      .failed: .resultWorktreeUpdateFailed,
      .skipped: .resultWorktreeUpdateSkipped,
      .cancelled: .resultWorktreeUpdateCancelled,
    ],
    BranchUpdateCommand.followRemoteBranch.rawValue: [
      .success: .resultWorktreePullComplete,
      .partialSuccess: .resultWorktreePullPartial,
      .failed: .resultWorktreePullFailed,
      .skipped: .resultWorktreePullSkipped,
      .cancelled: .resultWorktreePullCancelled,
    ],
    "repo.delete": [
      .success: .resultRepoDeleteSuccess,
      .partialSuccess: .resultRepoDeletePartialSuccess,
      .failed: .resultRepoDeleteFailed,
      .skipped: .resultRepoDeleteSkipped,
      .cancelled: .resultRepoDeleteCancelled,
      .confirmationRequired: .uiDeleteRepository,
    ],
    "repo.import": [
      .success: .resultRepoImportSuccess,
      .partialSuccess: .resultRepoImportPartialSuccess,
      .failed: .resultRepoImportFailed,
      .skipped: .uiNoRepositoriesWereAdded,
      .cancelled: .resultRepoImportCancelled,
      .confirmationRequired: .resultRepoImportConfirmationRequired,
    ],
    "workspace.configuration.import": [
      .success: .resultWorkspaceImportSuccess,
      .partialSuccess: .resultWorkspaceImportPartialSuccess,
      .failed: .resultWorkspaceImportFailed,
      .skipped: .resultWorkspaceImportSkipped,
      .cancelled: .resultWorkspaceImportCancelled,
      .confirmationRequired: .resultWorkspaceImportConfirmationRequired,
    ],
    "workspace.open": [
      .success: .resultWorkspaceOpenSuccess,
      .partialSuccess: .resultWorkspaceOpenPartialSuccess,
      .failed: .resultWorkspaceOpenFailed,
      .cancelled: .resultWorkspaceOpenCancelled,
    ],
    "group.create": [
      .success: .resultGroupCreateSuccess,
      .partialSuccess: .resultGroupCreatePartialSuccess,
      .failed: .resultGroupCreateFailed,
      .skipped: .resultGroupCreateSkipped,
      .cancelled: .resultGroupCreateCancelled,
      .confirmationRequired: .resultGroupCreateConfirmationRequired,
    ],
    "group.edit": [
      .success: .resultGroupEditSuccess,
      .partialSuccess: .resultGroupEditPartialSuccess,
      .failed: .resultGroupEditFailed,
      .skipped: .resultGroupEditSkipped,
      .cancelled: .resultGroupEditCancelled,
      .confirmationRequired: .resultGroupEditConfirmationRequired,
    ],
    "group.delete": [
      .success: .resultGroupDeleteSuccess,
      .partialSuccess: .resultGroupDeletePartialSuccess,
      .failed: .resultGroupDeleteFailed,
      .skipped: .resultGroupDeleteSkipped,
      .cancelled: .resultGroupDeleteCancelled,
      .confirmationRequired: .uiDeleteWorktreeGroup,
    ],
    "group.member.delete": [
      .success: .resultMemberDeleteSuccess,
      .partialSuccess: .resultMemberDeletePartialSuccess,
      .failed: .resultMemberDeleteFailed,
      .skipped: .resultMemberDeleteSkipped,
      .cancelled: .resultMemberDeleteCancelled,
      .confirmationRequired: .uiDeleteMemberWorktree,
    ],
    "cli.install": [
      .success: .resultCliInstallSuccess,
      .failed: .resultCliInstallFailed,
      .cancelled: .resultCliInstallCancelled,
    ],
  ]

  private static let resultWarningTitles: [String: LocalizedStringResource] = [
    BranchUpdateCommand.syncDefaultBranch.rawValue: .resultRepoUpdateWarnings,
    "repo.delete": .resultRepoDeleteWarnings,
    "repo.import": .resultRepoImportWarnings,
    "workspace.configuration.import": .resultWorkspaceImportWarnings,
    "group.create": .resultGroupCreateWarnings,
    "group.edit": .resultGroupEditWarnings,
    "group.delete": .resultGroupDeleteWarnings,
    "group.member.delete": .resultMemberDeleteWarnings,
  ]

  private static func defaultResultTitle(for status: OperationStatus) -> LocalizedStringResource {
    switch status {
    case .success: .resultOperationSuccess
    case .partialSuccess: .resultOperationPartialSuccess
    case .failed: .resultOperationFailed
    case .skipped: .resultOperationSkipped
    case .cancelled: .resultOperationCancelled
    case .confirmationRequired: .resultOperationConfirmationRequired
    }
  }
}
