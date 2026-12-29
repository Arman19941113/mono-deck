#!/usr/bin/env bash
set -euo pipefail

if [[ ! "${MARKETING_VERSION:-}" =~ ^[0-9]+(\.[0-9]+){0,2}$ ||
      ! "${CURRENT_PROJECT_VERSION:-}" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "error: Version.xcconfig must define numeric MARKETING_VERSION and CURRENT_PROJECT_VERSION." >&2
  exit 1
fi

repository="${GITHUB_REPOSITORY:-}"
repository_literal=nil
if [[ -n "$repository" ]]; then
  if [[ ! "$repository" =~ ^[a-zA-Z0-9_-]+/[a-zA-Z0-9_.-]+$ ||
        "${repository#*/}" == "." || "${repository#*/}" == ".." ]]; then
    echo "error: GITHUB_REPOSITORY must be a GitHub repository in OWNER/REPO format." >&2
    exit 1
  fi
  repository_literal="\"$repository\""
fi

source_text="$(cat <<EOF
// Generated at build time. Do not edit.
public enum MonoDeckVersion {
  public static let current = "$MARKETING_VERSION"
  public static let buildNumber = "$CURRENT_PROJECT_VERSION"
  public static let githubRepository: String? = $repository_literal
}
EOF
)"

# Preserve the timestamp so Xcode can reuse MonoDeckCore when the build environment changes.
if ! cmp -s - "${SCRIPT_OUTPUT_FILE_0:?}" <<< "$source_text"; then
  mkdir -p "$(dirname "$SCRIPT_OUTPUT_FILE_0")"
  printf '%s\n' "$source_text" > "$SCRIPT_OUTPUT_FILE_0"
fi
