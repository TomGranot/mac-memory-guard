#!/bin/bash
#
# uninstall.sh — remove Memory Guard completely.

set -u

LABEL="com.memoryguard.agent"
INSTALL_DIR="${MEMORY_GUARD_HOME:-$HOME/.local/share/memory-guard}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

echo "Uninstalling Memory Guard…"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST"
rm -rf "$INSTALL_DIR"

echo "✅ Removed agent, plist, and installed files."

if [ -f /etc/sudoers.d/memoryguard-purge ]; then
  echo
  echo "Note: the optional purge sudoers rule is still present. Remove it with:"
  echo "   sudo rm -f /etc/sudoers.d/memoryguard-purge"
fi
