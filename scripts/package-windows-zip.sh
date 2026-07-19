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
mkdir -p "$STAGE/adapters"
cp -R "$REPO_DIR/windows" "$STAGE/windows"
cp "$REPO_DIR/adapters/ai-island-opencode.js" "$STAGE/adapters/"
cp "$REPO_DIR/VERSION" "$STAGE/" 2>/dev/null || true
cd "$REPO_DIR/dist/win-stage"
zip -rq "$OUT" AIIsland -x "*/__pycache__/*"
echo "Created $OUT"
