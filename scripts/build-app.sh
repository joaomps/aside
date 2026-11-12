#!/usr/bin/env bash
# Build TraceClone and wrap it into a TraceClone.app bundle (non-sandboxed, ad-hoc signed).
# Usage: scripts/build-app.sh [--release] [--launch]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="debug"
LAUNCH=0
for arg in "$@"; do
  case "$arg" in
    --release) CONFIG="release" ;;
    --launch)  LAUNCH=1 ;;
    *) echo "Unknown arg: $arg"; exit 2 ;;
  esac
done

echo "==> swift build -c $CONFIG --product TraceClone"
swift build -c "$CONFIG" --product TraceClone

BIN_DIR="$(swift build -c "$CONFIG" --product TraceClone --show-bin-path)"
BIN_PATH="$BIN_DIR/TraceClone"
APP_DIR="build/TraceClone.app"

[[ -x "$BIN_PATH" ]] || { echo "Expected binary at $BIN_PATH — did the build succeed?"; exit 1; }

echo "==> Assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/TraceClone"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP_DIR/Contents/Resources/"
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

echo "==> Ad-hoc codesigning (before root bundles — they'd break the seal)"
codesign --force --sign - --deep "$APP_DIR" >/dev/null

# SPM resource bundles (KeyboardShortcuts localizations, etc.). swiftpm's generated
# Bundle.module checks exactly two paths: the BUILD machine's absolute .build dir
# (debug fallback — masks this bug locally) and Bundle.main.bundleURL/<name>.bundle,
# i.e. the .app ROOT next to Contents/. Root items can't be inside the codesign seal
# ("unsealed contents"), so they're added AFTER sealing and signed individually.
# Skip *CLI* bundles — those belong to dependency command-line tools we don't ship.
shopt -s nullglob
for b in "$BIN_DIR"/*.bundle; do
  case "$(basename "$b")" in
    *CLI*) echo "==> skipping unused $(basename "$b")"; continue ;;
  esac
  echo "==> bundling resource $(basename "$b") (app root, post-seal)"
  cp -R "$b" "$APP_DIR/"
  codesign --force --sign - "$APP_DIR/$(basename "$b")" >/dev/null
done
shopt -u nullglob

echo "Built: $APP_DIR"
if [[ "$LAUNCH" -eq 1 ]]; then
  echo "==> Launching"
  open "$APP_DIR"
fi
