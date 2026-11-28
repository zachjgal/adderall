import AppKit
import IOKit
import IOKit.ps
import SwiftUI
import UserNotifications
import os

// Read with: log show --last 1h --predicate 'subsystem == "com.github.adderall"' --style compact
let logger = Logger(subsystem: "com.github.adderall", category: "watchdog")

// MARK: - Decision logic (pure; covered by --self-test)

struct Readings {
    var flagOn: Bool
    var lidShut: Bool
    var externalDisplay: Bool
    var builtinDisplayAwake: Bool
    var onBattery: Bool
    var batteryPercent: Int?   // nil: no battery
    var batteryTempC: Double?  // nil: no battery
    var thermalSerious: Bool
}

struct Settings: Equatable {
    var overheatOn = true
    var overheatC = 40.0
    var hotMinutes = 3
    var lowBatteryOn = true
    var lowBatteryPercent = 10

    /// Values can arrive out of range via `defaults write`.
    var clamped: Settings {
        var c = self
        c.overheatC = min(max(overheatC, 20), 60)
        c.hotMinutes = min(max(hotMinutes, 1), 30)
        c.lowBatteryPercent = min(max(lowBatteryPercent, 1), 50)
        return c
    }
}

enum Trip: Equatable {
    case overheat(tempC: Double?)  // nil: macOS thermal state tripped it, not battery temperature
    case lowBattery(percent: Int)

    var message: String {
        switch self {
        case .overheat(let tempC?): return "Battery reached \(Int(tempC.rounded())) °C with the lid shut."
        case .overheat(nil): return "The Mac was overheating with the lid shut."
        case .lowBattery(let percent): return "Battery was down to \(percent)%."
        }
    }
}

enum Session: Equatable { case idle, until(Date), indefinite }

/// Called once per 60 s tick, so `hotTicks` consecutive hot ticks is minutes spent hot.
func watchdog(_ r: Readings, _ s: Settings, hotTicks: inout Int) -> Trip? {
    guard r.flagOn else { hotTicks = 0; return nil }
    if s.lowBatteryOn, r.onBattery, let percent = r.batteryPercent, percent <= s.lowBatteryPercent {
        return .lowBattery(percent: percent)
    }
    let tooWarm = r.batteryTempC.map { $0 >= s.overheatC } ?? false
    // An external display means a desk in clamshell mode, not a bag.
    let hot = s.overheatOn && r.lidShut && !r.externalDisplay && (tooWarm || r.thermalSerious)
    hotTicks = hot ? hotTicks + 1 : 0
    guard hot, hotTicks >= s.hotMinutes else { return nil }
    return .overheat(tempC: tooWarm ? r.batteryTempC : nil)
}

func sessionOnLaunch(saved: Session, flagOn: Bool, now: Date) -> Session {
    switch saved {
    case .until(let end): return end > now ? saved : .idle
    case .indefinite: return saved
    // A flag we did not set still gets a watchdog.
    case .idle: return flagOn ? .indefinite : .idle
    }
}

func sessionOnTick(_ session: Session, flagOn: Bool, now: Date) -> Session {
    guard flagOn else { return .idle }  // turned off by hand: respect it
    switch session {
    case .until(let end): return end > now ? session : .idle
    case .indefinite: return session
    case .idle: return .indefinite
    }
}

func notificationText(_ trip: Trip, sleepRestored: Bool) -> (title: String, body: String) {
    sleepRestored
        ? ("Sleep re-enabled", trip.message)
        : ("Couldn't re-enable sleep", trip.message + " Run install.sh again.")
}

/// Clearing the flag re-arms sleep but may not act on a lid that is already shut,
/// so a session that ends in a bag asks for sleep explicitly.
func shouldSleepNow(_ r: Readings) -> Bool {
    !r.flagOn && r.lidShut && !r.externalDisplay
}

