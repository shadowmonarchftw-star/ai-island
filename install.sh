#!/bin/bash
# AI Island — macOS one-command install:
#   curl -fsSL https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.sh | bash
# Clones + builds locally (no Gatekeeper friction — nothing quarantined),
# installs the app to /Applications, wires agent hooks, launches.
# Re-running updates everything in place. Flags: --no-hooks --no-launch
set -euo pipefail

REPO="${AI_ISLAND_REPO:-https://github.com/shadowmonarchftw-star/ai-island.git}"
SRC="${AI_ISLAND_SRC:-$HOME/.aiisland/src}"
APPDIR="${AI_ISLAND_APPDIR:-/Applications}"
HOOKS=1; LAUNCH=1
for arg in "$@"; do
  case "$arg" in
    --no-hooks) HOOKS=0 ;;
    --no-launch) LAUNCH=0 ;;
  esac
done

echo "==> AI Island installer"

if ! xcode-select -p >/dev/null 2>&1; then
  echo "Xcode Command Line Tools required. Starting install — re-run this script after it finishes."
  xcode-select --install || true
  exit 1
fi

# If this script runs from inside a checkout (private-repo flow: clone
# manually with your own git auth, then run install.sh), use that checkout.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-/dev/null}")" 2>/dev/null && pwd || true)"
if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/Package.swift" ]; then
  SRC="$SCRIPT_DIR"
  echo "==> Using checkout at $SRC"
  git -C "$SRC" pull --ff-only --quiet 2>/dev/null || true
elif [ -d "$SRC/.git" ]; then
  echo "==> Updating $SRC"
  git -C "$SRC" pull --ff-only --quiet
else
  echo "==> Cloning to $SRC"
  mkdir -p "$(dirname "$SRC")"
  git clone --depth 1 --quiet "$REPO" "$SRC"
fi

echo "==> Building (first build takes ~1 min)"
"$SRC/scripts/make-app.sh" > /dev/null

echo "==> Installing to $APPDIR/AIIsland.app"
pkill -x AIIsland 2>/dev/null || true
rm -rf "$APPDIR/AIIsland.app"
cp -R "$SRC/dist/AIIsland.app" "$APPDIR/"

if [ "$HOOKS" = "1" ]; then
  echo "==> Wiring agent hooks (configs backed up to .bak)"
  "$SRC/scripts/install-hooks.sh"
fi

if [ "$LAUNCH" = "1" ]; then
  open "$APPDIR/AIIsland.app"
fi

cat <<'NOTES'

Done. Island is at the top of your screen — hover it.

Next steps:
  - Codex CLI users: run /hooks inside Codex once and trust the new hooks
  - Approve the keychain prompt if you want the Claude usage meter
  - Settings: right-click the grid icon in the menu bar
  - Update any time: re-run this installer
  - Uninstall: ~/.aiisland/src/scripts/install-hooks.sh --uninstall
               && rm -rf /Applications/AIIsland.app ~/.aiisland
NOTES
