# Domain Glossary

Use the English terms in code and product discussions. Chinese names follow localized UI labels where available.

See [README.md](README.md) for usage and [DEVELOPMENT.md](DEVELOPMENT.md) for engineering constraints.

## Workspace structure

Sources: [workspace models](MonoDeckCore/Models/WorkspaceModels.swift), [resources](MonoDeckCore/Models/Resource.swift), and [workspace tree](MonoDeckCore/Workflows/WorkspaceTree.swift).

| English term | Chinese name | Definition | Code / path |
| --- | --- | --- | --- |
| Workspace | 工作区 | The root, shared files, registered member repositories, and task worktree groups managed together. | `WorkspaceRecord`, `WorkspaceService`, `Resource.workspace()` |
| Member repository (Repository) | 成员仓库（仓库） | A repository registered by remote URL. It can have one task member worktree in each group. | `Repository`, `WorkspaceRecord.repositories`, `Resource.repository(id)` |
| Task worktree group (Group) | 任务工作树分组（分组） | A named group of shared workspace files and selected member worktrees. Creation requires a member. YAML import allows a root-only group, and removing all members preserves the root. | `WorktreeGroup`, `WorkspaceRecord.groups` |
| Task member worktree (Member) | 任务成员工作树（成员） | A checkout identified by group name and repository ID. | `Resource.member(groupName:repositoryID:)`, `WorktreeGroup.repositoryIDs` |
| Resource | 资源 | An operation or inspection target such as the workspace, CLI installation, repository, group root, or member. | `Resource`, `Resource.Kind` |
| Auxiliary directory | 辅助目录 | The `repositories/` and `worktrees/` containers have no Git checkout of their own. | `WorkspaceTreeNode.Kind.auxiliaryDirectory` |
| Workspace tree | 工作区目录树 | The workspace layout. Registered entries appear only with the expected directories and `.git` entry types. Git health, ownership, remotes, and changes require separate checks. | `WorkspaceTreeNode`, `workspaceTree`, CLI `workspace tree` |

### Git implementation

| Example directory | Product role | Git identity |
| --- | --- | --- |
| `example-workspace/` | Workspace | Main worktree of the workspace repository |
| `repositories/order-service/` | Member repository | Main worktree of the `order-service` repository |
| `worktrees/feature-checkout/` | Task worktree group | Linked worktree of the workspace repository |
| `worktrees/feature-checkout/order-service/` | Task member worktree | Linked worktree of the `order-service` repository |

| English term | Chinese name | Definition | Code / path |
| --- | --- | --- | --- |
| Workspace root | 工作区根目录 | The canonical absolute directory bound to a workspace record. | `WorkspaceRecord.root`, `rootURL` |
| Workspace repository | 工作区仓库 | The Git repository for shared documents, prompts, and workflow files. | Git repository at `WorkspaceRecord.rootURL` |
| Group root worktree | 分组根工作树 | The group's checkout of the workspace repository. Selecting a group targets this directory for Git inspection and external tools. | `Resource.group(name)`, `WorkspaceRecord.groupURL(name)` |
| Worktree | 工作树 | A checkout with its own `HEAD`, index, and working files. | Git state labels and APIs also use `working tree` |
| Main worktree | 主工作树 | The primary checkout. MonoDeck requires a `.git` directory here. Switching branches preserves this role. | Workspace root, `repositories/<repositoryID>`, repository tree type `main-worktree` |
| Linked worktree | 链接工作树 | An additional checkout sharing objects and branch refs with its owning repository. | `WorktreeRegistration`, `worktrees/<groupName>`, `worktrees/<groupName>/<repositoryID>` |

## Identity and persisted structure

Sources: [repository identity](MonoDeckCore/Models/RepositoryIdentity.swift), [workspace store](MonoDeckCore/Infrastructure/Persistence/WorkspaceStore.swift), and [YAML workflows](MonoDeckCore/Workflows/YAMLService.swift).

