import AppKit
import IOKit
import IOKit.ps

// MARK: - Decision logic (pure; covered by --self-test)

struct Readings {
    var flagOn: Bool
    var lidShut: Bool
    var externalDisplay: Bool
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

private func hasExternalDisplay() -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
    return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
}

func readSystem() -> Readings {
    let battery = readBattery()
    return Readings(
        flagOn: registryValue("IOPMrootDomain", "SleepDisabled") as? Bool ?? false,
        lidShut: registryValue("IOPMrootDomain", "AppleClamshellState") as? Bool ?? false,
        externalDisplay: hasExternalDisplay(),
        onBattery: battery.onBattery,
        batteryPercent: battery.percent,
        // Reported in hundredths of a degree Celsius.
        batteryTempC: (registryValue("AppleSmartBattery", "Temperature") as? Double).map { $0 / 100 },
        thermalSerious: ProcessInfo.processInfo.thermalState.rawValue
            >= ProcessInfo.ThermalState.serious.rawValue)
}

/// Needs the sudoers rule from install.sh; `-n` makes it fail instead of prompting without one.
@discardableResult func setFlag(_ on: Bool) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

func statusLine(_ r: Readings, now: Date = Date()) -> String {
    [ISO8601DateFormatter().string(from: now),
     "flag=\(r.flagOn ? "on" : "off")",
     "lid=\(r.lidShut ? "shut" : "open")",
     "ext=\(r.externalDisplay ? "yes" : "no")",
     "power=\(r.onBattery ? "battery" : "ac")",
     "pct=\(r.batteryPercent.map(String.init) ?? "-")",
     "temp=\(r.batteryTempC.map { String(format: "%.1f", $0) } ?? "-")",
     "thermal=\(r.thermalSerious ? "serious" : "ok")"].joined(separator: " ")
}

// MARK: - Self-test (`Adderall --self-test`)

func runSelfTest() -> Never {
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
    let hot = Readings(flagOn: true, lidShut: true, externalDisplay: false, onBattery: true,
                       batteryPercent: 80, batteryTempC: 43.0, thermalSerious: false)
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

    print("\(passed) passed")
    exit(0)
}

@main enum Main {
    static func main() {
        if CommandLine.arguments.contains("--self-test") { runSelfTest() }
        if CommandLine.arguments.contains("--status") { print(statusLine(readSystem())); exit(0) }
    }
}
