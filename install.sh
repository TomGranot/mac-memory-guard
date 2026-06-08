#!/bin/bash
#
# install.sh — install Memory Guard as a background launchd agent.
#
# Copies the watchdog script to a stable location, generates a LaunchAgent
# from the template, and loads it. Safe to re-run (it reloads cleanly).

set -eu

LABEL="com.memoryguard.agent"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="${MEMORY_GUARD_HOME:-$HOME/.local/share/memory-guard}"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST="$PLIST_DIR/$LABEL.plist"
SCRIPT="$INSTALL_DIR/memory-guard.sh"
LOG="$INSTALL_DIR/memory-guard.log"

echo "Installing Memory Guard…"

mkdir -p "$INSTALL_DIR" "$PLIST_DIR"
install -m 0755 "$SRC_DIR/memory-guard.sh" "$SCRIPT"

# Generate the plist from the template with real paths.
sed -e "s|@SCRIPT@|$SCRIPT|g" -e "s|@LOG@|$LOG|g" \
    "$SRC_DIR/com.memoryguard.agent.plist.template" > "$PLIST"

# (Re)load the agent.
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo
echo "✅ Installed and running."
echo "   Script:  $SCRIPT"
echo "   Agent:   $PLIST"
echo "   Log:     $LOG"
echo
echo "Try it now:"
echo "   $SCRIPT --status   # show current pressure + top apps"
echo "   $SCRIPT --test     # force the alert dialog to appear"
echo
echo "Edit thresholds at the top of $SCRIPT, then re-run ./install.sh to reload."
