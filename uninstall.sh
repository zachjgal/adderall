#!/bin/bash
# Re-enables sleep and removes everything install.sh added.
# No `set -e`: each step must run even if an earlier thing is already gone.
set -uo pipefail

label=com.github.adderall

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null

if sudo /usr/bin/pmset -a disablesleep 0; then
    echo "Sleep is enabled."
else
    echo "Could not re-enable sleep. Run: sudo pmset -a disablesleep 0" >&2
fi
sudo rm -f /etc/sudoers.d/adderall

rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Applications/Adderall.app"
defaults delete "$label" 2>/dev/null

echo "Adderall removed."
