#!/bin/bash
# Install (or refresh) the OneDrive watchdog LaunchAgent. Idempotent.
#   ./install.sh              install / reload
#   ./install.sh --uninstall  remove it
set -e

LABEL="local.onedrive-watchdog"
SRC="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

if [ "${1:-}" = "--uninstall" ]; then
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "✓ $LABEL removed (state in ~/.config/onedrive-watchdog left alone)"
    exit 0
fi

chmod +x "$SRC/watch.sh"
mkdir -p "$HOME/Library/LaunchAgents"

sed -e "s|WATCHDOG_PATH|$SRC/watch.sh|g" \
    -e "s|HOME_PLACEHOLDER|$HOME|g" \
    "$SRC/$LABEL.plist" > "$PLIST"

# bootout first so a re-run reloads cleanly. bootstrap can transiently fail
# ("Bootstrap failed: 5") while the previous instance drains — retry once.
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
if ! launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; then
    sleep 1
    launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null || true
fi

if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    echo "✓ $LABEL loaded into $DOMAIN"
    echo "  log:   ~/Library/Logs/onedrive-watchdog.log"
    echo "  pause: touch ~/.config/onedrive-watchdog/paused"
else
    echo "✗ failed to load — check Console.app"
    exit 1
fi
