#!/bin/bash
# Rebuilds Vendor/pixel-agents-webview from Pixel Agents at a pinned commit.
# Only needed when updating the vendored UI; building the app needs no Node.
# Requires: git, node, npm.  Usage: scripts/build-office-ui.sh [existing-checkout]
set -euo pipefail

REPO=https://github.com/pixel-agents-hq/pixel-agents.git
COMMIT=4dd14d6
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/pixel-agents-webview"
SRC="${1:-$ROOT/build/pixel-agents-src}"

if [ ! -d "$SRC/.git" ]; then
  git clone --filter=blob:none "$REPO" "$SRC"
fi
git -C "$SRC" fetch --quiet origin || true
git -C "$SRC" checkout --quiet "$COMMIT"
FULL=$(git -C "$SRC" rev-parse HEAD)

(cd "$SRC" && npm ci --ignore-scripts --no-audit --no-fund)
(cd "$SRC/webview-ui" && npm ci --ignore-scripts --no-audit --no-fund && npm run build)

rm -rf "$OUT"
mkdir -p "$OUT"
cp -R "$SRC/dist/webview/." "$OUT/"
# Marketing images in dist that the UI never loads.
rm -f "$OUT/Screenshot.jpg" "$OUT/banner.png" "$OUT/office.png" "$OUT/characters.png"

# The default cast lives in TypeScript (core/src/defaultCharacterProfiles.ts); the VS Code
# extension sends it to the UI at boot, so export it as JSON for our host to send.
TMP=$(mktemp -d)
(cd "$SRC" && node_modules/.bin/esbuild core/src/defaultCharacterProfiles.ts --bundle --format=esm \
  --platform=node --outfile="$TMP/p.mjs" --log-level=warning)
node -e "import('$TMP/p.mjs').then(m => process.stdout.write(JSON.stringify(m.DEFAULT_CHARACTER_PROFILES)))" \
  > "$OUT/default-character-profiles.json"
rm -rf "$TMP"

cp "$SRC/LICENSE" "$OUT/LICENSE"
cat > "$OUT/NOTICE" <<EOF
Pixel Agents webview UI (built output, unmodified)
Source: $REPO
Commit: $FULL
License: MIT (see LICENSE), Copyright (c) 2026 Pablo De Lucca
Art: the pixel art is based on JIK-A-4's Metro City pack
     (https://jik-a-4.itch.io/metrocity-free-topdown-character-pack), as credited by Pixel Agents.
Built with: npm ci --ignore-scripts (repo root and webview-ui), npm run build (webview-ui).
default-character-profiles.json is DEFAULT_CHARACTER_PROFILES from core/src/defaultCharacterProfiles.ts, exported as JSON.
EOF
echo "Vendored $FULL into $OUT ($(du -sh "$OUT" | cut -f1))"
