---
name: release-mono-deck
description: Prepare and verify a local MonoDeck release commit with version and changelog updates. Runs only when explicitly invoked as $release-mono-deck.
---

# Release MonoDeck

Invoking this skill authorizes a local commit of only `Version.xcconfig` and `CHANGELOG.md`. Use the current branch by default. Create a separate release branch only when starting on `main` or when the user explicitly requests one. The task ends with the verified local commit. The user decides separately whether to push the branch and whether to open a pull request.

## 1. Check the repository and resume state

- If resuming after the local commit, verify the release branch, commit, and clean tree as described in step 4 against the recorded release state. Report the result and stop. If the state differs, report the discrepancy and stop.
- Choose the comparison remote from the names listed by `git remote`. Prefer `upstream` when configured, otherwise use `origin`. If neither exists, stop and ask the user to configure one. Record the selected name as `remote` and reuse it when resuming the same release. If a read from that remote fails, stop and report the error without exposing credentials.
- Review `Version.xcconfig` and `.github/workflows/release.yml`. Fetch the selected remote's main branch with `git fetch --no-tags "$remote" refs/heads/main` and record its commit SHA from `FETCH_HEAD` as `base`. List the tags on that remote with `git ls-remote --tags --refs "$remote"`.
- For a new release, confirm a local branch with no merge, rebase, or similar operation in progress. Record its branch name and HEAD as the release source. Require `git status --porcelain=v1 --untracked-files=all` to be empty. List any changes and stop if it is nonempty.
- Compare the recorded base and source SHAs. Start with `git log --left-right --oneline "$base...$source"` and `git diff --name-status "$base...$source"` to list commits and changed files. Read patches in batches by related behavior or commit. Do this before recommending a version. When the user supplies the version, you may validate it and select the branch as described in step 2 first, then complete the comparison before editing. Flag unrelated source commits for the user to resolve. If the source is behind or has diverged, report changes unique to the remote's `main` that affect the release and check for conflicts with that branch before committing. Keep the source history intact and surface any conflicts for the user to resolve.
- On failure, preserve state and report the source branch and HEAD, comparison remote and base SHA, release branch, changelog baseline, selected version, and completed and pending work. On resume before the commit, verify the recorded branch, source and base SHAs, and intended changes against prior results and Git history. Stop on unrelated changes, uncertain ownership, or a version/build change on the comparison remote that invalidates the plan.
- For uncommitted release edits, verify the release branch still points to the recorded source commit, the release tag is unused, and the working tree and index contain the expected edits. Keep completed edits, including the verified build increment, and continue validation and commit.

## 2. Choose the version and branch

- Choose the highest stable `vX.Y.Z` tag by semantic version from the selected remote's tag list. Record it as `baseline_tag`, fetch it with `git fetch --no-tags "$remote" "refs/tags/$baseline_tag"` and use `FETCH_HEAD^{commit}` as the changelog baseline. Verify it is an ancestor of the recorded base commit. If it is not, wait for the user to choose the baseline. For the changelog, list the commits and changed files from the baseline through the recorded base commit and read the patches in batches. Include the source-only changes reviewed in step 1 so the notes cover the planned release. For a first release, tell the user and review both histories. On resume, reuse the verified baseline and selected version.
- Accept three nonnegative integers without leading zeros in `X.Y.Z` format, with an optional `v` prefix. Require a version above the baseline and `MARKETING_VERSION` on both the source and base commits. Require the tag to be unused locally and on the selected remote for a new release.
- If the user gives no version, recommend a patch for compatible fixes, a minor for compatible features, or a major for breaking changes. Ask once with brief reasoning. Prefer Codex's interactive options when available. Put the recommended version first, list any other suitable versions after it, and allow the user to enter a version manually. If interactive options are unavailable, ask in plain text. Wait for and validate the user's explicit choice before editing.
- For a new release, verify the source branch is still checked out at the recorded commit and the tree is clean. Stay on that branch by default. If the source branch is `main` or the user explicitly requested a separate branch, create and switch to an unused `release-X.Y.Z` branch at the source commit. Stop if that name is already in use. Record the selected branch as the release branch for the remaining steps. On resume, use the previously recorded branch and verify it against the saved release state.
- Before editing, recheck the release branch, source commit, working tree, and index. Change only `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Version.xcconfig`. Set the build number to one above the larger of the source and base build numbers so it increases on both branches. Ask how to proceed if either build number is not an integer.

## 3. Update the changelog

- Add `## [X.Y.Z] - YYYY-MM-DD` with the user's local date and existing English category headings. Place it after Unreleased, if present, and before older releases. Move this release's entries from Unreleased and verify the origin of any existing section for the target version before editing it. Start a missing `CHANGELOG.md` with `# Changelog`.
- Write concise English notes on completed changes users will notice. Merge duplicates and cover installation, upgrades, compatibility, and any required migration or recovery steps. Use one short maintenance note for a release with only internal changes.
- Set `tag` to the intended `vX.Y.Z` and run `python3 script/release_notes.py "$tag"`. This validates the intended tag name without creating a tag. Review the notes and resolve failures before committing.

## 4. Validate and commit

- Preview the version, build change, changelog summary, and local release branch. Run `git diff --check` and review the release edits, including staged edits or a new `CHANGELOG.md`. Before testing, staging, and committing, verify the recorded release branch is checked out at the source commit, the tag is unused, and the working tree and index contain only the reviewed changes to the two release files.
- Before committing, review the combined changes from the merge base of the recorded base and source commits through the pending release edits. List the changed files and read large diffs in batches by related files. Include any new `CHANGELOG.md` in the review.
- Run `task test TEST_FILTER=MonoDeckTests/VersionTests`. Continue once tests pass and `run_tests.py` confirms test environment exit and cleanup.
- After tests and the pre-staging checks, stage with `git add -- Version.xcconfig CHANGELOG.md`. Before committing, run `git diff --cached --check` and require the reviewed diff to be fully staged with no unstaged or untracked changes.
- Commit using Conventional Commits in the predominant language of the five latest commits, for example `chore(release): vX.Y.Z`. Verify the release commit is HEAD on the intended branch, has the recorded source commit as its parent, and changes only the two release files with the expected version, build number, and changelog. Require a clean tree.
- Report the version, build number, local release branch, commit SHA, and checks actually run, then end the task.
