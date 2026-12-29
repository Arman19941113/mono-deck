# Agent Instructions

## Product boundaries

- Group roots belong to the workspace repository. Task member worktrees belong to their respective member repositories. See [Workspace structure](GLOSSARY.md#workspace-structure).
- Git Browser shows local changes, unique commits, and behind commits. Use terminals or external tools for development, commits, and merges in member repositories. MonoDeck may auto-commit the workspace's `.gitignore` and bundled workflows.
- After cancellation or partial failure, report completed work, unfinished work, and retained data. Never assume a full rollback.

## Repository layout

| Path | Contents |
| --- | --- |
| [MonoDeckCore/](MonoDeckCore/) | Models, workflows, and infrastructure shared by app and CLI |
| [MonoDeck/](MonoDeck/) | App coordination, features, platform adapters, and resources |
| [MonoDeckCLI/](MonoDeckCLI/) | Commands and argument parsing |
| [MonoDeckTests/](MonoDeckTests/) | Unit, Git integration, and CLI tests and fixtures |
| [Taskfile.yml](Taskfile.yml), [script/](script/) | Build, launch, test, packaging, and mock workspaces |

## Engineering conventions

- When implementing or reviewing code, assume no other operation runs while MonoDeck executes a command. Skip safeguards, tests, and review findings that depend solely on overlapping operations. Account for changes between commands and parallel work within a command.
- Before changes, consult [task references](#task-specific-references), relevant code, and tests. Code defines business rules, data formats, and command arguments.
- Consult [GLOSSARY.md](GLOSSARY.md) before implementing business logic. For new concepts, propose English and Chinese names, meaning, and code mapping.
- Preserve target boundaries. Keep business logic and side effects in UI-independent Core. Views render state and forward user intent.
- `AppModel` wires dependencies and coordinates startup, workspace switching, external tools, and shutdown. Keep feature state in `Features/` models.
- Keep UI state on `@MainActor`. Make async tasks cancellable and verify lifecycle IDs and feature context before publishing results.
- Use [CommandRunner](MonoDeckCore/Infrastructure/Process/CommandRunner.swift) for Git and external commands.
- Reuse SwiftUI and AppKit components, semantic fonts, and system materials. Store app resources in `MonoDeck/Resources/`.
- Edit product version and build number only in [Version.xcconfig](Version.xcconfig). The build generates `MonoDeckVersion`. Version workspace YAML, CLI JSON schema, and dependencies independently.

## Documentation

- Write documentation and prompts in English. Use Simplified Chinese for README_CN.md and the glossary's Chinese names. Keep both READMEs in sync with language links near the top.
- Assume Git familiarity. Document defaults, exceptions, and details developers need to choose actions, predict effects, or assess risks. Skip Git tutorials and routine UI feedback.
- Document each topic once and link to it elsewhere. Repeat critical warnings before actions that risk data loss, stop processes, or publish releases.

| Document | Scope |
| --- | --- |
| [README.md](README.md), [README_CN.md](README_CN.md) | Capabilities, usage, observable behavior, and risks. Include implementation details only when they affect usage. |
| [GLOSSARY.md](GLOSSARY.md) | Bilingual terms, domain boundaries, code mappings, and public contracts. Limit UI entries to names and meaning. |
| [DEVELOPMENT.md](DEVELOPMENT.md) | Development workflows, engineering constraints, diagnostics, and recovery. Link to implementation details. |
| AGENTS.md | Collaboration rules, verification requirements, and task references. |

## Verification and delivery

- Review the final diff for correctness, edge cases, errors, cancellation, async context, and related code or documentation changes.
- **UI previews.** After each UI change, [verify and quit](DEVELOPMENT.md#cleaning-up-temporary-instances) any previous agent-launched preview for this checkout, then run `task mock`. Record the checkout path and process identity in `agent-preview.txt` beside `launch.log`. Leave the new preview running for the user.
- **App selection.** During verification, locate MonoDeck only by the absolute path to the `MonoDeck.app` bundle built from this checkout. If you cannot confirm that path, stop before interacting with the app. Never look it up by name or bundle ID, as either can launch or select the installed release.
- Save verification screenshots outside the repository. Change repository screenshots or their README links and alt text only on explicit request.
- Reuse existing tests. Add cases only for uncovered regression risks in core workflows, user data, public contracts, critical failures, cancellation, or concurrency. Skip tests for copy, styling, simple mappings, implementation details, or coverage alone.
- Start with the narrowest relevant checks. Expand for cross-workflow changes, failures, or unresolved risks. Consolidate or remove redundant, outdated, or low-value cases.
- Use temporary directories, local bare remotes, and controlled test doubles. Keep tests off the real network and away from user repositories. Exclude UI test targets and persistent UI automation.
- Before sandboxed tests, use read-only checks to verify write access to the user-level SwiftPM cache. Request elevation on the first test run if needed.
- Report findings, checks run, cleanup results, and reasons for unfinished work.

## Key risks

- Prefer isolated mocks. Without one, `run`, `debug`, `logs`, and `telemetry` stop existing instances. Debug builds have separate preferences but share workspace data, locks, and the CLI with release builds.
- **Temporary verification.** Unless the user requests otherwise, confirm exit and [clean up](DEVELOPMENT.md#cleaning-up-temporary-instances) helper processes and data even after failure or interruption. UI previews follow the [preview rule](#verification-and-delivery).
- Limit cleanup to verified processes and exact paths from this run or this checkout's previous agent preview. Leave other instances, shared caches, and external tools untouched.
- Merging a product version bump into `main` triggers automatic tagging and publication in the repository running the workflow. Tag pushes do not trigger releases. See [release authorization](DEVELOPMENT.md#packaging-and-releases).

## Task-specific references

| Task | References |
| --- | --- |
| Product usage | [README.md](README.md) |
| Feature models and async coordination | [Model lifecycle](DEVELOPMENT.md#model-responsibilities-and-lifecycle) |
| Git reads and caching | [Guide](DEVELOPMENT.md#git-reads-and-caching), [GitBrowserModel](MonoDeck/Features/GitBrowser/GitBrowserModel.swift), [scheduling tests](MonoDeckTests/RepositoryReadSchedulingTests.swift) |
| Workspace loading and onboarding | [Maintenance](DEVELOPMENT.md#workspace-loading-and-maintenance), [startup](DEVELOPMENT.md#startup-and-settings), [WorkspaceModel](MonoDeck/Features/Workspace/WorkspaceModel.swift), [loading tests](MonoDeckTests/WorkspaceLoadingTests.swift) |
| YAML import and retries | [YAMLService](MonoDeckCore/Workflows/YAMLService.swift), [workspaceYAMLRetryRegistersRetainedWorktrees](MonoDeckTests/WorkflowTests.swift) |
| Worktree deletion | [DeletionService](MonoDeckCore/Workflows/DeletionService.swift), [preview and authorization tests](MonoDeckTests/DeletionPreviewTests.swift) |
| App updates | [Automatic updates](DEVELOPMENT.md#automatic-updates) |
| Build, launch, debug | [Development commands](DEVELOPMENT.md#building-running-and-debugging) |
| Tests | [Running and diagnosing tests](DEVELOPMENT.md#running-and-diagnosing-tests) |
| Quit and cleanup | [Temporary instances](DEVELOPMENT.md#cleaning-up-temporary-instances) |
| Version changes and releases | [Packaging and releases](DEVELOPMENT.md#packaging-and-releases) |
| Documentation and prompts | [Maintenance checklist](DEVELOPMENT.md#maintaining-documentation-and-prompts) |
