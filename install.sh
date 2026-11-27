#!/bin/bash
# Builds Adderall, installs it to ~/Applications, lets it toggle sleep without a
# password, and starts it at login. Safe to re-run; re-running is how you upgrade.
set -euo pipefail
cd "$(dirname "$0")"

label=com.github.adderall
app="$HOME/Applications/Adderall.app"
plist="$HOME/Library/LaunchAgents/$label.plist"
user="$(id -un)"
domain="gui/$(id -u)"

if [ "$(id -u)" -eq 0 ]; then
    echo "Run without sudo; it will ask for your password when needed." >&2
    exit 1
fi
if ! [[ "$user" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Username '$user' has characters this script won't write into sudoers." >&2
    exit 1
fi

./build.sh "$HOME/Applications"

# The only two commands Adderall may run as root.
rule="$(mktemp)"
trap 'rm -f "$rule"' EXIT
echo "$user ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1" > "$rule"

echo "Adderall needs your password once, to allow those two pmset commands."
# A sudoers file with a syntax error locks you out of sudo, so check before installing.
if ! sudo visudo -cf "$rule"; then
    echo "Generated sudoers rule failed validation; nothing was installed." >&2
    exit 1
fi
sudo install -o root -g wheel -m 0440 "$rule" /etc/sudoers.d/adderall
# -k ignores the password you just typed, so this proves the rule itself works.
if ! sudo -k -n -l /usr/bin/pmset -a disablesleep 0 > /dev/null; then
    echo "The sudoers rule was installed but is not taking effect." >&2
    exit 1
fi

mkdir -p "$(dirname "$plist")"
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array><string>$app/Contents/MacOS/Adderall</string></array>
    <!-- Tells the app it is the launchd job; opened any other way, it hands off to this job. -->
    <key>EnvironmentVariables</key><dict><key>ADDERALL_AGENT</key><string>1</string></dict>
    <key>RunAtLoad</key><true/>
    <!-- Restart after a crash, but not after Quit. -->
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
</dict>
</plist>
EOF

launchctl bootout "$domain/$label" 2>/dev/null || true
# bootstrap fails if the old instance is still shutting down.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "$domain/$label" > /dev/null 2>&1 || break
    sleep 0.5
done
launchctl bootstrap "$domain" "$plist"

echo "Adderall is in your menu bar."
