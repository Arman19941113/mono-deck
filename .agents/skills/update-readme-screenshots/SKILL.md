---
name: update-readme-screenshots
description: Guide users through manual MonoDeck screenshots, then losslessly compress and replace the README images.
---

# Update README screenshots

## Plan

Run from the repository root with ImageMagick 7 and Xcode’s pngcrush. Append repository-relative PNG paths to `init` for a subset.

```bash
git status --short
helper=.agents/skills/update-readme-screenshots/scripts/session.py
session=$(python3 -B "$helper" init) && python3 -B "$helper" status "$session"
```

Keep `helper` and the printed session path across turns. Check the plan against the images and references in [README.md](../../../README.md) and [README_CN.md](../../../README_CN.md). Flag missing or unsupported references before launch. Clarify only ambiguous scenes. Stop on an empty plan.

## Launch or resume

Record existing instances per [temporary instance procedures](../../../DEVELOPMENT.md#cleaning-up-temporary-instances). Run `task mock -- --terminal`, then bind its reported `pid` and `workspace`.

```bash
command_line=$(ps -ww -p "$pid" -o command=) &&
  python3 -B "$helper" mock "$session" --bind "$pid" "${command_line%% --mock *}" "$workspace"
```

While a mock is bound, start each subsequent turn with `python3 -B "$helper" resume "$session"` to verify the instance and captures and record new helpers. Read the exit code directly.

- **0** — Use the printed **full Debug .app path** and verify the sidebar workspace. Name or bundle ID lookup can launch the installed app.
- **1** — The instance exited. Run cleanup. Relaunch in the same session only if captures remain.
- **Other** — Preserve the instance and data while resolving the error.

## Capture

By default, capture all three scenes in README order. Use the default window size and language for every full-window screenshot.

- **Workspace home** — Click empty sidebar space (Show Workspace). Expand `feature-store-pickup` and collapse `fix-overselling`.
- **Worktree changes** — Expand both groups. Select `feature-store-pickup` → `order-service` and open **Changes**.
- **Update branches menu** — Use the same selection and **Changes** tab, but collapse `fix-overselling`. Leave the menu closed. Ask the user to right-click the selected `order-service` row, keep the pointer off the menu items, and capture the entire window with both update actions visible and no tooltip. Do not interact with the app while waiting. A focus change dismisses the menu.

1. Bring the window forward and match the reference. Tell the user the scene and its position. For a standard window capture, suggest **Shift-Command-4, then Space, then click the window**. For the menu scene, remind the user to include the entire window and its shadow.
2. **Stop and wait for the original PNG.** Check the scene and full shadow. Request a retake under the same number for clipping, tooltips or private data.
3. Run `python3 -B "$helper" accept "$session" "$number" "$attachment"`. Keep the scene unchanged until it succeeds.

## Finish

1. After collection, cancellation or interruption, run `python3 -B "$helper" cleanup "$session"` unless the user wants the mock left running. This retains captures. If cleanup fails, keep the session and follow the temporary instance procedures.
2. Once all captures are accepted, run `python3 -B "$helper" install "$session"`. Skip on cancellation. The helper checks for conflicts and verifies [lossless compression](scripts/optimize.sh) and installed files. On failure, keep the session, check for partial writes and resolve conflicts with the user before retrying.
3. After installation, review the diff and README references and run `git diff --check`. Repeat image checks only to investigate failures.
4. After success or explicit cancellation, remove only the temporary session directory. Preserve source files. Report original and compressed totals, checks, cleanup and unfinished work.
