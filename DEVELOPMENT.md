# Development Guide

## Feature models and asynchronous coordination

### Model responsibilities and lifecycle

[WorkspaceModel](MonoDeck/Features/Workspace/WorkspaceModel.swift) must pause related reads and await cancellation before writes. On workspace switches and shutdown, [AppModel](MonoDeck/App/AppModel.swift) cancels work tied to the old context and waits for cleanup. Check the workspace and selection before publishing results.

[ManagementModel](MonoDeck/Features/Management/ManagementModel.swift) blocks workspace switching during forms and deletion confirmation. Bind repository addition and group creation to the original workspace. Dismiss group editing on an internal switch. [WorktreeGroupService](MonoDeckCore/Workflows/WorktreeGroupService.swift) revalidates selected repository identities under lock before creation.

### Git reads and caching

- **Refresh.** Automatic Git Browser reads and CLI inspection stay local. ⌘R [fetches each distinct source](MonoDeckCore/Workflows/BranchFetch.swift) through the repository’s main worktree. Repeated requests for the same checkout join the in-flight refresh. If one source fails, retain the successful result and mark the other stale or unavailable.
- **Missing refs.** A missing local ref or a failed query leaves remote existence unknown. During a refresh or branch update, remove a stale `origin/<current-branch>` only after `origin` confirms its absence and the tracking ref is still the same direct ref at the expected tip. Preserve symbolic refs, the target of `origin/HEAD`, local branches, and unrelated tracking refs.
- **Scheduling.** [GitBrowserModel](MonoDeck/Features/GitBrowser/GitBrowserModel.swift) prioritizes the current selection. Foreground and sidebar reads check shared refs against both the latest summary and the last complete snapshot. This catches a missing or restored default branch even when history is unavailable. During a refresh, differences in worktree-specific history files cannot requeue a row already checked against the same refs. Change dots can reflect newer local changes than the last complete history snapshot.
- **Sidebar activation.** After the ten-second freshness window, visible background rows retry incomplete comparisons. For complete comparisons, [read the current branch and HEAD](MonoDeckCore/Workflows/ConcurrentInspection.swift) with the lightweight status check. Reuse a comparison only if the fresh [Git summary](MonoDeckCore/Infrastructure/Git/GitInspection.swift) and history state match the cached inputs. Remote configuration, source names, and shallow boundaries can change without moving a commit.
- **Invalidation.** After a branch update, [invalidate comparisons](MonoDeck/Features/Workspace/WorkspaceModel.swift) for every repository the command reached, even if it made no writes. Include linked worktrees sharing its refs. A cancelled manual refresh must also invalidate comparisons if a fetch changed refs before cancellation. Reread the selection first, queue visible rows, and defer hidden rows until needed. Keep reusable commit ranges keyed by repository and commit IDs.
- **Sidebar startup.** The sidebar checks up to six working trees at a time, then preloads comparisons one at a time. It shows change dots and behind arrows together after the first pass over visible rows. Terminal activity updates independently.
- **Cache.** [RepositoryHistoryReader](MonoDeckCore/Workflows/RepositoryHistoryReader.swift) checks [history state](MonoDeckCore/Workflows/RepositoryHistoryCache.swift) before and after reading commit ranges. Unique commits use the default branch. Each source has its own behind list. Identical ranges can share results in memory while preserving source names per checkout. Only complete comparisons reach the [disk cache](MonoDeckCore/Infrastructure/Persistence/RepositoryDiskCache.swift).
- **Diagnostics.** Set `MONO_DECK_READ_DIAGNOSTICS=1` on the target process to log [read phases, command counts, and cache statistics](MonoDeckCore/Models/RepositoryReadDiagnostics.swift) to stderr.

### Branch updates

