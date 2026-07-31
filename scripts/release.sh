#!/bin/bash
# Cuts a GitHub release the in-app update checker can find:
#   scripts/release.sh            # release current VERSION
# Builds both artifacts, tags vVERSION, creates the release with the macOS dmg
# and the Windows zip attached.
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_DIR"
VER=$(cat VERSION)
command -v gh >/dev/null || { echo "needs GitHub CLI (gh) authenticated"; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "working tree not clean — commit first"; exit 1; }

./scripts/package-dmg.sh
./scripts/package-windows-zip.sh
# Both platforms ship from the same release: the README points Windows users
# at Releases too, and a release carrying only the dmg strands them.
gh release create "v$VER" dist/AIIsland.dmg dist/AIIsland-windows.zip \
  --title "AI Island v$VER" \
  --notes "**Requires macOS 14 or later** (was 13). Every Apple Silicon Mac runs 14+, so this
should affect nobody in practice — but a Mac still on Ventura will not launch this build.

macOS: AIIsland.dmg — see README for the Gatekeeper step (the app is unsigned).
Windows: AIIsland-windows.zip — unzip, then run windows\\install_hooks.py for CLI agents.

See the commit history for what changed." \
  --latest
echo "Released v$VER with the dmg and the Windows zip."
echo "The in-app update checker on other machines will now find it."