/// With sleep disabled, the built-in panel can stay lit under a shut lid: heat against the
/// screen and battery drain in a bag. `pmset displaysleepnow` sleeps every display, so it is
/// only used when no external display is online; mirrored or extended, an external display
/// keeps its picture, and macOS turns the built-in panel off itself in that case.
func shouldSleepDisplay(_ r: Readings) -> Bool {
    r.flagOn && r.lidShut && !r.externalDisplay && r.builtinDisplayAwake
}

/// pmset's change may reach the registry a moment after pmset exits; wait for it to show.
func awaitFlag(_ want: Bool, attempts: Int = 10, read: () -> Bool) -> Bool {
    for attempt in 1...attempts {
        if read() == want { return true }
        if attempt < attempts { usleep(100_000) }
    }
    return false
}

// MARK: - System

private func registryValue(_ serviceClass: String, _ key: String) -> Any? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(serviceClass))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
}

private func readBattery() -> (onBattery: Bool, percent: Int?) {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    for source in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
        guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
              d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = d[kIOPSCurrentCapacityKey] as? Int,
              let max = d[kIOPSMaxCapacityKey] as? Int, max > 0
        else { continue }
        return (d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue, current * 100 / max)
    }
    return (false, nil)
}

/// Online, not active: the online list still includes displays that are mirroring another.
private func readDisplays() -> (external: Bool, builtinAwake: Bool) {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return (false, false) }
    let online = ids.prefix(Int(count))
    return (online.contains { CGDisplayIsBuiltin($0) == 0 },
            online.contains { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 })
}

func readSystem() -> Readings {
    let battery = readBattery()
    let displays = readDisplays()
    return Readings(
        flagOn: registryValue("IOPMrootDomain", "SleepDisabled") as? Bool ?? false,
        lidShut: registryValue("IOPMrootDomain", "AppleClamshellState") as? Bool ?? false,
        externalDisplay: displays.external,
        builtinDisplayAwake: displays.builtinAwake,
        onBattery: battery.onBattery,
        batteryPercent: battery.percent,
        // Reported in hundredths of a degree Celsius.
        batteryTempC: (registryValue("AppleSmartBattery", "Temperature") as? Double).map { $0 / 100 },
        thermalSerious: ProcessInfo.processInfo.thermalState.rawValue
            >= ProcessInfo.ThermalState.serious.rawValue)
}