| English term | Chinese name | Definition | Code / field |
| --- | --- | --- | --- |
| Repository ID | 仓库标识 | The URL's last path component without a trailing `.git`. Used for directories and member references. Unique within a workspace, ignoring case. | `Repository.id`, `RepositoryIdentity.id`, `Resource.repositoryID` |
| Repository URL | 仓库 URL | The remote URL used to clone and validate a member repository. | `Repository.url`, UI `Repository URL` |
| Display name | 显示名称 | Optional label that defaults to the repository ID. Changing it leaves identity, paths, and CLI arguments intact. | Optional `Repository.displayNameOverride`, resolved `displayName` |
| Group name | 分组名称 | The group key and directory name. It must be a single path component and a valid Git branch name. | Key in `WorkspaceRecord.groups`, UI `Group Name` |
| Initial branch name | 初始分支名 | Immutable branch name for the root and all members, including later additions. Defaults to the group name and allows slashes. Checkouts can switch independently. Recovery uses the root's current branch or, for detached HEAD, the group name. | `WorktreeGroup.branchName` |
| Workspace record | 工作区登记 | Local registration of a canonical root, repositories, and groups in MonoDeck's Application Support directory. | `WorkspaceRecord`, `WorkspaceStore`, `WorkspaceDocumentValidation.validateRecordDocument` |
| Workspace record entry | 工作区登记项 | A repository, group, or member ID in the record. Listing a repository ID in a group establishes membership independently of Git registration and files on disk. | `WorkspaceRecord`, `WorktreeGroup.repositoryIDs` |
| Git worktree registration | Git 工作树注册 | Git's record of a checkout's path, HEAD, branch, and lock state. Git can track worktrees outside MonoDeck's record. | `WorktreeRegistration`, `Git.registrations` |
| Workspace configuration (YAML) | 工作区配置（YAML） | Portable repository URLs, optional display names, group names, initial branches, and member IDs. Creation times are assigned locally on import. | `YAMLService.swift`, `WorkspaceDocumentValidation.validateConfigurationDocument`, UI `Configuration` |

## Git inspection

Sources: [Git models](MonoDeckCore/Models/GitModels.swift), [Git inspection](MonoDeckCore/Infrastructure/Git/GitInspection.swift), and [detail view](MonoDeck/Features/GitBrowser/GitBrowserView.swift).

| English term | Chinese name | Definition | Code / UI |
| --- | --- | --- | --- |
| HEAD / Head branch | HEAD／当前分支 | HEAD points to the current local branch when attached. Git Browser shows a commit ID when detached. | `GitWorkingState.branch`, `head`, `headOID`, `GitSummary.head`, UI `Head branch` |
| Base branch | 基准分支 | The local comparison ref targeted by `refs/remotes/origin/HEAD`, such as `origin/main`. It can be missing or differ from the current branch's upstream. | `GitSummary.base`, `baseOID`, UI `Base branch` |
| Remote default branch | 远端默认分支 | The default branch advertised by `origin`. Git Browser can refresh the local target online. CLI inspection reads the local target. | `WorkspaceService.remoteDefault`, local `refs/remotes/origin/HEAD` |
| Matching remote branch | 远端同名分支 | The branch on `origin` with the name of the checked-out local branch, regardless of the group name or configured upstream. Its name is known even if the tracking ref is missing. A detached HEAD has no match. | `GitSummary.remote`, `remoteOID` |
| Local changes | 本地更改 | Staged, unstaged, untracked, and conflicting entries. The app hides submodule-only changes when browsing. CLI inspection and safety checks use full Git status. | `[FileChange]`, `GitChangeVisibility`, UI `Changes` tab |
| Staged changes / Index | 已暂存更改／暂存区 | Differences between HEAD and the index. | `FileChange.index`, UI `Staged` |
| Unstaged changes / Working tree | 未暂存更改／工作树 | Differences between the index and working files. This side also includes untracked files. | `FileChange.workingTree`, UI `Unstaged` |
| Unique commits | 独有提交 | Commits reachable from HEAD but absent from the base (`base..HEAD`). | `GitBrowserState.uniqueCommits`, UI `Commits` tab |
| Behind commits | 落后提交 | Commits reachable from an update source but absent from HEAD (`HEAD..source`). The two lists can overlap. | `GitBrowserState.behindCommits` (default), `GitBrowserState.remoteBehindCommits` (matching) |
| Starting commit | 分支起点提交 | New root branches start at workspace HEAD. YAML import prefers a same-name remote-tracking branch for the root. New member branches use a same-name remote-tracking branch if available, otherwise the locally known remote default. | `WorktreeCreation.oid`, `creationPlan` |
| Branch reuse | 分支复用 | Checking out an available local branch with the initial branch name preserves its tip, even if a comparison warning appears. | `WorktreeCreation.reused`, item data `reused-branch` only on a reuse warning |
| Git details snapshot / Cache | Git 详情快照／缓存 | Previously read changes, summary, and comparison commits. A snapshot can be stale and provides no backup. | `GitDetailSnapshot`, `ResourceDetailCacheIdentity`, `RepositoryDiskCache`, UI `Showing previous results.` |

