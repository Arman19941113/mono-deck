# MonoDeck

**English** | [简体中文](README_CN.md)

MonoDeck is a native macOS app for managing multiple repositories in one workspace, coordinating tasks across them, and building AI workflows tailored to your projects.

## Download and install

MonoDeck requires an Apple Silicon Mac running macOS 26.5 or later. On the GitHub repository home page, open [Releases](../../releases), download the DMG, and drag `MonoDeck.app` into Applications.

The app in the DMG has an ad hoc signature and ships without Apple notarization. If macOS blocks the app because of its quarantine attribute, make sure you trust the download source. You can then run the following command and try opening MonoDeck again.

```bash
xattr -dr com.apple.quarantine /Applications/MonoDeck.app
```

## Features

- Add and update repositories in batches. Create, edit, and clean up worktree groups.
- Review local changes, compare commits, and run commands in the built-in terminal. Open external tools from the toolbar.
- AI agents can manage repositories and groups using the `mono-deck` CLI and the `mono-deck-workflow` skill.

## Workspace structure

A workspace contains shared files, member repositories, and task worktree groups. Each group brings together worktrees from the repositories needed for a task.

```text
example-workspace/               # Workspace
├── .agents/
│   └── skills/                  # Shared skills
├── docs/                        # Shared project documentation
├── repositories/
│   ├── order-service/           # Member repository
│   └── storefront-web/          # Member repository
├── worktrees/
│   └── feature-checkout/        # Task worktree group
│       ├── order-service/       # Task member worktree
│       └── storefront-web/      # Task member worktree
└── AGENTS.md                    # Workspace instructions for agents
```

Shared prompts, skills, and project documentation live at the workspace root, which is the workspace repository's main worktree. Each group root is a linked worktree of that repository. Each member repository has its own main worktree under `repositories/`. The worktrees inside each task group are linked worktrees of their respective member repositories.

![MonoDeck workspace with a task worktree group, local changes, and unique commits](./.github/assets/1-workspace-overview.png)

## Getting started

1. Launch MonoDeck and follow the setup prompts to install the CLI and choose a workspace directory. For your first workspace, you can use a dedicated empty directory.
2. In **Add Repository**, enter a repository URL or use the **Import** menu to scan for local repositories. MonoDeck uses your local Git credentials to clone each repository from its remote.
3. Choose **Create Worktree Group** and select the repositories you need for the task. Pick a group name that works as both a single directory name and a Git branch name, such as `feature-checkout`. The initial branch takes the group name by default. You can also enter a branch name such as `feature/checkout`. MonoDeck creates the group from local Git refs and reuses a local branch with the chosen name if one is available. The same initial branch name and selection rules apply when you add members later.

   ![Worktree group creation dialog with a group name, an initial branch, and two selected repositories](./.github/assets/2-create-worktree-group.png)

4. Select a repository, group, or member. Use the toolbar to open its directory in an installed agent, editor, terminal, or Git tool.

   Click an empty area of the sidebar to return to the workspace home page. From there, you can open the workspace root in an external tool.

5. Review changed files in **Changes** and commits unique to the checkout in **Commits**. Each tab shows its count. The branch summary shows how many commits the checkout is behind. Both commit counts use the locally recorded remote default branch as the base.

   Switching tabs keeps your place in each list until you select another checkout. Press `⌘R` to refresh Git details from any tab.

   Select **Terminal** to run commands in the current checkout. Your session stays open when you switch tabs or checkouts in the same workspace.

   A green pulse icon in the sidebar marks a running foreground task. Click it to open the terminal or expand the group.

   When you quit, MonoDeck asks for confirmation only for foreground tasks. Background tasks may also stop. Switching workspaces or deleting a checkout ends affected sessions and their background tasks after confirmation.

6. Choose an update action in the sidebar.

   | Action | Commit source | Update target | Strategy |
   | --- | --- | --- | --- |
   | `repositories` · **Sync Default Branch** | Remote default branch | Local branch with the same name as the default branch | Fast-forward only. |
   | `worktrees` · **Follow Default Branch** | Remote default branch | Currently checked-out branch | Fast-forward when possible. On divergence, rebase only if you can still push without force afterward. |
   | `worktrees` · **Follow Remote Branch** | Same-name remote branch | Currently checked-out branch | Fast-forward when possible and rebase on divergence. Skip branches with no remote counterpart. |

   Both follow actions require a clean worktree with a local branch checked out and no Git operation in progress. If a rebase hits conflicts, open the worktree listed in the results to resolve the conflicts and continue the rebase, or abort it. See the [branch update rules](GLOSSARY.md#operations-and-boundaries) for details.

   ![Worktree update results with updated and skipped items organized by group](./.github/assets/3-worktree-update-results.png)

## CLI and agents

After you install the CLI during setup, you can run `mono-deck` commands from the workspace root.

```bash
# Show the workspace structure
mono-deck workspace tree
# Create a worktree group
mono-deck group create '<group>' --repo '<repo1>' --repo '<repo2>'
```

Once you've installed the bundled workflow skill, start your agent from the workspace root. The agent can use `mono-deck-workflow` automatically for tasks that involve managing repositories or worktree groups. To call the skill explicitly, include `$mono-deck-workflow` in your prompt.

When you're ready to start development, you can tell your agent “Create a worktree group for me.” Based on your discussion, the agent suggests a group name, an initial branch, and which repositories to include. After you confirm the details, the agent runs `mono-deck` to create the group and its worktrees. The new group then appears in MonoDeck.

### Workspace files and automatic commits

MonoDeck maintains the following files and commits them to the workspace repository as needed.

- **`.gitignore`** gets new rules as needed, mainly to keep Git from tracking member repositories in the workspace repository. Each automatic commit of `.gitignore` includes the entire file and may pick up your own edits.
- MonoDeck syncs the **`mono-deck-workflow`** skill when you open or reload the workspace. This discards local edits to the skill. For custom workflows, create a separate skill at `.agents/skills/mono-deck-workflow-addon/SKILL.md`.

## Usage notes

- **Share a workspace configuration.** Export it as YAML from Settings, then import it into the target workspace. MonoDeck adds missing repositories and groups. See the [workspace configuration import rules](GLOSSARY.md#operations-and-boundaries) for matching and conflicts.
- **Deleting a worktree or group in `worktrees`** permanently removes the affected worktrees and their current local branches. Deleting the worktrees discards uncommitted changes, and you may lose unmerged commits. When you delete a repository, MonoDeck removes its managed worktrees across groups and their current local branches before moving the local clone to the Trash. Unlock any locked worktrees with Git before deleting. Before confirming, check what will be deleted and whether it contains work you need to keep.

  ![Worktree deletion preview showing its path and Dirty status](./.github/assets/4-delete-member-worktree.png)

- If you **cancel an operation or it fails partway through**, completed changes may remain in place. Check the results to see what finished and what still needs attention.
- You can only create a task member worktree from a commit without **Git submodules**.

## Development and releases

See the [development guide](DEVELOPMENT.md) for build, test, and release instructions and the [changelog](CHANGELOG.md) for changes in each release.
