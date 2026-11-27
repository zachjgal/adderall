import AppKit
import IOKit
import IOKit.ps
import SwiftUI
import UserNotifications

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

// MARK: - Model

@MainActor final class Model: ObservableObject {
    static let shared = Model()

    @Published private(set) var session: Session = .idle
    @Published private(set) var readings: Readings
    @Published private(set) var sudoBroken = false

    private var hotTicks = 0
    private var activity: NSObjectProtocol?
    private let defaults = UserDefaults.standard

    private init() {
        defaults.register(defaults: [
            "overheatOn": true, "overheatC": 40.0, "hotMinutes": 3,
            "lowBatteryOn": true, "lowBatteryPercent": 10,
        ])
        readings = readSystem()
        transition(to: sessionOnLaunch(saved: savedSession, flagOn: readings.flagOn, now: Date()))
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
    }

    /// nil = indefinite.
    func start(hours: Int?) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        readings = readSystem()
        hotTicks = 0
        transition(to: hours.map { .until(Date().addingTimeInterval(Double($0) * 3600)) } ?? .indefinite)
    }

    func stop() {
        readings = readSystem()
        hotTicks = 0
        transition(to: .idle)
    }

    /// Runs every 60 s, and when the popover opens (lid open then, so the hot count just resets).
    func tick() {
        readings = readSystem()
        let next = sessionOnTick(session, flagOn: readings.flagOn, now: Date())
        if next != session { transition(to: next) }
        guard session != .idle else { hotTicks = 0; return }
        if let trip = watchdog(readings, settings, hotTicks: &hotTicks) {
            // Notify first: with the lid shut the Mac sleeps the moment the flag clears.
            notify(trip)
            stop()
        }
    }

    private func transition(to wanted: Session) {
        let wantOn = wanted != .idle
        if readings.flagOn != wantOn {
            sudoBroken = !setFlag(wantOn)
            readings = readSystem()
        }
        // The real flag wins: if it could not be changed, the session follows it, so a flag
        // stuck on stays watched and a flag stuck off is not shown as a running session.
        session = sessionOnTick(wanted, flagOn: readings.flagOn, now: Date())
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

    private func notify(_ trip: Trip) {
        let content = UNMutableNotificationContent()
        content.title = "Sleep re-enabled"
        content.body = trip.message
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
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
            } else {
                HStack {
                    Text(lengthLabel)
                    Spacer()
                    Text(isXR ? "XR" : "Standard").foregroundStyle(isXR ? .red : .secondary)
                }
                // Continuous, snapped on release: a stepped macOS slider draws tick marks
                // and no filled track, so it could not turn red.
                Slider(value: $stop, in: 1...25) {
                    Text("Duration")
                } onEditingChanged: { editing in
                    guard !editing else { return }
                    stop = stop.rounded()
                    if active { model.start(hours: hours) }
                }
                .labelsHidden()
                .tint(isXR ? .red : .blue)
                .accessibilityValue(lengthLabel)
                // Zone bar: Standard is 1–8 h, the first 7 of the slider's 24 steps.
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        Capsule().fill(.blue).frame(width: geo.size.width * 7 / 24)
                        Capsule().fill(.red)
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
                    if active { model.stop() } else { model.start(hours: hours) }
                } label: {
                    Text(active ? "Allow sleep" : "Stay awake").frame(maxWidth: .infinity)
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

@main enum Main {
    static func main() {
        if CommandLine.arguments.contains("--self-test") { runSelfTest() }
        if CommandLine.arguments.contains("--status") { print(statusLine(readSystem())); exit(0) }
        AdderallApp.main()
    }
}
