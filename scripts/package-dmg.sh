#!/bin/bash
# Builds a distributable dist/AIIsland.dmg:
#   - universal (arm64 + x86_64) release binary in AIIsland.app
#   - adapters + installer bundled into the app's Resources
#   - "Install Hooks.command" (double-click on the target Mac)
#   - README.txt with Gatekeeper note (app is ad-hoc signed, not notarized)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VER=$(cat "$REPO_DIR/VERSION" 2>/dev/null || echo 1.0.0)
STAGE="$REPO_DIR/dist/dmg-stage"
APP="$STAGE/AIIsland.app"
DMG="$REPO_DIR/dist/AIIsland.dmg"
BUNDLE_ID="local.ai-island"

cd "$REPO_DIR"
# Universal build needs full Xcode; with only Command Line Tools fall back to
# the host arch (Apple Silicon).
if swift build -c release --arch arm64 --arch x86_64 2>/dev/null; then
  echo "Built universal binary."
  BIN="$REPO_DIR/.build/apple/Products/Release/AIIsland"
else
  echo "Universal build unavailable (needs full Xcode) — building host arch only."
  swift build -c release
  BIN="$REPO_DIR/.build/release/AIIsland"
fi

rm -rf "$STAGE" "$DMG"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/adapters" "$APP/Contents/Resources/scripts"
cp "$BIN" "$APP/Contents/MacOS/AIIsland"
cp "$REPO_DIR/adapters/"adapter-*.sh "$APP/Contents/Resources/adapters/"
cp "$REPO_DIR/scripts/install-hooks.sh" "$APP/Contents/Resources/scripts/"
if [ ! -f "$REPO_DIR/Resources/AppIcon.icns" ]; then
  swift "$REPO_DIR/scripts/make-icon.swift" >/dev/null
fi
cp "$REPO_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/Resources/adapters/"*.sh "$APP/Contents/Resources/scripts/"*.sh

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

# Double-clickable hook installer: prefers /Applications copy of the app,
# falls back to the mounted dmg's own Resources.
cat > "$STAGE/Install Hooks.command" <<'CMD'
#!/bin/bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
for CANDIDATE in "/Applications/AIIsland.app" "$HERE/AIIsland.app"; do
  RES="$CANDIDATE/Contents/Resources"
  if [ -f "$RES/scripts/install-hooks.sh" ]; then
    echo "Installing hooks from $CANDIDATE ..."
    ADAPTER_SRC="$RES/adapters" bash "$RES/scripts/install-hooks.sh" --copy-local
    echo
    echo "Done. Launch AI Island from /Applications (right-click → Open the first time)."
    exit 0
  fi
done
echo "AIIsland.app not found — drag it to /Applications first." >&2
exit 1
CMD
chmod +x "$STAGE/Install Hooks.command"

cat > "$STAGE/README.txt" <<'TXT'
AI Island — menu-bar/notch monitor for Claude Code, Codex, Gemini CLI (+ Codex Desktop & Antigravity, monitor-only)

Install on this Mac:
  1. Drag AIIsland.app to /Applications.
  2. Double-click "Install Hooks.command" (wires Claude/Codex/Gemini hooks;
     backs up each config to .bak; run it again anytime — it's idempotent).
  3. Open AIIsland.app. First launch: right-click → Open (app is not notarized;
     macOS warns about unidentified developer). If it still refuses:
       xattr -rd com.apple.quarantine /Applications/AIIsland.app
  4. Optional: approve the keychain prompt so the Claude usage meter works.

Requirements: macOS 14+, Xcode Command Line Tools (for /usr/bin/python3 used
by the hook adapters): xcode-select --install

Uninstall hooks: /Applications/AIIsland.app/Contents/Resources/scripts/install-hooks.sh --uninstall
TXT

ln -s /Applications "$STAGE/Applications"

hdiutil create -volname "AI Island" -srcfolder "$STAGE" -ov -format UDZO "$DMG" > /dev/null
echo "Created $DMG"

# Also leave a date-stamped copy. The unstamped name stays canonical so
# release.sh and the README download links keep working; the stamped one is
# what gets handed round (Drive, chat) where two builds of the same version
# would otherwise be indistinguishable.
STAMPED="$REPO_DIR/dist/AIIsland-$VER-$(date +%Y%m%d).dmg"
cp "$DMG" "$STAMPED"
echo "Created $STAMPED"
