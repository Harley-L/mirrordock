#!/bin/bash
# Stop MirrorDock and remove the app, LaunchAgent and log.
set -uo pipefail
LABEL="local.mirrordock"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/Library/Logs/mirrordock.log"
rm -rf "$HOME/Applications/MirrorDock.app"
tccutil reset Accessibility "$LABEL" >/dev/null 2>&1
echo "MirrorDock removed."
