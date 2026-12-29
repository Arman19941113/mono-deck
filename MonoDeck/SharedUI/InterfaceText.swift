import Foundation
import MonoDeckCore

struct InterfaceText {
  let locale: AppLocale

  func string(_ resource: LocalizedStringResource) -> String {
    var resource = resource
    resource.locale = locale.locale
    return String(localized: resource)
  }

  func number(_ value: Int) -> String { value.formatted(.number.locale(locale.locale)) }

  func disclosureLabel(_ name: String, expanded: Bool) -> LocalizedStringResource {
    var label: LocalizedStringResource = expanded ? .uiCollapseItem(name) : .uiExpandItem(name)
    label.locale = locale.locale
    return label
  }

  func message(_ error: Error) -> String {
    if let issue = error as? WorkspaceActionIssue { return string(issue.message) }
    return message(MonoDeckError.wrap(error).userMessage)
  }

  func message(_ item: ItemResult) -> String {
    guard let value = item.userMessage ?? item.message.map(UserMessage.diagnostic) else {
      return ""
    }
    return message(value)
  }

  func message(_ result: OperationResult) -> String {
    guard let value = result.userMessage ?? result.message.map(UserMessage.diagnostic) else {
      return ""
    }
    return message(value)
  }

  func baseBranchHelp(_ summary: GitSummary) -> String {
    guard let overview = summary.baseMessage.map(message), !overview.isEmpty else {
      return summary.baseError ?? ""
    }
    guard let diagnostic = summary.baseError, !diagnostic.isEmpty, diagnostic != overview else {
      return overview
    }
    return overview + "\n\n" + diagnostic
  }

  func fileStatusHelp(_ change: FileChange, staged: Bool) -> String? {
    let code = staged ? change.index : change.workingTree
    let status: String
    switch code {
    case " ", ".": return nil
    case _ where change.conflict: status = string(.uiGitConflictStatus(code))
    case "A": status = string(.uiFileAdded)
    case "C": status = string(.uiCopied)
    case "R": status = string(.uiRenamed)
    case "M": status = string(.uiModified)
    case "T": status = string(.uiTypeChanged)
    case "D": status = string(.uiDeleted)
    case "?": status = string(.uiUntracked)
    default: status = string(.uiUnknown(code))
    }
    return string(.messageContext(string(staged ? .uiStaged : .uiUnstaged), status))
  }

  func phaseText(_ phase: OperationPhase) -> String {
    let label: LocalizedStringResource =
      switch phase {
      case .openingWorkspace: .uiOpeningWorkspace
      case .checkingRepository: .uiCheckingRepository
      case .cloning: .uiCloning
      case .saving: .uiSaving
      case .cleaningUp: .uiCleaningUp
      case .updatingFromDefaultBranch: .uiUpdatingFromDefaultBranch
      case .updatingFromMatchingRemoteBranch: .uiUpdatingFromMatchingRemoteBranch
      case .importingRepositories: .uiImportingRepositories
      case .scanningRepositories: .uiScanningLocalRepositories
      case .creatingGroupRootWorktree: .uiCreatingGroupRootWorktree
      case .creating: .uiCreating
      case .deleting: .uiDeleting
      case .added: .uiAdded
      case .created: .uiCreated
      case .deleted: .uiOperationDeleted
      }
    return string(label)
  }

  func statusText(_ value: String) -> String {
    Self.statusLabels[value].map(string) ?? value
  }

  private static let statusLabels: [String: LocalizedStringResource] = [
    "success": .uiCompleted, "partial-success": .uiPartiallyCompleted,
    "failed": .uiFailed2, "skipped": .uiSkipped2, "cancelled": .uiCancelled,
    "confirmation-required": .uiConfirmationRequired,
    "not-processed": .uiNotProcessed,
    "added": .uiAdded, "already-exists": .uiAlreadyExists, "updated": .uiUpdated,
    "rebased": .uiRebased, "up-to-date": .uiUpToDate,
    "update-ignore": .uiUpdatedGitignore, "git-init": .uiInitializedGit,
    "install-skill": .uiInstalledWorkflowSkill,
    "commit-workspace-files": .uiCommittedWorkspaceFiles,
    "install-cli": .uiInstalledCLI,
    "stash-workspace": .uiStashedWorkspaceChanges,
    "restore-workspace": .uiRestoredWorkspaceChanges,
    "discard-workspace-file-changes": .uiDiscardedManagedFileChanges,
    "create-directory": .uiCreatedDirectory, "save-workspace-record": .uiSavedWorkspaceRecord,
    "clone": .uiClone, "create-worktree": .uiCreateWorktree, "create-branch": .uiCreateBranch,
    "remove-worktree": .uiRemoveWorktree, "remove-record-entry": .uiRemoveRecordEntry,
    "delete-branch": .uiDeleteBranch,
    "move-to-trash": .uiMoveTrash, "update-refs": .uiUpdateRefs, "fast-forward": .uiFastForward,
    "update-default-branch": .uiUpdatedDefaultBranch, "rebase": .uiRebase,
    "applied": .uiApplied, "paused": .uiPaused, "reverted": .uiReverted,
    "unknown": .uiUnconfirmed,
    "Agent": .uiAgent, "Git GUI": .uiGitGUI, "Editor": .uiEditor, "Terminal": .uiTerminal,
  ]
}
