#!/bin/bash
# Builds a release binary and wraps it in dist/AIIsland.app (menu-bar-only,
# no Dock icon). Optionally installs launch-at-login.
#
# Usage:
#   scripts/make-app.sh                  # build dist/AIIsland.app
#   scripts/make-app.sh --install-login  # also add a LaunchAgent for login start
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VER=$(cat "$REPO_DIR/VERSION" 2>/dev/null || echo 1.0.0)
APP="$REPO_DIR/dist/AIIsland.app"
BUNDLE_ID="local.ai-island"

cd "$REPO_DIR"
swift build -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$REPO_DIR/.build/release/AIIsland" "$APP/Contents/MacOS/AIIsland"

# Regenerate the icon only if it is missing — it is committed, so a normal
# build never pays for this. See scripts/make-icon.swift.
if [ ! -f "$REPO_DIR/Resources/AppIcon.icns" ]; then
  swift "$REPO_DIR/scripts/make-icon.swift" >/dev/null
fi
cp "$REPO_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>AIIsland</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>AI Island</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VER</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

codesign --force -s - "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install-login" ]; then
  PLIST_PATH="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
  mkdir -p "$(dirname "$PLIST_PATH")"
  cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$BUNDLE_ID</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/AIIsland</string></array>
    <key>RunAtLoad</key><true/>
    <!-- Restart only on abnormal exit. A crash or a kill brings the island
         back; quitting from the menu, or the single-instance guard standing
         down for an already-running copy, both exit 0 and stay quit. Without
         this an agent hook can hit a dead island and silently fall back to a
         terminal prompt, which looks like the island "missing" a request. -->
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardOutPath</key><string>$HOME/Library/Logs/AIIsland/launchd.log</string>
    <key>StandardErrorPath</key><string>$HOME/Library/Logs/AIIsland/launchd.log</string>
</dict>
</plist>
PLIST
  mkdir -p "$HOME/Library/Logs/AIIsland"
  launchctl unload "$PLIST_PATH" 2>/dev/null || true
  # launchd has to own the process, or KeepAlive is useless: a copy started by
  # hand (Finder, `open`) already holds the port, so launchd's copy hits the
  # single-instance guard, exits 0, and launchd records a clean exit and never
  # restarts anything. Clear strays first, then let launchd start it.
  pkill -f "AIIsland.app/Contents/MacOS/AIIsland" 2>/dev/null || true
  sleep 1
  launchctl load "$PLIST_PATH"
  echo "Installed LaunchAgent: $PLIST_PATH (starts at login, restarts on crash)"
fi