## UI elements

Sources: [workspace UI](MonoDeck/Features/Workspace/), [Git Browser UI](MonoDeck/Features/GitBrowser/), [external tool toolbar](MonoDeck/SharedUI/ExternalTools/ToolBarView.swift), [terminal](MonoDeck/Features/Terminal/), [management UI](MonoDeck/Features/Management/), and [localized copy](MonoDeck/Resources/Localizable.xcstrings).

| English term | Chinese name | Element and scope | Code / label |
| --- | --- | --- | --- |
| Workspace sidebar | 工作区侧栏 | Resource navigation with nonselectable section headers. | `WorkspaceSidebar` |
| Repositories section | 仓库区 | Registered member repositories. | Sidebar header `repositories` |
| Worktrees section | 工作树区 | Group rows with nested member rows. | Sidebar header `worktrees`, `Resource.group`, `.member` |
| Sidebar context menu | 侧栏右键菜单 | Actions for the section header or resource row under the pointer. | `SidebarSectionHeader.actions`, `WorkspaceSidebarRow.rowActions` |
| Workspace home | 工作区首页 | The view of an open workspace with no resource selected. | `ContentView.workspaceHome`, `Get Started` or `Workspace` |
| Window title | 窗口标题 | The repository display name for repositories and members, group name for groups, or workspace directory name on the home page. | `ContentView.windowTitle` |
| Git Browser (Resource details) | Git 浏览器（资源详情） | The selected checkout's Changes, Commits, and Terminal tabs. | `GitBrowserView`, `GitBrowserModel` |
| Branch summary | 分支摘要 | The current branch or detached HEAD and its comparison sources. | `GitBrowserView.branchSummary`, `GitSummary` |
| Branch update button | 分支更新按钮 | Updates the displayed worktree from the source on that row. | `UpdateBranch` |
| Tab count badge | 标签数字徽标 | Counts changed files, unique commits, or terminal panes running foreground tasks. A pipeline counts once per pane. | `GitBrowserView.tabCount`, `GitBrowserView.countBadge` |
| Local changes tree | 本地更改树 | The Changes tab's file tree with staged and unstaged status. | `ChangeNode`, `GitBrowserPanelContent` |
| Unique commits list | 独有提交列表 | Commits unique to the selected checkout in the Commits tab. | `GitBrowserPanelContent` |
| Behind count button | 落后提交数按钮 | Opens the behind commits popover for one comparison row. | `BehindCommitsButton`, `N behind` |
| Behind indicator | 落后指示箭头 | The checkout is behind at least one source. A group row represents its root alone. | `WorkspaceSidebarRow`, `GitBrowserModel.behindStatuses(for:)` |
| Behind commits popover | 落后提交弹出面板 | Commits missing from HEAD relative to the named source. | `BehindCommitsPopover`, `N commits behind {base}` |
| Terminal session | 终端会话 | A local shell bound to a workspace and resource. The session persists across directory, tab, and resource changes and while the main window is closed. | `TerminalModel.Session`, `SwiftTermProcess` |
| Terminal pane | 终端窗格 | A region of the Terminal tab with its own session. | `TerminalModel.Tab`, `TerminalLayout`, `TerminalPane` |
| Terminal activity indicator | 终端活动指示点 | A green dot for foreground activity. It takes precedence over the gray local changes dot. | `TerminalModel.sidebarSessions`, `WorkspaceSidebarRow.terminalButton` |
| External tool toolbar | 外部工具栏 | Installed tools that can open the selected directory. | `ToolBarView`, `ExternalTool`, `WorkspaceModel.toolDirectory` |
| Management sheet | 管理表单 | A form for repository imports or additions, group creation or editing, or deletion previews. | `ManagementView`, `ManagementSheet` |
| Repository filter | 仓库筛选 | Filters repositories by display name in group forms while preserving selections. | `RepositoryFilterField`, UI `Filter repositories` |
| Operation progress / Result | 操作进度／操作结果 | Progress shows the active phase and completed items. Results show per-resource outcomes, warnings, and effects. | `OperationProgressView`, `SidebarUpdateIndicator`, `ResultView`, `UpdateResultsView` |
| Setup window | 初始设置窗口 | Initial CLI installation and workspace selection. A selected directory remains a candidate until confirmed. | `SetupView`, `SetupModel`, `MonoDeck Setup` |
| Settings window | 设置窗口 | Preferences, global shortcut, workspace selection, and YAML configuration. | `SettingsView`, `Settings`, `Configuration` |
| Software Update window | 软件更新窗口 | Checks for and installs MonoDeck releases. | `AppUpdateView`, `AppUpdateModel`, `Software Update` |

