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
    default: throw Git.failure("merge-base", result)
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
}

struct RepositoryUpdateContext: Sendable {
  let directory: RepositoryDirectory
  let gitDirectory: RepositoryDirectory
  init(path: URL) throws {
    directory = try RepositoryDirectory(path)
    gitDirectory = try RepositoryDirectory(path.appending(path: ".git"))
  }

  func validateIdentity() throws {
    do {
      try directory.validate()
      try gitDirectory.validate()
    } catch { throw MonoDeckError("repository-changed", .repositoryChangedDuringUpdate) }
  }
}
