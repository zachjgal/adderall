# Adderall — design

A macOS menu bar app that keeps the Mac awake (lid shut included) for a set
time, and turns sleep back on by itself if the Mac is cooking in a bag or the
battery is nearly empty.

## Why

`sudo pmset -a disablesleep 1` is the only thing that keeps a MacBook awake
with the lid shut, but it is a persistent system flag with no timer. Forget it,
put the laptop in a bag, and it runs hot until the battery dies. This wraps the
flag in a timer and a safety net.

## Goals

- One click to disable sleep for 1–24 hours or indefinitely.
- Sleep always comes back: on timer end, on quit, after a crash, on overheat
  with the lid shut, on low battery.
- Install is one line pasted into a terminal. No Xcode, no Homebrew, no paid
  developer account.

## Non-goals

- App Store, Homebrew, notarization, auto-update.
- Per-app or schedule-based rules.
- CPU die temperature (needs a private API on Apple Silicon).
- Preventing display sleep. This only touches `disablesleep`.

## Anti-goal

The app must never be the reason sleep stays off. Any state it cannot explain
is resolved toward the watchdog being armed, not toward silence.

## Constraints (verified on an M1 Pro, macOS 14.5, Command Line Tools only)

- `pmset -a disablesleep` needs root.
- The flag is readable without root: `IOPMrootDomain` → `SleepDisabled`.
- Lid state is readable without root: `AppleClamshellState`.
- Battery temperature is readable without root: `AppleSmartBattery` →
  `Temperature`, in hundredths of °C (read 3068 = 30.68 °C).
- A SwiftUI `MenuBarExtra` app with a `Slider` typechecks with plain `swiftc`.
- The `pill` / `pill.fill` symbols and `MenuBarExtra` both need macOS 13.
  **Minimum macOS: 13.**

## Approaches

| | A. App + sudoers rule (picked) | B. App + root daemon | C. Password prompt per toggle |
|---|---|---|---|
| Root | One-time rule allowing exactly two commands | Daemon runs as root | macOS admin prompt each time |
| App dies | launchd restarts it, session resumes | Daemon unaffected | Flag stuck on |
| Size | One Swift file + install script | About double | Smallest |
| Verdict | Covers everything asked | Only pays off with signed distribution | Watchdog cannot act with the lid shut |

Picked A: the repo is for GitHub users who will paste a terminal command.

## Design

### Pieces

- `Adderall.swift` — the whole app, one file.
- `install.sh` — builds, installs, grants the sudoers rule, starts the app.
- `uninstall.sh` — re-enables sleep, then removes everything install added.
- `README.md` — the one-line install and what the sudoers rule allows.

### Install

```bash
git clone https://github.com/OWNER/adderall && ./adderall/install.sh
```

Anyone who has `git` on macOS has the Command Line Tools, so `swiftc` is there.
`install.sh`:

1. `swiftc -O -parse-as-library Adderall.swift` into
   `~/Applications/Adderall.app` (bundle with `Info.plist`, `LSUIElement` true,
   ad-hoc signed with `codesign -s -`).
2. Writes the sudoers rule to a temp file, checks it with `visudo -cf`, and
   only then installs it as `/etc/sudoers.d/adderall` (root:wheel, 0440). This
   is the one `sudo` password prompt. A sudoers file that fails the check is
   never installed, because a broken one locks the user out of `sudo`.

   ```
   <user> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
   ```

3. Installs `~/Library/LaunchAgents/com.github.adderall.plist` with
   `RunAtLoad` and `KeepAlive = { SuccessfulExit = false }`, then loads it.
   That gives launch at login and restart after a crash, but not after Quit.

The script is safe to re-run; re-running is the upgrade path.

### The flag

- Set with `/usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0|1`. `-n` means it
  fails instead of hanging if the rule is missing; the popover then shows
  "Run install.sh again" in place of the controls.
- The icon and popover always show the real flag, read from `IOPMrootDomain`
  on every tick, never a cached belief.

### Menu bar icon

- Sleep allowed: `pill` symbol, standard template (gray, adapts to the bar).
- Sleep disabled: white `pill.fill` on a blue capsule, drawn by the app as a
  non-template image, in the style of the system screen-sharing indicator.

### Popover

```
┌──────────────────────────────────────┐
│  Adderall                  ● Awake   │
│                                      │
│  6 hours                   Standard  │
│  ├────────●──────────────────────┤   │
│  1h          8h               24h ∞  │
│                                      │
│  [          Stay awake          ]    │
│                                      │
│  ▸ Safety                            │
│     Overheat cutoff     [x]  40 °C   │
│     Hot for             3 min        │
│     Low battery cutoff  [x]  10 %    │
│                                      │
│  Quit                                │
└──────────────────────────────────────┘
```

