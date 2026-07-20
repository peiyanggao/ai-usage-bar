#!/bin/zsh
set -euo pipefail

# Build "AI Usage Bar.app" and install it into /Applications, then relaunch it.
# Usage: ./scripts/install.sh
# Honors the same CODESIGN_IDENTITY override as build-app.sh.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="/Applications/AI Usage Bar.app"

APP="$("$ROOT/scripts/build-app.sh" | tail -1)"

# Replace any running instance and the old install.
pkill -f "AI Usage Bar.app" 2>/dev/null || true
sleep 1
rm -rf "$DEST"
ditto "$APP" "$DEST"
codesign -v "$DEST"

open "$DEST"
echo "Installed and launched: $DEST"
