#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA_PATH="${MONO_DECK_DERIVED_DATA_PATH:-${TMPDIR%/}/mono-deck-derived-data}"
PACKAGE_DIR="${MONO_DECK_PACKAGE_DIR:-$ROOT_DIR/build/package}"
APP_BUNDLE="$DERIVED_DATA_PATH/Build/Products/Release/MonoDeck.app"

# Keep Debug builds from overwriting the module maps used by Release dependencies.
/usr/bin/python3 "$ROOT_DIR/script/xcode_build.py" \
  -quiet \
  -project "$ROOT_DIR/MonoDeck.xcodeproj" \
  -scheme MonoDeck \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  'GENERATED_MODULEMAP_DIR=$(OBJROOT)/GeneratedModuleMaps-$(CONFIGURATION)' \
  GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-}" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  ENABLE_CODE_COVERAGE=NO \
  build

test -x "$APP_BUNDLE/Contents/MacOS/MonoDeck"
test -x "$APP_BUNDLE/Contents/Resources/mono-deck"
test -s "$APP_BUNDLE/Contents/Resources/mono-deck-workflow/SKILL.md"
test -s "$APP_BUNDLE/Contents/Resources/mono-deck-workflow/agents/openai.yaml"
test -s "$APP_BUNDLE/Contents/Resources/mono-deck-workflow/assets/monodeck.png"
test -s "$APP_BUNDLE/Contents/Resources/SwiftTerm-LICENSE.txt"
test "$(lipo -archs "$APP_BUNDLE/Contents/MacOS/MonoDeck")" = arm64
test "$(lipo -archs "$APP_BUNDLE/Contents/Resources/mono-deck")" = arm64
codesign --verify --deep --strict "$APP_BUNDLE"

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")"
test -n "$APP_VERSION"
CLI_VERSION="$("$APP_BUNDLE/Contents/Resources/mono-deck" --version)"
if [[ "$CLI_VERSION" != "$APP_VERSION" ]]; then
  echo "App version ($APP_VERSION) does not match bundled CLI version ($CLI_VERSION)." >&2
  exit 1
fi
echo "Version: $APP_VERSION"
DMG_NAME="MonoDeck-$APP_VERSION-arm64.dmg"
DMG_PATH="$PACKAGE_DIR/$DMG_NAME"

STAGING_DIR="$(mktemp -d "${TMPDIR%/}/mono-deck-dmg.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
ditto "$APP_BUNDLE" "$STAGING_DIR/MonoDeck.app"
ln -s /Applications "$STAGING_DIR/Applications"
mkdir -p "$PACKAGE_DIR"
MACOS_VERSION="$(sw_vers -productVersion)"
if (( ${MACOS_VERSION%%.*} >= 27 )); then
  diskutil image create from --volumeName MonoDeck --format UDZO "$STAGING_DIR" "$DMG_PATH"
else
  hdiutil create -volname MonoDeck -srcfolder "$STAGING_DIR" \
    -format UDZO -fs HFS+ -ov "$DMG_PATH"
fi
hdiutil verify "$DMG_PATH"
echo "Package: $DMG_PATH"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'dmg_name=%s\ndmg_path=%s\n' "$DMG_NAME" "$DMG_PATH" >> "$GITHUB_OUTPUT"
fi

if [[ -z "${CI:-}" ]]; then
  open "$DMG_PATH"
fi