/// Needs the sudoers rule from install.sh; `-n` makes it fail instead of prompting without one.
func pmsetDisableSleep(_ on: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

/// `sleepnow` and `displaysleepnow` need no root.
private func pmsetNow(_ verb: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = [verb]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

func statusLine(_ r: Readings, now: Date = Date()) -> String {
    [ISO8601DateFormatter().string(from: now),
     "flag=\(r.flagOn ? "on" : "off")",
     "lid=\(r.lidShut ? "shut" : "open")",
     "ext=\(r.externalDisplay ? "yes" : "no")",
     "disp=\(r.builtinDisplayAwake ? "awake" : "asleep")",
     "power=\(r.onBattery ? "battery" : "ac")",
     "pct=\(r.batteryPercent.map(String.init) ?? "-")",
     "temp=\(r.batteryTempC.map { String(format: "%.1f", $0) } ?? "-")",
     "thermal=\(r.thermalSerious ? "serious" : "ok")"].joined(separator: " ")
}

// MARK: - Self-test (`Adderall --self-test`)

@MainActor func runSelfTest() -> Never {
    var passed = 0
    func check(_ name: String, _ ok: Bool) {
        guard ok else { print("FAILED: \(name)"); exit(1) }
        passed += 1
    }
    /// Feeds readings through one shared consecutive-hot-tick counter, as the 60 s tick does.
    func run(_ readings: [Readings], _ s: Settings) -> (trips: [Trip?], hotTicks: Int) {
        var n = 0
        var trips: [Trip?] = []
        for r in readings { trips.append(watchdog(r, s, hotTicks: &n)) }
        return (trips, n)
    }
    func with(_ r: Readings, _ change: (inout Readings) -> Void) -> Readings {
        var copy = r
        change(&copy)
        return copy
    }

    let s = Settings()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let later = now.addingTimeInterval(3600)
    let earlier = now.addingTimeInterval(-1)
    let hot = Readings(flagOn: true, lidShut: true, externalDisplay: false, builtinDisplayAwake: false,
                       onBattery: true, batteryPercent: 80, batteryTempC: 43.0, thermalSerious: false)
    let cool = with(hot) { $0.batteryTempC = 30.0 }
    let none5: [Trip?] = [nil, nil, nil, nil, nil]

    // Watchdog: overheat
    check("overheatNeedsThreeTicks",
          run([hot, hot, hot], s).trips == [nil, nil, .overheat(tempC: 43.0)])
    let reset = run([hot, hot, cool, hot], s)
    check("coolTickResetsCount", reset.trips == [nil, nil, nil, nil] && reset.hotTicks == 1)
    let open = run(Array(repeating: with(hot) { $0.lidShut = false }, count: 5), s)
    check("lidOpenNeverOverheats", open.trips == none5 && open.hotTicks == 0)
    check("externalDisplayNeverOverheats",
          run(Array(repeating: with(hot) { $0.externalDisplay = true }, count: 5), s).trips == none5)
    check("thermalStateAloneTrips",
          run(Array(repeating: with(cool) { $0.thermalSerious = true }, count: 3), s).trips
            == [nil, nil, .overheat(tempC: nil)])
    var overheatOff = s
    overheatOff.overheatOn = false
    check("overheatOffNeverTrips", run(Array(repeating: hot, count: 5), overheatOff).trips == none5)

    // Watchdog: low battery
    let lowOpen = with(cool) { $0.lidShut = false; $0.batteryPercent = 10 }
    check("lowBatteryTrips", run([lowOpen], s).trips == [.lowBattery(percent: 10)])
    check("lowBatteryIgnoredOnPower",
          run([with(lowOpen) { $0.onBattery = false; $0.batteryPercent = 5 }], s).trips == [nil])
    check("lowBatteryAt11DoesNotTrip",
          run([with(lowOpen) { $0.batteryPercent = 11 }], s).trips == [nil])

    // Watchdog: inert cases
    check("flagOffNeverTrips",
          run([with(hot) { $0.flagOn = false; $0.batteryPercent = 5 }], s).trips == [nil])
    check("noBatteryIsInert",
          run(Array(repeating: with(hot) { $0.batteryPercent = nil; $0.batteryTempC = nil }, count: 5), s)
            .trips == none5)

    // Settings
    let clamped = Settings(overheatC: 500, hotMinutes: 0, lowBatteryPercent: 0).clamped
    check("settingsAreClamped",
          clamped.overheatC == 60 && clamped.hotMinutes == 1 && clamped.lowBatteryPercent == 1)

    // Notification copy
    check("tripMessages",
          Trip.overheat(tempC: 43.2).message == "Battery reached 43 °C with the lid shut."
            && Trip.overheat(tempC: nil).message == "The Mac was overheating with the lid shut."
            && Trip.lowBattery(percent: 9).message == "Battery was down to 9%.")

    let restored = notificationText(.lowBattery(percent: 9), sleepRestored: true)
    check("notificationSaysRestored",
          restored.title == "Sleep re-enabled" && restored.body == "Battery was down to 9%.")
    let stuck = notificationText(.lowBattery(percent: 9), sleepRestored: false)
    check("notificationAdmitsFailure",
          stuck.title == "Couldn't re-enable sleep"
            && stuck.body == "Battery was down to 9%. Run install.sh again.")

    // After the flag is cleared
    let cleared = with(hot) { $0.flagOn = false }
    check("lidShutSleepsNow", shouldSleepNow(cleared))
    check("lidOpenDoesNotSleepNow", !shouldSleepNow(with(cleared) { $0.lidShut = false }))
    check("externalDisplayDoesNotSleepNow", !shouldSleepNow(with(cleared) { $0.externalDisplay = true }))
    check("flagStillOnDoesNotSleepNow", !shouldSleepNow(hot))

    // Built-in display under a shut lid
    let lit = with(hot) { $0.builtinDisplayAwake = true }
    check("lidShutSleepsDisplay", shouldSleepDisplay(lit))
    // Mirrored or extended, an external display must keep showing its picture.
    check("externalDisplayKeepsDisplaysOn", !shouldSleepDisplay(with(lit) { $0.externalDisplay = true }))
    check("lidOpenKeepsDisplayOn", !shouldSleepDisplay(with(lit) { $0.lidShut = false }))
    check("displayAlreadyAsleepLeftAlone", !shouldSleepDisplay(hot))
    check("noSessionLeavesDisplayAlone", !shouldSleepDisplay(with(lit) { $0.flagOn = false }))

    // Waiting for pmset's change to reach the registry
    var reads = 0
    let late = awaitFlag(true, attempts: 5) { reads += 1; return reads >= 3 }
    check("awaitFlagSeesLateChange", late && reads == 3)
    reads = 0
    let never = awaitFlag(true, attempts: 3) { reads += 1; return false }
    check("awaitFlagGivesUp", !never && reads == 3)

    // Session on launch
    check("launchResumesFutureSession",
          sessionOnLaunch(saved: .until(later), flagOn: false, now: now) == .until(later))
    check("launchDropsExpiredSession",
          sessionOnLaunch(saved: .until(earlier), flagOn: true, now: now) == .idle)
    check("launchKeepsIndefinite",
          sessionOnLaunch(saved: .indefinite, flagOn: false, now: now) == .indefinite)
    check("launchAdoptsStrayFlag",
          sessionOnLaunch(saved: .idle, flagOn: true, now: now) == .indefinite)
    check("launchIdle", sessionOnLaunch(saved: .idle, flagOn: false, now: now) == .idle)

    // Session on tick
    check("expiredSessionEnds", sessionOnTick(.until(earlier), flagOn: true, now: now) == .idle)
    check("flagClearedExternallyEndsSession",
          sessionOnTick(.until(later), flagOn: false, now: now) == .idle)
    check("flagSetExternallyIsAdopted", sessionOnTick(.idle, flagOn: true, now: now) == .indefinite)
    check("runningSessionContinues",
          sessionOnTick(.until(later), flagOn: true, now: now) == .until(later))

    // Scenarios: the real Model driven through a faked system, asserting what it would
    // do to the Mac (pmset calls, sleep requests, notifications) and in what order.
    let suite = "com.github.adderall.selftest"
    func scenario(_ name: String, flagOn: Bool = false, _ body: (FakeSystem, UserDefaults) -> Bool) {
        UserDefaults().removePersistentDomain(forName: suite)
        let fake = FakeSystem(readings: with(cool) { $0.flagOn = flagOn; $0.lidShut = false }, now: now)
        check(name, body(fake, UserDefaults(suiteName: suite)!))
    }
    let lowBatteryNote = "notify: Sleep re-enabled | Battery was down to 9%."

    scenario("scenarioLowBatteryCutsOff") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        fake.readings.batteryPercent = 9
        model.tick()
        return fake.events == ["pmset 1", "pmset 0", lowBatteryNote] && model.session == .idle
    }
    scenario("scenarioOverheatCutsOffThenSleeps") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        fake.readings.lidShut = true
        fake.readings.batteryTempC = 45
        model.tick(); model.tick()
        let quietSoFar = fake.events == ["pmset 1"]
        model.tick()
        return quietSoFar && model.session == .idle && fake.events == [
            "pmset 1", "pmset 0", "sleepnow",
            "notify: Sleep re-enabled | Battery reached 45 °C with the lid shut.",
        ]
    }
    scenario("scenarioTimerExpiryIsQuiet") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 1)
        fake.now = now.addingTimeInterval(3601)
        model.tick()
        return fake.events == ["pmset 1", "pmset 0"] && model.session == .idle
    }
    scenario("scenarioExpiryWithLidShutSleeps") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 1)
        fake.readings.lidShut = true
        fake.now = now.addingTimeInterval(3601)
        model.tick()
        return fake.events == ["pmset 1", "pmset 0", "sleepnow"]
    }
    scenario("scenarioQuitRestoresSleep") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: nil)
        model.stop()  // what Quit and logout call
        return fake.events == ["pmset 1", "pmset 0"] && !defaults.bool(forKey: "sessionActive")
    }
    scenario("scenarioCrashResumesSession") { fake, defaults in
        Model(system: fake.system, defaults: defaults).start(hours: 4)
        let relaunched = Model(system: fake.system, defaults: defaults)
        return relaunched.session == .until(now.addingTimeInterval(4 * 3600)) && fake.events == ["pmset 1"]
    }
    scenario("scenarioResumeTurnsFlagBackOn") { fake, defaults in
        Model(system: fake.system, defaults: defaults).start(hours: 4)
        fake.readings.flagOn = false  // e.g. cleared while the app was not running
        _ = Model(system: fake.system, defaults: defaults)
        return fake.events == ["pmset 1", "pmset 1"] && fake.readings.flagOn
    }
    scenario("scenarioExpiredWhileNotRunning") { fake, defaults in
        Model(system: fake.system, defaults: defaults).start(hours: 1)
        fake.now = now.addingTimeInterval(7200)
        let relaunched = Model(system: fake.system, defaults: defaults)
        return fake.events == ["pmset 1", "pmset 0"] && relaunched.session == .idle
    }
    scenario("scenarioStrayFlagIsAdoptedAndWatched", flagOn: true) { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        let adopted = model.session == .indefinite && fake.events.isEmpty
        fake.readings.batteryPercent = 9
        model.tick()
        return adopted && fake.events == ["pmset 0", lowBatteryNote]
    }
    scenario("scenarioFlagClearedByHandEndsSession") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        fake.readings.flagOn = false
        model.tick()
        return fake.events == ["pmset 1"] && model.session == .idle
    }
    scenario("scenarioStartWithoutSudoSaysSo") { fake, defaults in
        fake.sudoWorks = false
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        return model.session == .idle && model.sudoBroken && fake.events == ["pmset 1"]
    }
    scenario("scenarioFailedCutoffIsReportedHonestly", flagOn: true) { fake, defaults in
        fake.sudoWorks = false
        let model = Model(system: fake.system, defaults: defaults)
        fake.readings.batteryPercent = 9
        model.tick()
        return model.session == .indefinite && model.sudoBroken && fake.events == [
            "pmset 0", "notify: Couldn't re-enable sleep | Battery was down to 9%. Run install.sh again.",
        ]
    }
    scenario("scenarioLidShutSleepsDisplayOnce") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        fake.readings.lidShut = true
        fake.readings.builtinDisplayAwake = true
        model.tick(); model.tick()  // the fake display goes to sleep when asked
        return fake.events == ["pmset 1", "displaysleepnow"] && model.session != .idle
    }
    scenario("scenarioExternalDisplayIsLeftOn") { fake, defaults in
        let model = Model(system: fake.system, defaults: defaults)
        model.start(hours: 4)
        fake.readings.lidShut = true
        fake.readings.builtinDisplayAwake = true
        fake.readings.externalDisplay = true
        fake.readings.batteryTempC = 45
        for _ in 1...5 { model.tick() }
        return fake.events == ["pmset 1"] && model.session != .idle
    }
    UserDefaults().removePersistentDomain(forName: suite)

    print("\(passed) passed")
    exit(0)
}

