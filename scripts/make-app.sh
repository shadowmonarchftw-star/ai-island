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
mkdir -p "$APP/Contents/MacOS"
cp "$REPO_DIR/.build/release/AIIsland" "$APP/Contents/MacOS/AIIsland"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>AIIsland</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>AI Island</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VER</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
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
    <key>KeepAlive</key><false/>
</dict>
</plist>
PLIST
  launchctl unload "$PLIST_PATH" 2>/dev/null || true
  launchctl load "$PLIST_PATH"
  echo "Installed LaunchAgent: $PLIST_PATH (starts at login, started now)"
fi
