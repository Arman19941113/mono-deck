# MonoDeck

**English** | [简体中文](README_CN.md)

MonoDeck is a native macOS app that groups Git worktrees by task across multiple repositories.

![MonoDeck workspace home](./.github/assets/workspace-home.png)

## Download and install

Requires Apple Silicon and macOS 26.5 or later. Download the DMG from [Releases](../../releases) and drag `MonoDeck.app` into Applications.

<details>
<summary>If macOS blocks MonoDeck</summary>

The app is ad hoc signed and not notarized by Apple. If quarantine blocks it, run this command only if you trust the download source, then reopen the app.

```bash
xattr -dr com.apple.quarantine /Applications/MonoDeck.app
```

</details>

## Getting started

1. Launch MonoDeck, install the CLI when prompted, and choose a **workspace**. An empty directory works for your first workspace.
2. Click **Add Repository** and enter a Git URL or import local repositories. MonoDeck clones each repository from its remote.
3. Click **Create Worktree Group**, name the group, and select repositories. The branch defaults to the group name. MonoDeck reuses an available local branch with that name.
4. Select a worktree in the sidebar. Review **Changes** and **Commits**, run commands in **Terminal**, or open an external tool from the toolbar.

![MonoDeck workspace overview](./.github/assets/worktree-changes.png)

## Update branches

| Sidebar action | What it does |
| --- | --- |
| **Sync Default Branch** | Fast-forwards the local branch that shares the remote default branch’s name. |
| **Follow Default Branch** | Updates the current branch from the remote default branch. Rebases only if you can still push without force. |
| **Follow Remote Branch** | Updates the current branch from its same-name remote branch. Rebases on divergence and skips missing branches. |

Both follow actions require a clean worktree, a local branch, and no Git operation in progress. Resolve conflicts and continue the rebase, or abort it. See [update rules](GLOSSARY.md#operations-and-boundaries).

## Workspace structure

`repositories/` holds each repository’s main worktree. Under `worktrees/`, each task group contains one linked worktree per selected repository.

```text
example-workspace/
├── .agents/skills/             # Shared skills
├── repositories/
│   ├── order-service/
│   └── storefront-web/
└── worktrees/
    └── feature-checkout/       # Worktree group
        ├── order-service/
        └── storefront-web/
```

Expand a group in the sidebar to see its member worktrees.

## CLI and agents

Run commands from the workspace root, or start your agent there and ask it to create a worktree group using `$mono-deck-workflow`.

```bash
mono-deck workspace tree
mono-deck group create feature-refunds --repo order-service --repo storefront-web
```

## Usage notes

- Deleting a worktree or group permanently removes the affected worktrees and their current local branches. Uncommitted changes are lost and unmerged commits may be lost. Deleting a repository removes its worktrees and their current local branches across all groups before moving the local clone to the Trash.
- Check results after cancellation or failure. Completed changes may remain.
- Closing a pane, switching workspaces, or deleting a checkout closes the affected terminals. Quitting or restarting MonoDeck closes all built-in terminals.
- Creating a member worktree requires a starting commit without Git submodules.
- Share workspace configurations by exporting or importing YAML in Settings.

### Workspace files and automatic commits

MonoDeck may automatically commit the entire `.gitignore`, including your edits, and the bundled `mono-deck-workflow` skill. Opening or reloading the workspace overwrites edits to that skill. Keep custom workflows in a separate skill.

[Glossary](GLOSSARY.md) · [Development guide](DEVELOPMENT.md) · [Changelog](CHANGELOG.md)
