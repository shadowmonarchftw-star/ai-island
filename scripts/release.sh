#!/bin/bash
# Cuts a GitHub release the in-app update checker can find:
#   scripts/release.sh            # release current VERSION
# Builds the dmg, tags vVERSION, creates the release with the dmg attached.
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"
VER=$(cat VERSION)
command -v gh >/dev/null || { echo "needs GitHub CLI (gh) authenticated"; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "working tree not clean — commit first"; exit 1; }

./scripts/package-dmg.sh
gh release create "v$VER" dist/AIIsland.dmg \
  --title "AI Island v$VER" \
  --notes "See commit history for changes." \
  --latest
echo "Released v$VER — the update checker on other machines will now offer it."
