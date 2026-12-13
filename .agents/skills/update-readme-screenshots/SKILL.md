---
name: update-readme-screenshots
description: Guide manual captures of MonoDeck mock windows, then losslessly compress and replace the README screenshots.
---

# Update README screenshots

## Plan

Run from the repository root with ImageMagick 7 and Xcode’s pngcrush. For a subset, append repository-relative PNG paths to `init`.

```bash
git status --short
helper=.agents/skills/update-readme-screenshots/scripts/session.py
session=$(python3 -B "$helper" init) && python3 -B "$helper" status "$session"
```

Keep the session path across turns. Match each planned scene to the images, alt text and context in [README.md](../../../README.md) and [README_CN.md](../../../README_CN.md). Flag missing or unsupported references before launch. Clarify only ambiguous scenes. Stop if the plan is empty.

## Launch and verify the mock

Follow [temporary instance procedures](../../../DEVELOPMENT.md#cleaning-up-temporary-instances) to record processes before and after `task mock`. Use the reported `pid` and `workspace`. Set `executable` to the full Debug binary path shown by `ps -ww -p "$pid" -o command=`.

```bash
python3 -B "$helper" mock "$session" --bind "$pid" "$executable" "$workspace"
```

On resume, restore `helper` and `session`, rerun `status`, then check the mock. Also check immediately before quitting and after exit.

```bash
python3 -B "$helper" mock "$session"
```

Read the exit code directly, without a pipe.

- **0** — Target the **full Debug .app path** and verify the sidebar workspace. Name or bundle ID lookup can launch the installed app.
- **1** — No match. Confirm exit before cleanup. If captures remain, launch and bind a fresh mock in the same session.
- **Other** — Identity uncertain. Preserve the process and data until verification succeeds.

## Capture one scene at a time

1. Reproduce the reference with the default window size and language. Leave forms unsubmitted and stop at deletion previews. Before updates, verify all remotes belong to the local fixture.
2. Bring the window forward, verify the scene and tell the user its name and position. For the first capture, suggest **Shift-Command-4, then Space, then click the window**. Wait for the user's original PNG.
3. Confirm the scene and full window shadow. Request a retake for clipping, tooltips or private data. Use the same plan number for retakes. Keep the sheet open until `accept` succeeds.

```bash
python3 -B "$helper" accept "$session" "$number" "$attachment"
```

After collection or interruption, cancel pending actions and clean up only the verified mock unless the user wants it left running.

## Install and finish

Once all captures are accepted, run [session.py](scripts/session.py) to check for conflicts, [compress losslessly](scripts/optimize.sh) and replace only the planned PNGs. Skip installation on cancellation.

```bash
python3 -B "$helper" install "$session"
```

Review the diff and run `git diff --check`. On failure, keep the session, check for partial writes and resolve conflicting edits with the user before retrying.

After success or explicit cancellation, remove only the temporary session directory. Preserve source files. Report original and compressed totals, checks, cleanup and any unfinished work.
