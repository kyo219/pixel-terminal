#!/bin/bash
# Builds release binaries and assembles build/PixelTerminal.app (ad-hoc signed).
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-26.3.0.app/Contents/Developer}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build -c release --product PixelTerminal
swift build -c release --product pixel-hook
BIN="$(swift build -c release --show-bin-path)"

APP="$ROOT/build/PixelTerminal.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN/PixelTerminal" "$BIN/pixel-hook" "$APP/Contents/MacOS/"
# libghostty-spm looks for its resource bundle (terminfo, shell integration) in Contents/Resources.
cp -R "$BIN/GhosttyKit_GhosttyTerminal.bundle" "$APP/Contents/Resources/"
# Office pane: vendored Pixel Agents web UI + our bridge script.
cp -R "$ROOT/Vendor/pixel-agents-webview" "$APP/Contents/Resources/pixel-agents-webview"
cp "$ROOT/Resources/office-bridge.js" "$ROOT/Resources/office-layout.json" "$APP/Contents/Resources/"

codesign --force --sign - "$APP/Contents/MacOS/pixel-hook"
codesign --force --sign - "$APP"
echo "Built $APP"
