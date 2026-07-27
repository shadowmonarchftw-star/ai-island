#!/bin/bash
# Builds dist/AIIsland-windows.zip — everything a Windows machine needs,
# shareable directly (no GitHub access required on the receiving end).
# Recipient: unzip, then double-click windows\ai_island.pyw (needs Python 3.9+),
# and run `python windows\install_hooks.py` for CLI-agent hooks.
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$REPO_DIR/dist/AIIsland-windows.zip"
STAGE="$REPO_DIR/dist/win-stage/AIIsland"

rm -rf "$REPO_DIR/dist/win-stage" "$OUT"
mkdir -p "$STAGE/adapters" "$STAGE/scripts"
cp -R "$REPO_DIR/windows" "$STAGE/windows"
cp "$REPO_DIR/adapters/ai-island-opencode.js" "$STAGE/adapters/"
# Bash adapters + remote installer: needed only to set up SSH remote hosts
# (run from Git Bash/WSL: scripts/setup-remote.sh user@host).
cp "$REPO_DIR"/adapters/adapter-*.sh "$STAGE/adapters/"
cp "$REPO_DIR/scripts/install-hooks.sh" "$REPO_DIR/scripts/setup-remote.sh" "$STAGE/scripts/"
cp "$REPO_DIR/VERSION" "$STAGE/" 2>/dev/null || true
cd "$REPO_DIR/dist/win-stage"
zip -rq "$OUT" AIIsland -x "*/__pycache__/*"
echo "Created $OUT"

# Date-stamped copy for hand-off (Drive, chat); the unstamped name stays
# canonical for release.sh and the README download links.
VER=$(cat "$REPO_DIR/VERSION" 2>/dev/null || echo 1.0.0)
STAMPED="$REPO_DIR/dist/AIIsland-windows-$VER-$(date +%Y%m%d).zip"
cp "$OUT" "$STAMPED"
echo "Created $STAMPED"
