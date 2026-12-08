import AppKit
import Combine
import IOKit.ps
import JouleCore
import UserNotifications

/// An app's draw right now, from the short live interval.
struct LiveApp: Identifiable, Hashable {
    var app: AppIdentity
    var watts: Double
    /// Part of `watts` drawn by the graphics chip for this app.
    var gpuWatts: Double = 0
    /// Part of `watts` drawn by the Neural Engine for this app.
    var aneWatts: Double = 0
    var gpuShare: Double
    var background: Bool
    /// Energy estimated from CPU time (process not readable by Joule itself).
    var estimated = false
    var id: String { app.key }
}

struct Blocker: Identifiable, Hashable {
    var app: AppIdentity
    var reason: String
    var since: Date?
    var id: String { app.key + reason }
}

/// Where the system draw goes right now. Apps and services are processor plus graphics;
/// what neither they nor the display explain is the rest of the hardware.
struct LiveSplit: Hashable {
    /// Whole-Mac draw over the same seconds as the parts, nil without a rail sensor.
    var total: Double?
    var apps: Double
    var services: Double
    /// Display backlight, nil on Macs without that sensor (it is then part of the hardware).
    var display: Double?

    func hardware(total: Double) -> Double { max(0, total - apps - services - (display ?? 0)) }
}

struct PowerPoint: Identifiable, Hashable {
    var date: Date
    var watts: Double
    var id: Date { date }
}

/// What the menu bar shows. Kept apart from `Monitor` so the status item only
/// redraws when its text actually changes, not on every live update.
@MainActor
final class MenuState: ObservableObject {
    @Published private(set) var watts = ""
    @Published private(set) var percent = ""
    @Published private(set) var symbol = "bolt.fill"

    /// The value the text was last made from.
    private var shownWatts = -1.0

    /// - Parameter exactWatts: the number an open panel or window shows right now; the menu bar then shows
    ///   exactly that instead of its own calmer reading, so the two never disagree side by side.
    func update(power: PowerReading?, unread: Int, exactWatts: Double? = nil) {
        // Every change of the text redraws the status item (and wakes WindowServer); the sensor's
        // small flicker is not worth that while nobody compares, a real change shows at once.
        if let exactWatts { shownWatts = exactWatts }
        else if let power, abs(power.systemWatts - shownWatts) >= max(0.3, shownWatts * 0.05) { shownWatts = power.systemWatts }
        let newWatts = power == nil ? "" : Format.watts(shownWatts)
        let newPercent = power.map { Format.percent($0.percent) } ?? ""
        let newSymbol = unread > 0 ? "bolt.badge.exclamationmark.fill" : (power?.source == .battery || power == nil ? "bolt.fill" : "bolt.horizontal.fill")
        if newWatts != watts { watts = newWatts }
        if newPercent != percent { percent = newPercent }
        if newSymbol != symbol { symbol = newSymbol }
    }
}

/// Records continuously and publishes live state for the UI.
@MainActor
final class Monitor: ObservableObject {
    static let shared = Monitor()

