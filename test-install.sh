#!/bin/bash
# End-to-end test of install.sh / uninstall.sh against real macOS: real sudoers file,
# real launchd job, real sleep flag. It reinstalls and then REMOVES Adderall, so it only
# runs on a throwaway CI machine (GitHub's macOS runners have passwordless sudo).
set -euo pipefail
cd "$(dirname "$0")"

if [ "${CI:-}" != "true" ]; then
    echo "CI only: this reinstalls and then uninstalls Adderall and toggles the sleep flag." >&2
    exit 1
fi

label=com.github.adderall
job="gui/$(id -u)/$label"
app="$HOME/Applications/Adderall.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
bin="$app/Contents/MacOS/Adderall"

flag() { pmset -g | awk '/SleepDisabled/ {print $2}'; }
running() { pgrep -f "$bin" > /dev/null; }
instances() { pgrep -f "$bin" | wc -l | tr -d ' '; }

fail() {
    echo "FAIL: $1" >&2
    echo "--- diagnostics" >&2
    pmset -g | grep -i sleep >&2 || true
    launchctl print "$job" 2>&1 | grep -E "state|pid|last exit" >&2 || true
    defaults read "$label" >&2 2>&1 || true
    /usr/bin/log show --last 5m --style compact --predicate "subsystem == \"$label\"" 2>&1 | tail -30 >&2 || true
    exit 1
}
pass() { echo "ok: $1"; }

# wait_for <seconds> <description> <command...>: poll once a second until the command succeeds.
wait_for() {
    local seconds="$1" what="$2"
    shift 2
    for _ in $(seq "$seconds"); do
        if "$@"; then pass "$what"; return; fi
        sleep 1
    done
    fail "$what (waited ${seconds}s)"
}
flag_is() { [ "$(flag)" = "$1" ]; }
one_instance() { [ "$(instances)" = "1" ]; }
not_running() { ! running; }

echo "== install"
./install.sh
[ -f /etc/sudoers.d/adderall ] || fail "sudoers file missing"
[ "$(stat -f '%Su:%Sg %Lp' /etc/sudoers.d/adderall)" = "root:wheel 440" ] || fail "sudoers file owner or mode wrong"
sudo visudo -c > /dev/null || fail "sudoers configuration no longer validates"
pass "sudoers rule installed, root:wheel 0440, configuration valid"
[ -f "$plist" ] || fail "LaunchAgent plist missing"
[ -x "$bin" ] || fail "app binary missing"
wait_for 20 "app is running under launchd" running

echo "== the two allowed commands work without a password"
sudo -n /usr/bin/pmset -a disablesleep 1 || fail "pmset disablesleep 1 refused"
wait_for 5 "sleep flag reads 1" flag_is 1
sudo -n /usr/bin/pmset -a disablesleep 0 || fail "pmset disablesleep 0 refused"
wait_for 5 "sleep flag reads 0" flag_is 0

echo "== the app resumes a saved session, then ends it when the timer runs out"
defaults write "$label" sessionActive -bool true
defaults write "$label" sessionEnd "<real>$(($(date +%s) + 30))</real>"
launchctl kickstart -k "$job"
wait_for 20 "app turned the sleep flag on for the resumed session" flag_is 1
wait_for 100 "app turned the sleep flag off when the session expired" flag_is 0

echo "== upgrade: running install.sh again leaves one instance"
./install.sh
wait_for 20 "app is running after reinstall" running
sleep 2
one_instance || fail "expected 1 instance after reinstall, found $(instances)"
pass "exactly one instance"

echo "== crash: launchd restarts the app"
pkill -9 -f "$bin"
wait_for 30 "app came back after kill -9" running

echo "== uninstall"
sudo -n /usr/bin/pmset -a disablesleep 1
./uninstall.sh
wait_for 10 "app is no longer running" not_running
flag_is 0 || fail "uninstall left sleep disabled"
[ ! -e /etc/sudoers.d/adderall ] || fail "sudoers file left behind"
[ ! -e "$plist" ] || fail "LaunchAgent plist left behind"
[ ! -e "$app" ] || fail "app left behind"
pass "sleep enabled; sudoers file, login item and app removed"

echo "All install checks passed."
