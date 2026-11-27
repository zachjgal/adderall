#!/bin/bash
# Re-enables sleep and removes everything install.sh added.
# No `set -e`: after sleep is back on, each step must run even if its target is already gone.
set -uo pipefail

label=com.github.adderall

# First, and fatal on failure: never remove the app while leaving sleep disabled.
if ! sudo /usr/bin/pmset -a disablesleep 0; then
    echo "Could not re-enable sleep, so nothing was removed." >&2
    exit 1
fi
echo "Sleep is enabled."

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null
# Before anything that can be cancelled: a saved session would turn sleep off again at next launch.
defaults delete "$label" 2>/dev/null

sudo rm -f /etc/sudoers.d/adderall
rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Applications/Adderall.app"

echo "Adderall removed."
