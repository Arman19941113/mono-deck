import Foundation
import MonoDeckCore

enum WorkspaceActionIssue: Error {
  case noWorkspace, preparing, maintenanceFailed, recordUnavailable, busy, cancelling, quitting
  case workspaceChanged, noRepositories, targetUnavailable
  case directoryMissing(String)
  case directoryUnreadable(String)
  case orcaOpenAfterAddFailed(String)

  var message: LocalizedStringResource {
    switch self {
    case .noWorkspace: .actionNoWorkspace
    case .preparing: .actionPreparing
    case .maintenanceFailed: .actionMaintenanceFailed
    case .recordUnavailable: .actionRecordUnavailable
    case .busy: .actionBusy
    case .cancelling: .actionCancelling
    case .quitting: .actionQuitting
    case .workspaceChanged: .actionWorkspaceChanged
    case .noRepositories: .actionNoRepositories
    case .targetUnavailable: .actionTargetUnavailable
    case .directoryMissing(let path): .actionDirectoryMissing(path)
    case .directoryUnreadable(let path): .actionDirectoryUnreadable(path)
    case .orcaOpenAfterAddFailed(let detail): .actionOrcaOpenAfterAddFailed(detail)
    }
  }
}

func checkActionDirectory(_ directory: URL) throws {
  guard PathSafety.exists(directory) else {
    throw WorkspaceActionIssue.directoryMissing(directory.path)
  }
  try PathSafety.directory(directory)
  guard FileManager.default.isReadableFile(atPath: directory.path),
    FileManager.default.isExecutableFile(atPath: directory.path)
  else {
    throw WorkspaceActionIssue.directoryUnreadable(directory.path)
  }
}