- Slider has 25 stops: 1–24 hours, then ∞. It drags smoothly and snaps to the
  hour on release (a stepped macOS slider has no colored track).
- Up to 8 hours is **Standard**; past 8 hours, including ∞, is **XR**. A zone
  bar under the slider is blue for Standard and orange for XR, and the label
  switches with it. Orange, not red: it is the XR capsule's color, not a warning.
- While a session runs the slider is hidden; the popover shows the time left
  and **Allow sleep**. To change the length, allow sleep and start again.
- The app logs session changes, `pmset` calls, ticks and trips to the unified
  log under subsystem `com.github.adderall`.
- Opening the app by hand (after Quit) hands off to the LaunchAgent job, so
  there is one instance and it is the one launchd restarts after a crash.
- While a session runs, the button reads "Allow sleep" and the header shows
  the time left ("5h 42m left", or "Indefinite").
- Quit turns sleep back on before exiting.

### Session

- A session is an end time (or "indefinite"), saved in `UserDefaults`.
- One 60-second tick drives everything: compare the wall clock with the end
  time (never count ticks, the Mac may have been asleep), run the watchdog,
  refresh the icon.
- On launch:
  - saved session still in the future → resume it, set the flag to 1;
  - no saved session, flag is 0 → idle;
  - no saved session, flag is 1 (set by hand, or left over) → adopt it as an
    indefinite session so the watchdog is armed.
- Timer end turns sleep back on with no notification; that was the plan.

### Watchdog

Runs on every tick while the flag is 1. Either rule trips it.

| Rule | Armed when | Trips when | Default |
|---|---|---|---|
| Overheat | Lid shut and no external display online | Battery temperature at or above the threshold, or macOS thermal state `serious` or worse, on every tick for the "hot for" duration | 40 °C, 3 min |
| Low battery | On battery power | Charge at or below the threshold | 10 % |

A trip sets the flag to 0, ends the session, and posts a notification saying
which rule fired and the reading ("Sleep re-enabled: battery at 43 °C with the
lid shut"). Whenever a session ends with the lid shut and no external display,
the app also runs `pmset sleepnow` (no root needed), because clearing the flag
may not act on a lid that is already shut. The notification is waiting in
Notification Center on wake. If the flag could not be cleared, the notification
says so instead of claiming sleep was re-enabled.

The external-display condition is there because a shut lid on a desk with a
monitor is someone working, not a laptop in a bag.

On a Mac with no battery, both rules are inert.

### Built-in display under a shut lid

With sleep disabled, macOS leaves the built-in panel lit under a shut lid
(observed: `disp=awake` one minute after closing). On each tick, if a session is
running, the lid is shut, no external display is online and the built-in display
is awake, the app runs `pmset displaysleepnow` (no root needed). That command
sleeps every display, so it is never used while an external display is online,
mirrored or extended; macOS turns the built-in panel off itself in that case.

### Settings

In the popover, saved in `UserDefaults`: overheat on/off and °C, hot-for
minutes, low-battery on/off and %. Nothing else gets a knob. The tick interval
(60 s) and the Standard/XR boundary (8 h) are constants.

### Test

The watchdog decision is a pure function of (readings, settings, consecutive
hot ticks). `Adderall --self-test` runs a handful of asserts on it and exits;
`install.sh` runs that before installing.

## Calls made on the user's behalf

- Check every 60 s, not every 5 min, so "hot for a few minutes" is detectable.
- Battery temperature plus macOS thermal state as the heat signal; no private
  sensor API.
- Low-battery rule ignores lid state.
- "Everything configurable" narrowed to the four safety settings.
- A flag found set with no session is adopted, not cleared.
- Build from source at install time; no release binaries.
- Installs to `~/Applications`, so only the sudoers step needs root.

## Left to the builder

- Confirm on hardware that no display is reported online with the lid shut and
  `disablesleep 1`, and that the tick keeps firing in that state (opt out of
  App Nap if not).
- Confirm notifications post from an ad-hoc signed bundle after the permission
  prompt.
- The 40 °C default is an estimate. Log readings for a day of normal use and a
  bag test, then adjust.

## Open

- "Adderall" is a pharmaceutical trademark. Fine for a personal repo; a rename
  is cheap now and annoying later.
