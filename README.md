# Adderall

A menu bar pill that keeps your Mac awake, lid shut included, for 1–24 hours or
indefinitely. It wraps `sudo pmset -a disablesleep 1` in a timer. If you forget
it's on and the Mac heats up in a bag or the battery runs low, it turns sleep
back on by itself and leaves a notification.

Requires macOS 13 or later.

## Install

```bash
git clone https://github.com/OWNER/adderall && ./adderall/install.sh
```

This builds the app from source (a few seconds; `git` on macOS already brings
the compiler), puts it in `~/Applications`, and starts it at login. It asks for
your password once.

Run the same script again to upgrade.

## What the password is for

`pmset disablesleep` needs root. The installer adds one file,
`/etc/sudoers.d/adderall`, that lets your user run exactly these two commands
without a password:

```
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset -a disablesleep 1
```

That means any program running as you can also turn sleep on or off. Nothing
else is allowed.

## Using it

Click the pill, pick a length, press **Stay awake**. The pill turns blue while
sleep is disabled.

- Up to 8 hours is **Standard**. Longer, or indefinite, is **XR**.
- Sleep comes back when the timer ends, when you press **Allow sleep**, or when
  you quit.
- With the lid shut and nothing plugged in, the built-in display is switched off
  within a minute (macOS would otherwise leave it lit under the lid). If an
  external display is connected, mirrored or extended, displays are left alone.
- After quitting, open Adderall from `~/Applications` to bring it back.
- If the app crashes it restarts and carries on with the same session.
- If sleep was already disabled when Adderall starts, it treats that as an
  indefinite session so the safety cutoffs apply.

## Safety cutoffs

Checked once a minute while sleep is disabled. Change them under **Safety** in
the popover.

| Cutoff | Trips when | Default |
|---|---|---|
| Overheat | Lid shut, no external display, and the battery is at or above the temperature (or macOS reports serious thermal pressure) for the whole "hot for" time | 40 °C for 3 minutes |
| Low battery | On battery power at or below the charge level | 10% |

When one trips, sleep is re-enabled and a notification says why. With the lid
shut the Mac goes to sleep straight away.

The 40 °C default is an estimate. To see what your Mac actually reads:

```bash
~/Applications/Adderall.app/Contents/MacOS/Adderall --status
```

## Checking what it did

The app logs every session change, every `pmset` call, each once-a-minute check
while a session runs, and every cutoff:

```bash
/usr/bin/log show --last 1h --style compact --predicate 'subsystem == "com.github.adderall"'
```

## Uninstall

```bash
./adderall/uninstall.sh
```

Re-enables sleep and removes the app, the login item, the sudoers file and the
saved settings.