## Operations and boundaries

Sources: [workspace workflows](MonoDeckCore/Workflows/WorkspaceService.swift), [repository registration](MonoDeckCore/Workflows/RepositoryService.swift), [update commands](MonoDeckCore/Models/BranchUpdateCommand.swift), [branch updates](MonoDeckCore/Workflows/WorktreeUpdate.swift), [remote fetches](MonoDeckCore/Workflows/BranchFetch.swift), [group workflows](MonoDeckCore/Workflows/WorktreeGroupService.swift), [deletion](MonoDeckCore/Workflows/DeletionService.swift), and [YAML workflows](MonoDeckCore/Workflows/YAMLService.swift).

| English term | Chinese name | Meaning and boundary | Code / UI / CLI |
| --- | --- | --- | --- |
| Add repository | 添加仓库 | Clone and register a remote repository. MonoDeck may update and commit the workspace `.gitignore` even for an existing repository. | `addRepository`, `Add Repository`, CLI `repo add` |
| Import repositories | 导入仓库 | Clone selected remote URLs from YAML or a local scan. Scanning leaves source directories in place and excludes uncommitted changes. | `importRepositories`, `Import repositories` |
| Import / Export workspace configuration | 导入／导出工作区配置 | Export shares workspace structure as YAML. Import skips matching repositories and existing group names. A different URL for the same ID is a conflict. Registration waits for the root and all members. Retries can reuse verified worktrees retained after failure or cancellation. | `importWorkspaceYAML`, `exportYAML`, Settings `Import YAML…`, `Export YAML…` |
| Create group | 创建分组 | Create a new root and selected members sequentially using local refs and reusing available branches. Later failures leave completed worktrees in place. | `createGroup(repositoryIDs:)`, UI `Create Worktree Group`, CLI `group create` |
| Add group members | 添加分组成员 | Add missing members while preserving the root and existing members. Only named members are validated. | `addGroupMembers`, CLI `group member add` |
| Edit group | 编辑分组 | Create worktrees for added members and delete those for removed members. The root and group name stay fixed. Branches and shared documents are not synchronized. | `editGroup(repositoryIDs:)`, UI `Edit Worktree Group…`, CLI `group edit` |
| Branch update | 分支更新 | Update each checked-out branch by fast-forward or rebase. See [update rules and risks](README.md#update-rules-and-risks). | `WorkspaceService.updateBranches` |
| Update source | 更新来源 | The branch on `origin` used to update the checked-out branch. | `BranchUpdateCommand` |
| Update scope | 更新范围 | The [set of worktrees](README.md#update-scope) targeted by a branch update. | `BranchUpdateScope` cases `.repositories`, `.worktrees`, `.group`, `.single` |
| Update from default branch | 从默认分支更新 | Update the current branch from the default branch advertised by `origin`. Refresh the local `origin/HEAD` reference. | `.fromDefaultBranch`, result `branch.update-from-default`, UI `Update from Default Branch` |
| Update from matching remote branch | 从远端同名分支更新 | Update the current branch from its matching branch on `origin`, with no fallback to the default branch. | `.fromMatchingRemoteBranch`, result `branch.update-from-matching-remote`, UI `Update from Matching Remote Branch` |
| Refresh Git details | 刷新 Git 详情 | Fetch each distinct source for the selected checkout once and refresh the comparisons without changing local branches or working files. | `refreshDetail`, `WorkspaceService.refreshBranches(in:comparing:)`, UI `Refresh Git Details` (`⌘R`) |
| Workspace maintenance / Reload | 工作区维护／重新加载 | Opening or reloading can repair the record, update managed files, and commit them. Automatic record refresh is read-only. | `openWorkspaceWithRecord`, `maintainWorkspace`, `Reload`, `Retry Maintenance` |
| Workspace recovery | 工作区登记恢复 | Rebuild a missing local record from recognized repositories and worktrees during Setup or manual workspace selection. Preserve existing branches and changes. | `recoverWorkspaceRecord`, `AppModel.changeWorkspace` |
| Delete member / Group | 删除成员／分组 | Permanently remove linked worktrees and their current branches, including reused branches. Unmerged commits can become unreachable. Member deletion keeps the root. Group deletion includes the root and members. Success confirms path removal, Git deregistration, and branch handling. Disk space may be reclaimed later. | `DeleteRequest.member`, `.group`, CLI `group delete` or `group member delete` |
| Delete repository | 删除仓库 | Delete managed members and their current branches, then move the local clone to Trash. | `DeleteRequest.repository`, CLI `repo delete` |
| Dry run / Operation plan | 预演／操作计划 | An unlocked snapshot of local prerequisites and planned actions. It reserves no targets and applies no changes. | `OperationPlan`, `PlannedAction`, `OperationResult.dryRun`, `--dry-run` |
| Deletion preview | 删除预览 | Lists targets, current branches, `git-registered` state, and risks. Unreadable status stays unknown. Linked worktree deletion validates Git ownership and authorized targets and branches, even if status or commits are unreadable or remotes differ. | `DeletionTarget`, `previewDelete`, `OperationResult.plan` |
| Remove workspace record entry | 移除工作区登记项 | Remove local registration metadata only. Files and branches are separate effects. | Effect action `remove-record-entry` |
| Workflow skill | 工作流技能 | Bundled agent instructions installed and maintained in the workspace. | `.agents/skills/mono-deck-workflow/`, `InstallationService` |
| Software update | 软件更新 | Install a newer MonoDeck release and restart the app. | `AppUpdateService` |

## Status and outcomes

Sources: [operation statuses](MonoDeckCore/Models/OperationStatus.swift), [operation results](MonoDeckCore/Models/OperationModels.swift), and [UI status mappings](MonoDeck/SharedUI/InterfaceText.swift).

| English term | Chinese name | Meaning | Code / UI |
| --- | --- | --- | --- |
| Clean / Dirty | 无更改／有更改 | Indicates whether there are visible uncommitted changes. A clean worktree can still contain unmerged or unpushed commits. | `ResourceState.dirty`, `Clean`, `Dirty`, sidebar change dot |
| Unset | 未加入 | A repository outside the group being edited. | Group editor `Unset` |
| Unavailable | 不可用 | Validation or inspection failed. Treat the status as unknown. | `ResourceState.available`, UI `Unavailable` |
| Operation result / Item result | 操作结果／单项结果 | Overall and per-resource outcomes. Check effects for completed changes even after failure or cancellation. | `OperationResult`, `ItemResult` |
| Completed | 已完成 | Success, possibly with warnings. | `OperationStatus.success`, UI `Completed` |
| Partially completed | 部分完成 | Some items succeeded and others failed or were skipped. | `OperationStatus.partialSuccess`, JSON `partial-success` |
| Skipped / Not processed | 已跳过／未处理 | A skipped action was unnecessary or blocked and may still report maintenance effects. Not processed means the operation stopped before attempting the item. | `OperationStatus.skipped`, reason `not-processed`, UI `Skipped`, `Not processed` |
| Failed / Cancelled | 失败／已取消 | The operation or item failed or was cancelled. Completed effects can remain. | `OperationStatus.failed`, `.cancelled` |
| Warning | 提示 | Extra information on a successful item, such as a reused branch behind the base. | Item data `warning-code`, UI `Warnings`, `Completed with warnings` |
| Confirmation required | 需要确认 | A plan awaits authorization. No pending changes have been applied. | `OperationStatus.confirmationRequired`, JSON `confirmation-required` |
| Effect | 操作效果 | The observed outcome of one action on one target. Reverted applies only to that action. Unknown means its outcome could not be confirmed. | `Effect`, UI `Applied`, `Paused`, `Reverted`, `Unconfirmed` |

## External data and CLI contract

Workspace records, YAML, CLI JSON, cache entries, and the cache directory use v2 independently of the product version. Legacy formats and aliases are unsupported.

| Concept | Chinese name | Fields and commands |
| --- | --- | --- |
| Repository ID | 仓库标识 | Resource `repository-id`, `--repo <repository-id>`, member command arguments |
| Display name | 显示名称 | Repository JSON/YAML `display-name`, `repo add --display-name` |
| Group name | 分组名称 | Resource `group-name`, CLI `<group-name>` |
| Initial branch name | 初始分支名 | Required group JSON/YAML `branch-name`, `group create --branch <branch-name>` |
| Group membership | 分组成员关系 | Group `repository-ids` references workspace `repositories` declarations in JSON/YAML. |
| Unique commits | 独有提交 | Cache `unique-commits` maps to `GitDetailSnapshot.uniqueCommits`. |
| Behind commits | 落后提交 | Cache `behindCommits` and `remoteBehindCommits` store the default and matching branch comparisons respectively. |
| Workspace record persistence | 工作区登记持久化 | Effect `save-workspace-record`, errors `workspace-record-missing`, `invalid-workspace-record`, `workspace-record-write-failed`. YAML validation uses `invalid-workspace-configuration`. |
| Resource entry removal | 资源登记项移除 | Effect `remove-record-entry` |
| Group operations | 分组操作 | `group list/create/edit/delete`, `group member add/delete`. Creation requires a new name. Editing replaces membership. Member commands affect only named members. |
| Repository import | 仓库导入 | Result command `repo.import` for both YAML and local scans. |
| Operation result | 操作结果 | `schema-version`, `command`, `workspace`, `status`, `reason-code`, `message`, `items`, `plan`, `data`, `dry-run`. The workspace tree appears in `data.tree`. |
| Operation plan | 操作计划 | `plan.actions` and `plan.deletions` describe intent. Item effects report observed changes. |

All CLI JSON responses, including errors, use the same result fields. Missing optional top-level values are `null`.

All writes accept `--dry-run`. It takes precedence over `--yes` and returns a local plan without cloning, fetching, or changing resources.

For writes that delete resources, `--yes` authorizes the current targets subject to execution-time validation. Without `--yes`, interactive terminals prompt for confirmation unless `--json` is set. JSON and non-interactive calls without approval return `confirmation-required` before any changes. `group delete --yes` resolves and deletes targets under lock without a prior unlocked preview.

## Naming and wording rules

- Use **repository**, **group**, and **member** when unambiguous. Reserve **project** for external tools. Include the group or path when needed to identify a target.
- Use **main worktree** and **linked worktree** for Git roles. Use **group root worktree** for the group's own checkout.
- Keep `repositoryID`, `displayNameOverride`, `displayName`, `groupName`, and `branchName` distinct. Follow established Swift casing such as `baseOID` and `headOID`.
- Name updates by source and target. Use the action names in [Operations and boundaries](#operations-and-boundaries).
- Preserve literal UI label casing. Use sentence case for dialog titles, identify the action and target in progress titles, and describe the outcome in result titles.
