#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
DIST="$ROOT/build"
WORK="$DIST/.work"
APP="$WORK/LiveSubtitleHelper.app"
PLUGIN="$WORK/iina-apple-live-subtitles.iinaplugin"
INSTALL_DIR="$HOME/Library/Application Support/iina-apple-live-subtitles"
IINA_PLUGIN_TOOL="/Applications/IINA.app/Contents/MacOS/iina-plugin"

if [[ -z "$VERSION" ]]; then
  echo "ERROR: $ROOT/VERSION is empty. Set it to a semantic version, e.g. 1.0.0." >&2
  exit 1
fi

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS"
cp "$ROOT/helper/Info.plist" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.2"

echo "[1/4] Building helper v$VERSION for $TARGET"
xcrun --find swiftc >/dev/null
xcrun swiftc \
  -O \
  -target "$TARGET" \
  -framework Foundation \
  -framework AppKit \
  -framework AVFoundation \
  -framework AudioToolbox \
  -framework CoreAudio \
  -framework Speech \
  "$ROOT/helper/Sources/main.swift" \
  -o "$APP/Contents/MacOS/LiveSubtitleHelper"

chmod +x "$APP/Contents/MacOS/LiveSubtitleHelper"
codesign --force --deep --sign - "$APP"

if [[ ! -f "$ROOT/renderer/iina_apple_live_subtitles_renderer.lua" ]]; then
  echo "ERROR: mpv ASS renderer source is missing." >&2
  exit 1
fi

echo "[2/4] Installing helper + ASS renderer"
mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALL_DIR/LiveSubtitleHelper.app"
ditto "$APP" "$INSTALL_DIR/LiveSubtitleHelper.app"
cp "$ROOT/renderer/iina_apple_live_subtitles_renderer.lua" "$INSTALL_DIR/iina_apple_live_subtitles_renderer.lua"

# Register the helper bundle with LaunchServices so privacy prompts are
# attributed to the helper app rather than to IINA/the shell.
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$INSTALL_DIR/LiveSubtitleHelper.app" >/dev/null 2>&1 || true
fi

echo "[3/4] Staging IINA plugin"
mkdir -p "$PLUGIN"
ditto "$ROOT/plugin" "$PLUGIN"
plutil -replace version -string "$VERSION" "$PLUGIN/Info.json"

if [[ ! -f "$PLUGIN/Info.json" || ! -f "$PLUGIN/main.js" ]]; then
  echo "ERROR: plugin staging failed; Info.json/main.js missing." >&2
  exit 1
fi

if [[ ! -x "$IINA_PLUGIN_TOOL" ]]; then
  echo "ERROR: IINA plugin packer not found at:" >&2
  echo "  $IINA_PLUGIN_TOOL" >&2
  echo "Install IINA in /Applications and run build.sh again." >&2
  exit 1
fi

echo "[4/4] Packing .iinaplgz with IINA"
(
  cd "$WORK"
  "$IINA_PLUGIN_TOOL" pack "$(basename "$PLUGIN")"
)

PACKAGE="$(find "$WORK" -maxdepth 1 -type f -name '*.iinaplgz' -size +0c -print | head -n 1)"
if [[ -z "$PACKAGE" ]]; then
  echo "ERROR: iina-plugin pack returned without producing a non-empty .iinaplgz file." >&2
  exit 1
fi

FINAL="$DIST/$(basename "$PACKAGE")"
mv "$PACKAGE" "$FINAL"
rm -rf "$WORK"

echo
echo "Build complete: v$VERSION"
echo "Installable package:"
echo "  $FINAL"
echo
echo "First run:"
echo "  1. Open the .iinaplgz with IINA / Settings → Plugins → Install Package."
echo "  2. Start a video and press ⌘⇧L."
echo "  3. Grant Speech Recognition permission when macOS asks."
echo "  4. Grant System Audio Recording permission to the helper if macOS asks."