/// Stands in for the Mac in scenarios: holds the readings and records every action.
final class FakeSystem {
    var readings: Readings
    var now: Date
    var sudoWorks = true
    var events: [String] = []

    init(readings: Readings, now: Date) {
        self.readings = readings
        self.now = now
    }

    var system: System {
        System(
            read: { self.readings },
            setFlag: { on in
                self.events.append("pmset \(on ? 1 : 0)")
                if self.sudoWorks { self.readings.flagOn = on }
                return self.sudoWorks
            },
            sleepNow: { self.events.append("sleepnow") },
            sleepDisplayNow: {
                self.events.append("displaysleepnow")
                self.readings.builtinDisplayAwake = false
            },
            notify: { title, body in self.events.append("notify: \(title) | \(body)") },
            log: { _ in },  // scenarios must not write fake events into the real log
            now: { self.now })
    }
}

// MARK: - System seam

/// Everything the Model reads from or does to the Mac, so scenarios in --self-test can
/// drive the real Model against a fake (see FakeSystem).
struct System {
    var read: () -> Readings
    var setFlag: (Bool) -> Bool
    var sleepNow: () -> Void
    var sleepDisplayNow: () -> Void
    var notify: (_ title: String, _ body: String) -> Void
    var log: (String) -> Void
    var now: () -> Date

