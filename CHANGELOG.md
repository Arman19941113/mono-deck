# Changelog

## [1.4.0] - 2026-12-31

### Added

- Split a terminal pane to the right with **⌘D** or down with **⌘⇧D**. New panes inherit the shell’s current directory when available. The **Terminal** badge counts panes running foreground tasks.
- Sidebar arrows flag checkouts behind the default branch or the same-named branch on `origin`. Press **⌘R** to fetch both branches for the selected checkout without changing local branches or files.
- Open a checkout in **Orca** from the toolbar. MonoDeck registers it with Orca if needed.

### Changed

- **Branch updates now act on the checked-out branch**, including in repositories. To update the local default branch, check it out first. Choose the default or same-named branch on `origin` as the source for one checkout, a group, or a whole sidebar section.
- Updates fast-forward when possible and may rebase diverged branches if a force push can be avoided. Resolve or abort a conflicted rebase in the affected worktree. Cancelling a batch leaves completed updates in place.
- **Quitting or restarting now stops foreground terminal tasks without confirmation.** Detached jobs may keep running.
- The workspace home guides you through adding your first repository. The window title follows your selection, and batch results show each item’s status.
- Large change lists load in batches, and long commit histories scroll more smoothly.

### Fixed

- The sidebar divider stays adjustable at the minimum window width.

## [1.3.1] - 2026-12-18

### Changed

- Branch update results now show counts by status and explain why updates were skipped. Click a skipped result for a suggested next step. Expand **Details** to see branch names, paths, and Git output.

## [1.3.0] - 2026-12-16

### Added

- A green pulse in the sidebar marks a running foreground terminal task. Click it to open the terminal or expand the group.
- Press **⌘⌥←** or **⌘⌥→** to cycle through visible items in the current sidebar section.

### Changed

- When you quit or restart, MonoDeck now asks for confirmation only for foreground terminal tasks. Background jobs may also stop without warning.
- Deletion previews distinguish removing workspace entries from deleting files and branches. Operation results show which changes remain after a failure or cancellation.

### Fixed

- Clearing foreground terminal output now moves the cursor to the top when it rests on a trailing blank line.

## [1.2.0] - 2026-12-13

### Added

- Open **Terminal** in Git Browser to start a shell in the selected checkout. Each session keeps running as you switch tabs or checkouts in the same workspace.
- MonoDeck lists affected sessions before you switch workspaces or delete worktrees. When you quit or restart, it asks for confirmation if tasks are running or paused.

### Changed

- **Changes** and **Commits** now have separate tabs with counts. Each list keeps its scroll position while you browse the same checkout. Leaving **Terminal** refreshes Git details.
- MonoDeck remembers the last tab for each workspace. If you reopen the app on **Terminal**, it starts a new shell.
- You can now resize the main window down to 800 × 600 points.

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
