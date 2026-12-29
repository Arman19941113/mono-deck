# MonoDeck

**English** | [简体中文](README_CN.md)

MonoDeck is a native macOS app that helps you manage multiple Git repositories in one workspace and group worktrees across repositories by task.

Suppose your team is adding in-store pickup while fixing an overselling bug. Both tasks affect the order and inventory services. The pickup feature also affects the storefront, and the fix requires changes to the payment service. A worktree group for each task shows you which repositories are involved and where they overlap.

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
2. Right-click **repositories** and choose **Add Repository**. Enter a Git URL or import local repositories. MonoDeck clones each repository from its remote.
3. Right-click **worktrees** and choose **Create Worktree Group**. Name the group and select repositories. The branch defaults to the group name. MonoDeck reuses an available local branch with that name.
4. Select a worktree in the sidebar. Review **Changes** and **Commits**, run commands in **Terminal**, or open an external tool from the toolbar.

![MonoDeck workspace overview](./.github/assets/worktree-changes.png)

## Update branches

Update **the checked-out branch** in each worktree from the selected remote branch.

| Action | Update source on `origin` | Repository or member menu example |
| --- | --- | --- |
| **Update from Default Branch** | The remote default branch | **Update from origin/main** |
| **Update from Matching Remote Branch** | The branch matching the current branch name, regardless of upstream | **Update from origin/feature-store-pickup** |

![MonoDeck branch update menu](./.github/assets/update-branches-menu.png)

### Update scope

Right-click a sidebar item to choose the scope. The **Actions** menu uses the current selection.

| Sidebar item | Worktrees included |
| --- | --- |
| Repository or group member | That worktree only |
| Group | The group root worktree and all members |
| **repositories** heading | All registered main worktrees |
| **worktrees** heading | All group roots and members, including collapsed groups |

### Update rules and risks

- Branch updates require a clean worktree, a checked-out local branch, and no Git operation in progress.
- MonoDeck fast-forwards when possible and attempts a rebase if the branches diverge. It skips the worktree if the branches have no common ancestor or the rebase would replay merge commits.
- Before rebasing, MonoDeck checks whether pushing to the same-named branch on `origin` would require a force push. It rebases only if it confirms that the branch is absent or that the update source already contains its tip.
- A rebase conflict pauses only the affected worktree. The rest of the batch continues. Resolve the conflict in that worktree.
- **Actions → Cancel Branch Update** skips queued worktrees. A fast-forward or rebase in progress may still finish. Completed changes remain in place.

## Workspace structure

`repositories/` holds each repository’s main worktree. `worktrees/` groups linked worktrees by task.

```text
example-workspace/
├── .agents/skills/             # Shared skills
├── repositories/
│   ├── order-service/
│   └── storefront-web/
├── worktrees/
│   └── feature-checkout/       # Worktree group
│       ├── order-service/
│       └── storefront-web/
└── AGENTS.md                   # Shared instructions
```

To share a workspace configuration, export or import it as YAML in Settings.

## CLI and agents

Run commands from the workspace root, or start your agent there and ask it to create a worktree group using `$mono-deck-workflow`.

```bash
mono-deck workspace tree
mono-deck group create feature-refunds --repo order-service --repo storefront-web
```

## Usage notes

- Deleting a worktree or group permanently removes the affected worktrees and their current local branches. Uncommitted changes are lost and unmerged commits may be lost.
- Deleting a repository removes its worktrees and their current local branches across all groups before moving the local clone to the Trash.
- Check results after cancellation or failure. Completed changes may remain.
- Creating a member worktree requires a starting commit without Git submodules.

### Workspace files and automatic commits

MonoDeck may automatically commit the entire `.gitignore`, including your edits, and the bundled `mono-deck-workflow` skill. Opening or reloading the workspace overwrites edits to that skill. Keep custom workflows in a separate skill.

---

[Glossary](GLOSSARY.md) · [Development guide](DEVELOPMENT.md) · [Changelog](CHANGELOG.md)