    static let live = System(
        read: readSystem,
        setFlag: pmsetDisableSleep,
        sleepNow: { pmsetNow("sleepnow") },
        sleepDisplayNow: { pmsetNow("displaysleepnow") },
        notify: postNotification,
        log: { message in logger.notice("\(message, privacy: .public)") },
        now: { Date() })
}

func postNotification(title: String, body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    // Fixed identifier: a trip that keeps failing replaces its notification instead of stacking.
    UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: "trip", content: content, trigger: nil))
}

// MARK: - Model

@MainActor final class Model: ObservableObject {
    static let shared = Model(system: .live, defaults: .standard)

    @Published private(set) var session: Session = .idle
    @Published private(set) var readings: Readings
    @Published private(set) var sudoBroken = false

    private var hotTicks = 0
    private var activity: NSObjectProtocol?
    private let system: System
    private let defaults: UserDefaults

    init(system: System, defaults: UserDefaults) {
        self.system = system
        self.defaults = defaults
        defaults.register(defaults: [
            "overheatOn": true, "overheatC": 40.0, "hotMinutes": 3,
            "lowBatteryOn": true, "lowBatteryPercent": 10,
        ])
        readings = system.read()
        transition(to: sessionOnLaunch(saved: savedSession, flagOn: readings.flagOn, now: system.now()))
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
    }