- **Menus.** Resolve [update sources and scopes](GLOSSARY.md#operations-and-boundaries) from the workspace record and in-memory reads. Use each checkout’s attached branch name and its repository’s local `origin/HEAD` independently of behind counts. Never start Git, read disk, or wait for preloading to build a menu. Compare full ref names even when tips match. Include collapsed members and keep both actions on the first unknown, invalid, or unequal pair.
- **Write safety.** [Branch updates](MonoDeckCore/Workflows/WorktreeUpdate.swift) lock the workspace for groups and linked worktrees. Main worktrees rely on registration and [directory identity checks](MonoDeckCore/Workflows/RepositoryUpdate.swift). Revalidate the checkout, branch, HEAD, and remote refs against live [Git state](MonoDeckCore/Infrastructure/Git/GitInspection.swift) before writing. For a single target, stop and refresh if either the current branch or source name changed since the action was shown. A newer tip on the same remote branch is valid. Never widen a stale request.
- **Batches.** Menu deduplication leaves the target list intact. Serialize updates within a repository and share fetches for the same source. Run up to six repositories concurrently. On cancellation or partial failure, report completed work, unfinished targets, and retained changes. Follow the [cache invalidation rules](#git-reads-and-caching).

### Workspace loading and maintenance

[Automatic record synchronization](MonoDeck/Features/Workspace/WorkspaceModel.swift) is read-only. Maintenance repairs directories, cleans the record, and syncs bundled workflows. [Automatic commits](README.md#workspace-files-and-automatic-commits) require a local branch and [preserve unrelated staged changes](MonoDeckCore/Infrastructure/Git/GitWorkspace.swift). [RepositoryService](MonoDeckCore/Workflows/RepositoryService.swift) rechecks these prerequisites before moving a clone into the workspace.

### Startup and settings

At [startup](MonoDeck/App/AppModel.swift), restore the saved workspace and selection with read-only operations before maintenance. Only initialize or [recover a missing record](MonoDeckCore/Workflows/WorkspaceRecovery.swift) after [Setup confirmation](MonoDeck/Features/Setup/SetupModel.swift) or a manual switch in Settings. Preserve corrupt and unsupported records.

### Automatic updates

[AppUpdateService](MonoDeckCore/Infrastructure/AppUpdateService.swift) checks GitHub's latest-release asset `MonoDeck-update.json` for newer stable versions. Only HTTP 404 triggers a fallback to the Releases API. Invalid manifests and other HTTP failures are errors.

[AppUpdateModel](MonoDeck/Features/Updates/AppUpdateModel.swift) requires user confirmation before downloading and installing. Verify the DMG size and SHA-256 digest. Quit only after shutdown preparation and confirmation that the [independent installer](MonoDeckCore/Infrastructure/AppUpdateInstaller.swift) is ready to replace and relaunch the app.

### CLI and domain contracts

See [External data and CLI contract](GLOSSARY.md#external-data-and-cli-contract) for formats and authorization.

- [YAML import](MonoDeckCore/Workflows/YAMLService.swift) clones outside the workspace lock. Revalidate the record and target paths under lock before applying changes. Retries may reuse verified worktrees.
- [Deletion](MonoDeckCore/Workflows/DeletionService.swift) revalidates Git ownership and authorized targets under lock. Eligible [file cleanup](MonoDeckCore/Infrastructure/FileSystem/WorktreeCleanup.swift) runs in the background.

## Building, running, and debugging

Install Task 3 and full Xcode with its command line tools. Run [tasks](Taskfile.yml) from the repository root. See [CI](.github/workflows/ci.yml) for the toolchain and the [Xcode project](MonoDeck.xcodeproj/project.pbxproj) for the deployment target.

**Prefer an isolated mock.** Without a mock, `run`, `debug`, `logs`, and `telemetry` stop existing MonoDeck instances first. Debug builds share workspace data, locks, and the CLI with release builds. Quitting a mock stops foreground tasks in demo and user-created panes without confirmation.

| Command | Purpose |
| --- | --- |
| `task mock` | Open a temporary Git workspace. Add `-- --terminal` for active terminal sessions. |
| `task verify -- --mock linked-worktree-selected` | Check process launch only, print the PID, and leave the app running. |
| `task run` | Launch the development build. Add `-- --reset` to clear the saved workspace selection. |

- In `feature-store-pickup`, the mock opens `order-service` with 5 changes. Select `inventory-service` (80 changes) or `ios-client` (160 changes) to check scrolling in **Changes**. The [sample files](script/fixtures/) are applied after the example commits.
- Update all worktrees from the default branch to see `fix-overselling/inventory-service` rebase onto `origin/main` and `feature-store-pickup/macos-client` skip the update because HEAD is detached.
- Append `-- --mock linked-worktree-selected` to `task debug`, `task logs`, or `task telemetry` for isolation. Enter `run` in LLDB. Ctrl-C stops the PID-scoped log stream only. [Clean up temporary instances](#cleaning-up-temporary-instances) after verification.
- Inspect commands with `task --dry --verbose <task>`. For full [build output](script/build_and_run.sh), use `task debug -- --mock linked-worktree-selected --verbose`. Set `MONO_DECK_DERIVED_DATA_PATH` to isolate build artifacts.
- Task builds, tests, and packaging approve the [pinned SwiftTerm plugin](script/swiftpm_plugins.json) in a temporary Xcode profile. In Xcode, approve `SwiftTermBuildInfoPlugin` when prompted. Review the plugin and update its fingerprint alongside `Package.resolved` when upgrading SwiftTerm.

## Formatting Swift code

Use `task format` for all Swift sources or `task format -- <path>` for a file or directory. Run `task format:check` for the same `swift-format` check as pull requests.

## Running and diagnosing tests

See [Verification and delivery](AGENTS.md#verification-and-delivery) for test scope and isolation. Reuse [Fixture](MonoDeckTests/MonoDeckTests.swift) for test setup.

| Purpose | Command |
| --- | --- |
| Filter by test class | `task test TEST_FILTER=MonoDeckTests/VersionTests` |
| List test identifiers for filtering by method | `task test -- -enumerate-tests` |
| Save the result bundle to a new path | `task test TEST_FILTER=MonoDeckTests/VersionTests -- -resultBundlePath "/tmp/MonoDeck Tests.xcresult"` |
| Run the Swift suite | `task test` |
| Run standalone Python script tests (no Xcode required) | `python3 -B -m unittest discover -s script/tests -v` |
| Run the opt-in Git read and cache benchmarks | `TEST_RUNNER_MONO_DECK_READ_BENCHMARK=1 task test TEST_FILTER=MonoDeckTests/RepositoryReadPerformanceTests` |

Run both suites when changing shared scripts or fixtures. Linux skips macOS-specific process and cleanup tests. For cancellation and cleanup, see the [test runner](script/run_tests.py) and [mock setup](script/prepare_mock_workspace.py), which share [process group management](script/process_groups.py).

- Except during enumeration, zero tests or all skipped tests fail the run. Check the reported log or append `-- --verbose` to stream it. Look for `BENCHMARK` records for timings, Git command counts, and cache statistics.
- Result bundles are removed by default. If cleanup cannot be verified, the runner preserves artifacts and fails the run.

## Cleaning up temporary instances

1. Record existing instances before launching. After launch, record the current instance's PID, executable path, arguments, start time, temporary directory, and helper processes.
2. Verify the current instance's identity. Resume it first if a debugger paused it. Use `task quit PID=<pid>` to quit gracefully, then confirm the PID has exited. If quitting fails, verify the identity again before terminating that specific process. See [quit_app.swift](script/quit_app.swift) and [find_mock_app.py](script/find_mock_app.py).
3. After confirming exit, stop this instance's helper processes, check its data and preferences, and clean up logs and temporary scripts by exact path. Use `task mock:cleanup DIRECTORY="<temporary-directory>"` to remove leftover mock data. See [Key risks](AGENTS.md#key-risks) for process ownership and retention rules.

## Packaging and releases

### Local packaging

Maintain the product version and build number in [Version.xcconfig](Version.xcconfig). On Apple Silicon, `task package` [builds the arm64 DMG](script/package_app.sh) and opens it when `CI` is unset or empty.

Set `GITHUB_REPOSITORY=OWNER/REPO` at build time for [automatic updates](#automatic-updates) and the About link. GitHub Actions sets it automatically. An empty or missing value disables network checks and the link, and the app reports it is up to date. Use the publishing repository when [generating the manifest](script/update_manifest.py) manually.

### CI and package requirements

[Pull request CI](.github/workflows/ci.yml) checks formatting, builds the arm64 DMG, runs Python tests on Ubuntu and macOS, and runs the Swift suite on macOS. Download the DMG from the workflow run. Manual runs accept `all` (default), `test` (including script tests), or `build`.

### Release workflow

- The [release skill](.agents/skills/release-mono-deck/SKILL.md) checks `main` and tags on `upstream` or, if absent, `origin`. It updates only `Version.xcconfig` and `CHANGELOG.md` and verifies the local commit. The user decides separately whether to push and whether to open a PR. The [PR skill](.agents/skills/pr-to-monodeck/SKILL.md) requires the `upstream` fetch URL. Retain the administrator's PR-only bypass mode.
- **Merging a version bump into `main` authorizes publication.** The [Release workflow](.github/workflows/release.yml) runs on pushes to `main` touching `Version.xcconfig`, including in forks with Actions enabled. Creating `main` can publish the initial release. Later releases require increases to both version and build number. All releases require matching changelog notes. Tag pushes do not trigger publication.
- Packaging and both test suites must pass on the pushed commit. The workflow uses `GITHUB_TOKEN` to create an annotated `vX.Y.Z` tag and publish the DMG and `MonoDeck-update.json` in the repository running the workflow. Later pushes leave active runs intact. Publication is serialized per version.

### Release recovery

Use **Re-run failed jobs** on the original run to keep its commit and version. A failed upload may leave a tag and draft. [Retries](script/release_workflow.py) reuse them only if the tag points to the original commit. Tags are never replaced. A complete public release stays unchanged.

Investigate conflicting tags or missing public assets manually. A newer stable tag blocks older versions. [Release tests](script/tests/test_release_workflow.py) cover these cases with local repositories and a simulated GitHub CLI.

## Maintaining documentation and prompts

Follow the [documentation principles](AGENTS.md#documentation). For documentation-only changes, verify paths, commands, section links, and `git diff --check`.

- For CLI changes, review both READMEs, the [CLI contract](GLOSSARY.md#external-data-and-cli-contract), the [bundled workflow](MonoDeck/Resources/mono-deck-workflow/SKILL.md), and [CLIContractTests](MonoDeckTests/CLIContractTests.swift).
- For prompt changes, review the description, default prompt, and invocation policy together in the relevant configuration, such as the [bundled workflow](MonoDeck/Resources/mono-deck-workflow/agents/openai.yaml) or [release skill](.agents/skills/release-mono-deck/agents/openai.yaml).
