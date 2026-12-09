# Changelog

## [1.1.1] - 2026-12-09

### Changed

- The release skill creates local release commits on the starting branch.

### Fixed

- **Follow Remote Branch** silently skips worktrees when the matching branch is absent from `origin`.

## [1.1.0] - 2026-12-08

### Added

- Follow the default branch or the same-name remote branch from the worktrees sidebar. MonoDeck fast-forwards when possible and rebases when the remote history allows it. If conflicts occur, resolve them in the affected worktree.

### Changed

- Sync a repository's local default branch even when its main worktree has another branch checked out. MonoDeck detects changes to the default branch on `origin` automatically.
- Worktree updates skip group roots when the workspace repository has no `origin` configured.

## [1.0.0] - 2026-12-07

### Added

- Manage multiple Git repositories and worktree groups in a native macOS app.
- Review local changes and compare commits across worktrees.
- Manage repositories and worktree groups from the `mono-deck` CLI.