    @Published private(set) var power: PowerReading?
    @Published private(set) var liveApps: [LiveApp] = []
    @Published private(set) var liveSplit: LiveSplit?
    /// Set once a read failed: this Mac has no battery gauge.
    @Published private(set) var noBattery = false
    @Published private(set) var blockers: [Blocker] = []
    @Published private(set) var recentPower: [PowerPoint] = []
    @Published private(set) var today: Report?
    /// The running (or last) discharge session split into what used the battery.
    @Published private(set) var currentSession: SessionBreakdown?
    @Published private(set) var currentTimeline: SessionTimeline?
    @Published private(set) var unreadAlerts = 0
    @Published private(set) var brightness: Double?
    @Published private(set) var errorMessage: String?
    /// Bumped after each stored interval so views can reload.
    @Published private(set) var revision = 0
    @Published var settings: WarningSettings {
        didSet {
            warnings.settings = settings
            if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "warningSettings") }
        }
    }

    let store: Store?
    let demo: Bool
    let menu = MenuState()
    /// Latest values, kept off the published properties while nobody is looking,
    /// so hidden SwiftUI views are not re-evaluated every ten seconds.
    private var latest: PowerReading?
    private var latestBrightness: Double?
    private var powerBuffer: [PowerPoint] = []
    private var unreadCount = 0
    private var stale = false
    private let captureQueue = DispatchQueue(label: "de.jan.joule.capture", qos: .utility)
    private var liveCaptureRunning = false
    private var commitRunning = false
    private let resolver = AppResolver()
    /// One model for both: what the minute-by-minute recording learns about an app's GPU cost helps the live view.
    private let gpuModel = GPUModel()
    private lazy var recordAccountant = Accountant(resolver: resolver, gpuModel: gpuModel)
    private lazy var liveAccountant = Accountant(resolver: resolver, gpuModel: gpuModel)
    private var warnings: WarningEngine
    private var readings: [PowerReading] = []
    /// Rail power from the SMC, sampled faster than everything else because it is instantaneous
    /// (the per-process counters and the GPU energy are cumulative and need no sampling).
    private var railSamples: [RailReading] = []
    private var railTimer: Timer?
    /// End of the previous live interval; rail samples after it belong to the next one.
    private var liveStart = Date()
    private var intervalStart = Date()
    /// Mach clocks at the interval start: if continuous time ran ahead of awake time, the Mac slept.
    private var intervalClock = (continuous: Clock.continuous(), awake: Clock.awake())
    private var sleepStart: (date: Date, percent: Double, battery: Bool)?
    private var timers: [Timer] = []
    private var liveTimer: Timer?
    private var powerSourceLoop: CFRunLoopSource?
    private var lastSource: PowerSource?

    static let recordInterval: TimeInterval = 60
    static let powerInterval: TimeInterval = 10
    static let liveInterval: TimeInterval = 3
    /// Rail sampling: every second while someone looks, otherwise just often enough for a fair minute average.
    static let railInterval: (live: TimeInterval, background: TimeInterval) = (1, 5)

    private init() {
        var loaded = WarningSettings()
        if let data = UserDefaults.standard.data(forKey: "warningSettings"),
           let decoded = try? JSONDecoder().decode(WarningSettings.self, from: data) { loaded = decoded }
        settings = loaded
        warnings = WarningEngine(settings: loaded)
        demo = CommandLine.arguments.contains("--demo")
        // A one-off measurement must not open (and migrate) the history a running Joule is writing to.
        if CommandLine.arguments.contains("--probe") {
            store = nil
            return
        }
        do {
            if demo {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("joule-demo-\(ProcessInfo.processInfo.processIdentifier).sqlite")
                let demoStore = try Store(url: url)
                try DemoData.fill(demoStore)
                store = demoStore
            } else {
                store = try Store()
            }
        } catch {
            store = nil
            errorMessage = String(localized: "Verlauf kann nicht gespeichert werden: \(String(describing: error))")
        }
    }

    func start() {
        try? store?.prune()
        // The sparkline starts filled after a restart instead of empty.
        powerBuffer = ((try? store?.powerSeries(since: Date().addingTimeInterval(-30 * 60))) ?? []).map { PowerPoint(date: $0.0, watts: $0.1) }
        refreshDerived()
        sampleRails()
        readPower()
        scheduleRails(live: false)
        if !demo {
            intervalStart = Date()
            intervalClock = (Clock.continuous(), Clock.awake())
            _ = recordAccountant.ingest(.capture())
        }
        schedule(every: Self.powerInterval) { $0.readPower() }
        if !demo {
            schedule(every: Self.recordInterval) { $0.commit() }
            schedule(every: 3600) { try? $0.store?.prune() }
        }
        observeSystem()
    }

    private func schedule(every seconds: TimeInterval, _ body: @escaping (Monitor) -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { body(self) } }
        }
        timer.tolerance = seconds * 0.1
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    // MARK: Rail sensors

    private func scheduleRails(live: Bool) {
        railTimer?.invalidate()
        railTimer = nil
        guard !demo, SMCProbe.shared.isAvailable else { return }
        let seconds = live ? Self.railInterval.live : Self.railInterval.background
        let timer = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleRails() }
        }
        timer.tolerance = seconds * 0.2
        RunLoop.main.add(timer, forMode: .common)
        railTimer = timer
    }

    private func sampleRails() {
        guard !demo, let raw = SMCProbe.shared.read() else { return }
        let reading = raw.resolved(onBattery: latest?.source == .battery)
        railSamples.append(reading)
        // Commits prune; this only bounds the list if none happen (no store).
        if railSamples.count > 600 { railSamples.removeFirst(railSamples.count - 600) }
        // The menu bar follows the sensor, not the battery gauge that reports once a minute.
        if let system = reading.system, var shown = latest {
            shown.systemWatts = system
            latest = shown
            updateMenu()
        }
    }

    /// Mean rail power between two moments; nil values where no sample or sensor exists.
    private func railAverage(from start: Date, to end: Date) -> RailAverage {
        let maxGap = Self.railInterval.background * 3
        return RailAverage.of(railSamples.filter { $0.date > start && $0.date <= end.addingTimeInterval(0.5) }, from: start, maxGap: maxGap)
    }

    /// The whole Mac right now: the rail sensor if it is fresh, else the battery gauge.
    private func systemWatts(gauge: Double, at date: Date) -> Double {
        guard let last = railSamples.last, date.timeIntervalSince(last.date) < Self.railInterval.background * 3, let system = last.system else { return gauge }
        return system
    }

    // MARK: Live mode while a window or the menu panel is visible

    /// Views call these when they appear or go away. They only trigger a re-check: whether live
    /// sampling runs depends on what is actually visible, not on counting SwiftUI appear/disappear
    /// events, which windows and the menu bar panel do not deliver reliably.
    func beginLive() { updateLive() }

    func endLive() {
        DispatchQueue.main.async { [weak self] in self?.updateLive() }
    }

    /// Starts the 3-second sampling while a Joule window or the panel is on screen, stops it otherwise.
    private func updateLive() {
        let looking = Self.someoneIsLooking
        if looking, liveTimer == nil {
            if latest == nil { readPower() }
            publishLive()
            refreshDerived(force: true)
            scheduleRails(live: true)
            sampleRails()
            liveStart = Date()
            _ = liveAccountant.ingest(.capture())
            let timer = Timer(timeInterval: Self.liveInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.liveTick() }
            }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            liveTimer = timer
            updateMenu()
            // A first list right away instead of after three seconds.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.liveTick() }
        } else if !looking, let timer = liveTimer {
            timer.invalidate()
            liveTimer = nil
            liveAccountant.reset()
            scheduleRails(live: false)
            // The split's total is from the last look; the next one starts from the current reading.
            liveSplit?.total = nil
            updateMenu()
        } else if looking, stale {
            refreshDerived(force: true)
        }
    }

    private func liveTick() {
        // Locked screen, closed window, closed menu panel: nobody is watching, save the energy.
        guard Self.someoneIsLooking else { updateLive(); return }
        if stale { refreshDerived(force: true) }
        readPower()
        if demo {
            liveApps = DemoData.live().enumerated().map { LiveApp(app: $1.0, watts: $1.1, gpuWatts: $1.3, gpuShare: $1.2, background: $0 > 0) }
            // The sample apps do not follow the time of day like the sample history does, so the total is built from the parts.
            let apps = liveApps.reduce(0) { $0 + $1.watts }, display = 1.6, hardware = 2.1
            liveSplit = LiveSplit(total: apps + 0.7 + display + hardware, apps: apps, services: 0.7, display: display)
            updateMenu()
            if let claude = liveApps.first(where: { $0.app.name == "Claude" }) {
                blockers = [Blocker(app: claude.app, reason: "Electron", since: Date().addingTimeInterval(-2400))]
            }
            return
        }
        guard !liveCaptureRunning else { return }
        liveCaptureRunning = true
        captureInBackground { [weak self] snapshot in
            guard let self else { return }
            self.liveCaptureRunning = false
            if self.liveTimer != nil { self.applyLive(snapshot) }
        }
    }

    private func applyLive(_ snapshot: Accountant.Snapshot) {
        let pidMap = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        updateBlockers(pidMap)
        let rails = railAverage(from: liveStart, to: snapshot.date)
        liveStart = snapshot.date
        guard let interval = liveAccountant.ingest(snapshot, cpuRailWatts: rails.cpu) else { return }
        let front = frontmostKey()
        let seconds = interval.duration
        liveSplit = LiveSplit(
            total: rails.system,
            apps: interval.usages.filter { $0.app.category == .app }.reduce(0) { $0 + $1.joules } / seconds,
            services: interval.usages.filter { $0.app.category != .app }.reduce(0) { $0 + $1.joules } / seconds,
            display: rails.display)
        liveApps = interval.usages
            .filter { $0.app.category == .app || $0.joules / interval.duration > 0.3 }
            .prefix(8)
            .map { LiveApp(app: $0.app, watts: $0.joules / interval.duration, gpuWatts: $0.gpuJoules / interval.duration,
                          aneWatts: $0.aneJoules / interval.duration,
                          gpuShare: min(1, $0.gpuSeconds / interval.duration),
                          background: $0.app.key != front, estimated: $0.estimatedJoules > $0.joules * 0.5) }
        updateMenu()
    }

    /// The whole-Mac draw to show: averaged over the same seconds as the live split while that runs.
    var liveWatts: Double? { liveSplit?.total ?? power?.systemWatts }

    /// One number in both places: while a panel or window is showing `liveWatts`, the menu bar shows it too.
    private func updateMenu() {
        menu.update(power: latest, unread: unreadCount, exactWatts: liveTimer != nil ? liveWatts : nil)
    }

    private func publishLive() {
        latestBrightness = demo ? 0.6 : DisplayProbe.brightness()
        power = latest
        brightness = latestBrightness
        recentPower = powerBuffer
        updateMenu()
    }

    // MARK: Recording

    private func readPower() {
        guard var reading = demo ? store.flatMap({ DemoData.power($0) }) : PowerProbe.read() else { noBattery = true; return }
        if !demo { reading.systemWatts = systemWatts(gauge: reading.systemWatts, at: reading.date) }
        latest = reading
        updateMenu()
        powerBuffer.append(PowerPoint(date: reading.date, watts: reading.systemWatts))
        powerBuffer.removeAll { reading.date.timeIntervalSince($0.date) > 30 * 60 }
        if Self.someoneIsLooking { publishLive() } else { stale = true }
        if !demo {
            readings.append(reading)
            if let lastSource, lastSource != reading.source { commit() }
        }
        lastSource = reading.source
    }

    /// Closes the running interval and stores it.
    /// Reading every process (and running ps) takes a few dozen ms, so it happens off the main thread.
    private func captureInBackground(_ done: @escaping @MainActor (Accountant.Snapshot) -> Void) {
        captureQueue.async {
            let snapshot = Accountant.Snapshot.capture()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(snapshot) } }
        }
    }

    /// Closes the running interval and stores it. `sync` is for going to sleep, where there is no later.
    private func commit(sync: Bool = false) {
        guard store != nil, let last = readings.last ?? latest, !commitRunning else { return }
        let now = Date()
        let taken = readings, start = intervalStart
        let continuous = Clock.continuous(), awake = Clock.awake()
        let slept = (continuous - intervalClock.continuous) - (awake - intervalClock.awake) > 20
        let rails = railAverage(from: start, to: now)
        readings.removeAll()
        // The live view still needs the last few seconds.
        railSamples.removeAll { now.timeIntervalSince($0.date) > 30 }
        intervalStart = now
        intervalClock = (continuous, awake)
        // A dark wake (Power Nap) fires our timers without a wake notification. The interval
        // since the last sample was mostly sleep: storing it would count sleep as awake time.
        if slept {
            railSamples.removeAll()
            // Sleep is not "kept awake for 3 hours": blocker timers and averages start over.
            warnings.reset()
            recordAccountant.reset()
            _ = recordAccountant.ingest(.capture())
            return
        }
        if sync {
            finishCommit(.capture(), readings: taken, rails: rails, start: start, end: now, last: last)
        } else {
            commitRunning = true
            captureInBackground { [weak self] snapshot in
                self?.commitRunning = false
                self?.finishCommit(snapshot, readings: taken, rails: rails, start: start, end: now, last: last)
            }
        }
    }

    private func finishCommit(_ snapshot: Accountant.Snapshot, readings: [PowerReading], rails: RailAverage, start: Date, end now: Date, last: PowerReading) {
        guard let store else { return }
        let interval = recordAccountant.ingest(snapshot, cpuRailWatts: rails.cpu)
        let watts = rails.system ?? Self.timeWeightedWatts(readings, from: start) ?? last.systemWatts
        let front = frontmostKey()
        let sample = PowerSample(start: start, end: now, source: last.source, percent: last.percent, watts: watts,
                                 remainingWh: last.remainingWh, fullWh: last.fullWh, brightness: latestBrightness ?? DisplayProbe.brightness(), frontmost: front,
                                 displayWatts: rails.display)
        guard sample.duration > 5 else { return }
        do {
            try store.record(power: sample, interval: interval)
            errorMessage = nil
        } catch {
            errorMessage = String(localized: "Speichern fehlgeschlagen: \(String(describing: error))")
        }

        let pidMap = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        updateBlockers(pidMap)
        let observation = Observation(date: now, duration: sample.duration, source: sample.source, percent: sample.percent,
                                      systemWatts: watts, remainingWh: last.remainingWh, fullWh: last.fullWh,
                                      usages: interval?.usages ?? [], frontmost: front,
                                      blockers: Dictionary(blockers.map { ($0.app, $0.reason) }, uniquingKeysWith: { a, _ in a }))
        for finding in warnings.evaluate(observation) { post(finding) }
        refreshDerived()
    }

    /// Snapshot mode renders windows that may sit behind other apps.
    static var forceVisible = false

    /// A visible window other than the status item itself (which is always "visible").
    static var someoneIsLooking: Bool {
        forceVisible || NSApp.windows.contains { window in
            window.isVisible && window.occlusionState.contains(.visible) && window.frame.height > 60
                && !String(describing: type(of: window)).contains("StatusBar")
        }
    }

    /// Live mode reads more often; weight each reading by the time it stood for.
    static func timeWeightedWatts(_ readings: [PowerReading], from start: Date) -> Double? {
        var previous = start, energy = 0.0, seconds = 0.0
        for reading in readings {
            let dt = min(Self.powerInterval * 1.5, max(0, reading.date.timeIntervalSince(previous)))
            energy += reading.systemWatts * dt
            seconds += dt
            previous = reading.date
        }
        return seconds > 0 ? energy / seconds : nil
    }

    private func updateBlockers(_ pidMap: [pid_t: ProcessReading]) {
        blockers = AssertionProbe.readAll().map { blocker in
            let app: AppIdentity
            if let process = pidMap[blocker.pid] {
                app = resolver.identity(for: process, processes: pidMap)
            } else {
                app = AppIdentity(key: "system:\(blocker.processName)", name: blocker.processName, bundlePath: nil, category: .system)
            }
            return Blocker(app: app, reason: blocker.reason, since: blocker.since)
        }
        .reduce(into: [Blocker]()) { list, item in if !list.contains(where: { $0.app.key == item.app.key }) { list.append(item) } }
    }

    private func frontmostKey() -> String? {
        guard let url = NSWorkspace.shared.frontmostApplication?.bundleURL,
              let bundle = AppResolver.outermostBundle(url.path + "/") else { return nil }
        return "app:\(bundle)"
    }

    /// Reloads summaries; skipped (and marked stale) while no window is visible.
    func refreshDerived(force: Bool = false) {
        guard let store else { return }
        unreadCount = (try? store.unreadAlertCount()) ?? 0
        updateMenu()
        guard force || Self.someoneIsLooking else { stale = true; return }
        stale = false
        publishLive()
        today = try? store.report(Period.today.interval(), bucket: Period.today.bucket, batteryOnly: false)
        if let session = (try? store.sessions(since: Date().addingTimeInterval(-30 * 86400)))?.first {
            currentSession = try? store.breakdown(of: session)
            currentTimeline = try? store.timeline(of: session)
        } else {
            currentSession = nil
            currentTimeline = nil
        }
        unreadAlerts = unreadCount
        revision += 1
    }

    // MARK: Alerts

    private func post(_ finding: Finding) {
        _ = try? store?.addAlert(kind: finding.kind, app: finding.appKey, title: finding.title, body: finding.body, value: finding.value)
        guard UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = finding.title
        content.body = finding.body
        content.threadIdentifier = finding.kind.rawValue
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func markAlertsRead() {
        try? store?.markAlertsRead()
        unreadAlerts = 0
        unreadCount = 0
        updateMenu()
    }

    func isRunning(_ app: AppIdentity) -> Bool {
        guard let path = app.bundlePath else { return false }
        return NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.path == path }
    }

    /// Asks the app to quit normally (it may still ask to save documents).
    func quit(_ app: AppIdentity) {
        guard let path = app.bundlePath else { return }
        NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == path }.forEach { $0.terminate() }
    }

    func mute(_ key: String) {
        settings.muted.insert(key)
    }

    // MARK: Sleep, wake, power source

    private func observeSystem() {
        // A window coming into view gets fresh numbers at once instead of on the next live tick.
        // Windows and the panel appearing, disappearing or getting covered decide about live sampling.
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // After the event has taken effect (a closing window is still visible while it closes).
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateLive() } }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.readPower() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceLoop = source
        }
    }

    private func willSleep() {
        guard !demo else { return }
        commit(sync: true)
        if let latest { sleepStart = (Date(), latest.percent, latest.source == .battery) }
    }

    private func didWake() {
        guard !demo else { return }
        recordAccountant.reset()
        liveAccountant.reset()
        warnings.reset()
        readings.removeAll()
        railSamples.removeAll()
        intervalStart = Date()
        liveStart = Date()
        intervalClock = (Clock.continuous(), Clock.awake())
        _ = recordAccountant.ingest(.capture())
        if liveTimer != nil { _ = liveAccountant.ingest(.capture()) }
        guard let start = sleepStart, let now = PowerProbe.read() else { return }
        sleepStart = nil
        let record = SleepRecord(start: start.date, end: Date(), percentBefore: start.percent, percentAfter: now.percent,
                                 onBattery: start.battery && now.source == .battery)
        guard record.hours > 0.05 else { return }
        try? store?.recordSleep(record)
        if let finding = warnings.evaluate(sleep: record) { post(finding) }
        readPower()
        refreshDerived()
    }
}
