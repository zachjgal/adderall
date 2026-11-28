# Adderall

Better Amphetamine

![Asimov from Cowboy Bebop, high on Bloody Eye](bloody_eye.png)

## Install

Paste this into Terminal:

```bash
git clone https://github.com/zachjgal/adderall && ./adderall/install.sh
```

Type your password when it asks. A pill appears in your menu bar. That's it.

Needs macOS 13 or later. If macOS offers to install developer tools, accept,
then paste the line again.

## Use

Click the pill, drag the slider to how long you want (1–24 hours, or
indefinitely), and press **Stay awake**. The pill turns blue while your Mac is
being kept awake. Press **Allow sleep** to stop early.

Up to 8 hours is **Standard**. Longer is **XR**.

## It looks after your Mac

Keeping a closed laptop awake is how laptops cook in backpacks. While it is
keeping your Mac awake, Adderall checks once a minute and turns sleep back on
by itself if:

| | Trips when | Default |
|---|---|---|
| **It's overheating** | Lid shut, no external display, and the battery stays at or above the temperature for the whole time (or macOS reports serious thermal pressure) | 40 °C for 3 minutes |
| **The battery is low** | On battery power at or below the charge level | 10% |

You get a notification saying why, and with the lid shut the Mac goes to sleep
straight away. Change the numbers under **Safety** in the popover.

Also:

- With the lid shut and nothing plugged in, the built-in display is switched off
  within a minute (macOS would otherwise leave it lit under the lid). If an
  external display is connected, mirrored or extended, displays are left alone.
- Sleep comes back when the timer ends, when you press **Allow sleep**, or when
  you quit. After quitting, open Adderall from `~/Applications` to bring it back.
- If the app crashes it restarts and carries on with the same session.
- If sleep was already disabled when Adderall starts, it treats that as an
  indefinite session so the cutoffs still apply.

The 40 °C default is an estimate. To see what your Mac actually reads:

```bash
~/Applications/Adderall.app/Contents/MacOS/Adderall --status
```

## What the password is for

Adderall is a timer and a safety net around one command,
`sudo pmset -a disablesleep 1`, which needs root. The installer adds one file,
`/etc/sudoers.d/adderall`, that lets your user run exactly these two commands
without a password:

```
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset -a disablesleep 1
```

That means any program running as you can also turn sleep on or off. Nothing
else is allowed.

The installer builds the app from source (a few seconds), puts it in
`~/Applications`, and starts it at login. Run it again to upgrade.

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

Turns sleep back on and removes the app, the login item, the sudoers file and
the saved settings.
