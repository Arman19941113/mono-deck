---
name: pr-to-monodeck
description: Verify that the current branch is already pushed, then open or reuse a PR against main in the local upstream remote and return its URL. Runs only when explicitly invoked as $pr-to-monodeck.
---

# Create MonoDeck PR

Create a PR from the current branch's already-pushed commits into `main` in the repository named by the local `upstream` remote. Explicit invocation authorizes creating the PR. Do not run local tests, builds, linters, or formatters. Do not stage, commit, push, create forks, switch branches, merge, or modify repository files or Git configuration. Uncommitted changes are outside the PR and do not need to be cleaned up.

Use local Git and `gh` first. Discover GitHub connector tools only if `gh` is unavailable or cannot perform the required operation, and limit discovery to that operation.

## 1. Verify the target and pushed branch

- First capture the fetch URL from `git remote get-url upstream` without displaying it. If the named remote is missing, stop immediately and ask the user to run `git remote add upstream <target-repository-url>`. Use this remote as the sole source of the target repository.
- Extract the host and `OWNER/REPO` from the HTTPS, `ssh://`, or scp-style fetch URL. Strip user information, a trailing slash, and an optional `.git` suffix. If the upstream URL has no identifiable repository path, stop and suggest `git remote set-url upstream <target-repository-url>`. Keep raw URLs and credentials out of output.
- For both upstream and source SSH remotes, resolve host aliases using the effective `HostName` and port from the URL and trusted local SSH configuration. For GitHub operations, map `ssh.github.com` on port 443 to `github.com` and preserve GitHub Enterprise hostnames. If the web host is ambiguous, ask the user to confirm it. Use the original URL for Git transport and the upstream's canonical `HOST/OWNER/REPO` as `upstream_repository` for GitHub operations.
- Resolve the current worktree root, local branch, and HEAD SHA. Stop on detached HEAD or an unfinished merge, rebase, or cherry-pick.
- Resolve the source repository and remote branch separately using the current branch's tracking configuration. The remote branch name can differ from the local name. For an untracked branch, look for a unique remote branch with the same name and HEAD. Ask only if the source remains ambiguous.
- Check the actual remote branch using `git ls-remote --heads <remote-url> "refs/heads/<remote-branch>"` or the GitHub API. Require the full remote tip SHA to equal the recorded local HEAD; cached remote-tracking refs alone are insufficient. If the branch is missing or differs, stop and report that the branch must be pushed or reconciled first. Never push automatically.
- Confirm GitHub authentication and verify that the source repository is the target or belongs to its fork network. Do not expose credentials from remote URLs or authentication output.

## 2. Reuse an existing PR

- Find an open PR with the exact source repository and remote branch targeting the verified upstream repository's `main` branch. If found, verify its head SHA matches the recorded HEAD, report its clickable URL, and stop. If the SHA differs, report the discrepancy and stop. Do not edit the PR or create a duplicate.
- Continue to preparation only when the lookup succeeds and finds no exact match. Defer comparison reads, template searches, and PR-writing references until then.

## 3. Prepare a new PR

- Read the committed changes relative to the target's current `main` using GitHub's comparison API or fetched Git history. Stop if there are no changes to propose. Base the title and description on the full PR change, excluding uncommitted edits.
- Write a concise English title and description explaining the resulting behavior and relevant validation. Honor the repository's PR template if present. Include only confirmed test results from the current context; otherwise state `Local tests not run (as requested).` Do not infer that CI passed.

## 4. Open and verify

- Immediately before creation, recheck the current branch, local HEAD, and actual remote tip. Stop if they changed.
- Prefer `gh pr create` with explicit `--repo "$upstream_repository"`, `--base main`, `--head`, `--title`, and `--body-file`. Write the body to a temporary file with real newlines and remove it afterward. Always specify `--head` to prevent implicit pushing or forking; do not use `--dry-run`, which may still push.
- For a source branch in the target repository, use the remote branch name as `--head`. For a personal fork, use `<fork-owner>:<remote-branch>`. For an organization-owned fork that the CLI cannot address unambiguously, use the GitHub REST API with the exact head repository and branch instead of guessing or changing the source.
- Do not merge the PR or enable auto-merge. If creation fails or times out, check once for an exact matching open PR before reporting failure; do not blindly retry creation.
- Verify the returned PR's base repository and branch, head repository and branch, and head SHA. Report its clickable URL. If verification fails, report the created URL and discrepancy without claiming success or deleting the PR.