    /// nil = indefinite.
    func start(hours: Int?) {
        readings = system.read()
        hotTicks = 0
        transition(to: hours.map { .until(system.now().addingTimeInterval(Double($0) * 3600)) } ?? .indefinite)
    }

    func stop() {
        readings = system.read()
        hotTicks = 0
        transition(to: .idle)
    }

    /// Runs every 60 s, and when the popover opens (lid open then, so the hot count just resets).
    func tick() {
        readings = system.read()
        let next = sessionOnTick(session, flagOn: readings.flagOn, now: system.now())
        if next != session { transition(to: next) }
        guard session != .idle else { hotTicks = 0; return }
        let trip = watchdog(readings, settings, hotTicks: &hotTicks)
        system.log("tick \(statusLine(readings)) hotTicks=\(hotTicks)")
        if let trip {
            system.log("trip: \(trip.message)")
            stop()
            // After stop(), so it reports what actually happened. If the Mac is already
            // going to sleep, this posts on wake.
            notify(trip, sleepRestored: !readings.flagOn)
        } else if shouldSleepDisplay(readings) {
            system.log("lid shut with the built-in display awake: sleeping the display")
            system.sleepDisplayNow()
        }
    }

    private func transition(to wanted: Session) {
        let wantOn = wanted != .idle
        if readings.flagOn != wantOn {
            let changed = system.setFlag(wantOn)
            sudoBroken = !changed
            if changed { _ = awaitFlag(wantOn) { system.read().flagOn } }
            readings = system.read()  // fresh lid state too: this may run long after the lid moved
            system.log("""
                pmset disablesleep \(wantOn ? 1 : 0): \(changed ? "ok" : "FAILED"), \
                flag now \(readings.flagOn ? "on" : "off")
                """)
            if !wantOn, shouldSleepNow(readings) {
                system.log("lid shut: asking for sleep now")
                system.sleepNow()
            }
        }
        // The real flag wins: if it could not be changed, the session follows it, so a flag
        // stuck on stays watched and a flag stuck off is not shown as a running session.
        session = sessionOnTick(wanted, flagOn: readings.flagOn, now: system.now())
        system.log("session: \(String(describing: session))")
        save(session)
        // Keep App Nap from stalling the tick while a session is running.
        if session != .idle, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Sleep watchdog")
        } else if session == .idle, let token = activity {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }

    private var settings: Settings {
        Settings(overheatOn: defaults.bool(forKey: "overheatOn"),
                 overheatC: defaults.double(forKey: "overheatC"),
                 hotMinutes: defaults.integer(forKey: "hotMinutes"),
                 lowBatteryOn: defaults.bool(forKey: "lowBatteryOn"),
                 lowBatteryPercent: defaults.integer(forKey: "lowBatteryPercent")).clamped
    }

    private var savedSession: Session {
        guard defaults.bool(forKey: "sessionActive") else { return .idle }
        let end = defaults.double(forKey: "sessionEnd")  // 0 = indefinite
        return end == 0 ? .indefinite : .until(Date(timeIntervalSince1970: end))
    }

    private func save(_ session: Session) {
        defaults.set(session != .idle, forKey: "sessionActive")
        if case .until(let end) = session {
            defaults.set(end.timeIntervalSince1970, forKey: "sessionEnd")
        } else {
            defaults.set(0.0, forKey: "sessionEnd")
        }
    }

    private func notify(_ trip: Trip, sleepRestored: Bool) {
        let text = notificationText(trip, sleepRestored: sleepRestored)
        system.notify(text.title, text.body)
    }
}

// MARK: - UI

func menuIcon(active: Bool) -> NSImage {
    guard active else {
        let image = NSImage(systemSymbolName: "pill", accessibilityDescription: "Adderall: sleep allowed")
            ?? NSImage()
        image.isTemplate = true
        return image
    }
    // Styled after the system's screen-sharing indicator: white glyph on a colored tile.
    let image = NSImage(size: NSSize(width: 26, height: 18), flipped: false) { rect in
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        if let glyph = NSImage(systemSymbolName: "pill.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            glyph.draw(in: NSRect(x: (rect.width - glyph.size.width) / 2,
                                  y: (rect.height - glyph.size.height) / 2,
                                  width: glyph.size.width, height: glyph.size.height))
        }
        return true
    }
    image.isTemplate = false
    image.accessibilityDescription = "Adderall: sleep disabled"
    return image
}

struct Popover: View {
    @ObservedObject var model: Model
    @State private var stop = 4.0  // 1...24 hours; 25 = indefinite
    @AppStorage("overheatOn") private var overheatOn = true
    @AppStorage("overheatC") private var overheatC = 40.0
    @AppStorage("hotMinutes") private var hotMinutes = 3
    @AppStorage("lowBatteryOn") private var lowBatteryOn = true
    @AppStorage("lowBatteryPercent") private var lowBatteryPercent = 10

    private var hours: Int? { stop.rounded() >= 25 ? nil : Int(stop.rounded()) }
    private var isXR: Bool { stop.rounded() > 8 }
    private var active: Bool { model.readings.flagOn }

    private var lengthLabel: String {
        guard let hours else { return "Indefinite" }
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }

