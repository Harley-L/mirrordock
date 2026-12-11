#!/bin/bash
# Build MirrorDock.app and install it as a per-user LaunchAgent.
set -euo pipefail

LABEL="local.mirrordock"   # also the app's bundle ID, which Accessibility permission is tied to
APP="$HOME/Applications/MirrorDock.app"
BIN="$APP/Contents/MacOS/mirrordock"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/mirrordock.log"
DOMAIN="gui/$(id -u)"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

cdhash() { codesign -dvvv "$APP" 2>&1 | awk -F= '/^CDHash=/{print $2}' || true; }

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install the Xcode Command Line Tools first:"
  echo "  xcode-select --install"
  exit 1
fi

echo "==> Building MirrorDock.app"
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
OLD_HASH=$(cdhash)
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cd "$SRC_DIR"
swiftc -O -swift-version 5 mirrordock.swift -o "$BIN"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.mirrordock</string>
  <key>CFBundleName</key><string>MirrorDock</string>
  <key>CFBundleExecutable</key><string>mirrordock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force --sign - --identifier "$LABEL" "$APP" 2>/dev/null

# macOS ties the Accessibility grant to the app's exact signature. If the build changed,
# the old grant is dead weight: clear it so System Settings doesn't show a stale,
# switched-on duplicate that does nothing. Unchanged builds keep their permission.
if [ "$OLD_HASH" != "$(cdhash)" ]; then
  tccutil reset Accessibility "$LABEL" >/dev/null 2>&1 || true
fi

echo "==> Installing LaunchAgent ($PLIST)"
rm -f "$LOG"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$BIN</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>StandardErrorPath</key>
	<string>$LOG</string>
</dict>
</plist>
PLIST
plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "$DOMAIN" "$PLIST"

sleep 2
if ! launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -q "state = running"; then
  echo "!! MirrorDock did not start. Check $LOG"
  exit 1
fi

if grep -q "mirrordock: running" "$LOG" 2>/dev/null; then
  echo "==> MirrorDock is running."
else
  echo "==> MirrorDock is waiting for Accessibility permission."
  echo "    Turn on 'MirrorDock' in System Settings > Privacy & Security > Accessibility."
  echo "    It starts working within 2 seconds, no restart needed."
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
fi