    private var status: String {
        switch model.session {
        case .idle: return "Sleep allowed"
        case .indefinite: return "Indefinite"
        case .until(let end):
            let minutes = max(0, Int((end.timeIntervalSinceNow / 60).rounded(.up)))
            return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(minutes)m left"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Adderall").font(.headline)
                Spacer()
                Text(status).foregroundStyle(.secondary).monospacedDigit()
            }
            if model.sudoBroken {
                Text("Adderall can't change the sleep setting. Run install.sh again.")
                    .fixedSize(horizontal: false, vertical: true)
            } else if active {
                // No slider while a session runs: the header shows the time left, and the
                // length is changed by allowing sleep and starting again.
                Button {
                    model.stop()
                } label: {
                    Text("Allow sleep").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                HStack {
                    Text(lengthLabel)
                    Spacer()
                    Text(isXR ? "XR" : "Standard").foregroundStyle(isXR ? .orange : .secondary)
                }
                // Continuous, snapped on release: a stepped macOS slider draws tick marks
                // and no filled track, so it could not change color.
                Slider(value: $stop, in: 1...25) {
                    Text("Duration")
                } onEditingChanged: { editing in
                    if !editing { stop = stop.rounded() }
                }
                .labelsHidden()
                .tint(isXR ? .orange : .blue)
                .accessibilityValue(lengthLabel)
                // Zone bar: Standard is 1–8 h, the first 7 of the slider's 24 steps.
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        Capsule().fill(.blue).frame(width: geo.size.width * 7 / 24)
                        Capsule().fill(.orange)
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
                HStack {
                    Text("1h")
                    Spacer()
                    Text("24h  ∞")
                }
                .font(.caption).foregroundStyle(.secondary)
                Button {
                    model.start(hours: hours)
                } label: {
                    Text("Stay awake").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }
            DisclosureGroup("Safety") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Overheat cutoff", isOn: $overheatOn)
                    Stepper("At \(Int(overheatC)) °C", value: $overheatC, in: 20...60, step: 1)
                        .disabled(!overheatOn)
                    Stepper("Hot for \(hotMinutes) min", value: $hotMinutes, in: 1...30)
                        .disabled(!overheatOn)
                    Text("Applies with the lid shut and no external display.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Low battery cutoff", isOn: $lowBatteryOn)
                    Stepper("At \(lowBatteryPercent)%", value: $lowBatteryPercent, in: 1...50)
                        .disabled(!lowBatteryOn)
                }
                .padding(.top, 6)
            }
            Divider()
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain)
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { model.tick() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // At launch, not at the first Stay awake: a flag set by hand is watched too.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        _ = Model.shared  // start the watchdog at launch, not at the first popover open
    }

    /// Quit and logout both end the session; a crash does not, so launchd's restart resumes it.
    func applicationWillTerminate(_ notification: Notification) {
        Model.shared.stop()
    }

    /// Without this, notifications are dropped while the popover has focus.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

struct AdderallApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = Model.shared

    var body: some Scene {
        MenuBarExtra {
            Popover(model: model)
        } label: {
            Image(nsImage: menuIcon(active: model.readings.flagOn))
        }
        .menuBarExtraStyle(.window)
    }
}

/// Opening the app by hand (say, after Quit) hands off to the LaunchAgent job, so there is
/// only ever one instance and it is the one launchd restarts after a crash.
/// install.sh sets ADDERALL_AGENT in the job's environment.
func relaunchUnderLaunchdIfInstalled() {
    let label = "com.github.adderall"
    let plist = NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
    guard ProcessInfo.processInfo.environment["ADDERALL_AGENT"] == nil,
          FileManager.default.fileExists(atPath: plist) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return }
    p.waitUntilExit()
    if p.terminationStatus == 0 { exit(0) }  // otherwise the job isn't loaded: run directly
}

@main enum Main {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--self-test") { runSelfTest() }
        if CommandLine.arguments.contains("--status") { print(statusLine(readSystem())); exit(0) }
        relaunchUnderLaunchdIfInstalled()
        // macOS adds new menu bar items at the far left, which on a full bar is behind the
        // notch: invisible, and impossible to drag out. Seed the position macOS saves when
        // an item is Cmd-dragged, so the first launch lands among the visible items.
        // shortcut: 400 is a guess that worked on a 14" MacBook Pro; revisit if reports
        // say it lands badly on other bars.
        let positionKey = "NSStatusItem Preferred Position Item-0"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(400.0, forKey: positionKey)
        }
        AdderallApp.main()
    }
}
