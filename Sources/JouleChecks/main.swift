import Foundation
@testable import JouleCore

private func process(_ pid: pid_t, path: String, cpu: UInt64 = 0, energy: UInt64 = 0, responsible: pid_t? = nil, start: UInt64 = 1) -> ProcessReading {
    ProcessReading(pid: pid, startTime: start, path: path, name: (path as NSString).lastPathComponent,
                   responsiblePID: responsible ?? pid, cpuNanos: cpu, energyNanojoules: energy, idleWakeups: 0)
}

private func snapshot(_ t: Double, _ processes: [ProcessReading], gpu: [pid_t: UInt64] = [:], asleep: Double = 0) -> Accountant.Snapshot {
    Accountant.Snapshot(date: Date(timeIntervalSince1970: 1_000_000 + t), continuous: 100 + t, awake: 100 + t - asleep, processes: processes, gpu: gpu)
}

private let resolver = AppResolver(bundleName: { _ in nil })

struct AccountantTests {
    func helpersAndResponsibleProcessesJoinTheirApp() throws {
        let safari = "/Applications/Safari.app/Contents/MacOS/Safari"
        let webContent = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        let helper = "/Applications/Chrome.app/Contents/Frameworks/Chrome Framework.framework/Helpers/Chrome Helper.app/Contents/MacOS/Chrome Helper"
        var accountant = Accountant(resolver: resolver)
        expect(accountant.ingest(snapshot(0, [process(10, path: safari), process(11, path: webContent, responsible: 10), process(20, path: helper)])) == nil)
        let interval = try require(accountant.ingest(snapshot(60, [
            process(10, path: safari, cpu: 1_000_000_000, energy: 2_000_000_000),
            process(11, path: webContent, cpu: 3_000_000_000, energy: 4_000_000_000, responsible: 10),
            process(20, path: helper, energy: 500_000_000),
        ])))
        let byName = Dictionary(uniqueKeysWithValues: interval.usages.map { ($0.app.name, $0) })
        expect(byName["Safari"]?.joules == 6)
        expect(byName["Safari"]?.cpuSeconds == 4)
        expect(byName["Safari"]?.members.count == 2)
        expect(byName["Chrome"]?.app.bundlePath == "/Applications/Chrome.app")
        expect(interval.measuredJoules == 6.5)
    }

    func reusedPidDoesNotProduceADelta() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snapshot(0, [process(5, path: "/usr/bin/a", energy: 9_000_000_000, start: 1)]))
        let interval = try require(accountant.ingest(snapshot(60, [process(5, path: "/usr/bin/b", energy: 1_000_000_000, start: 2)])))
        expect(interval.usages.isEmpty)
    }

    func sleepBetweenSnapshotsDiscardsTheInterval() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snapshot(0, [process(5, path: "/usr/bin/a")]))
        expect(accountant.ingest(snapshot(600, [process(5, path: "/usr/bin/a", energy: 10)], asleep: 540)) == nil)
    }

    func gpuTimeIsDifferenced() throws {
        var accountant = Accountant(resolver: resolver)
        let path = "/Applications/Game.app/Contents/MacOS/Game"
        _ = accountant.ingest(snapshot(0, [process(7, path: path)], gpu: [7: 1_000_000_000]))
        let interval = try require(accountant.ingest(snapshot(60, [process(7, path: path, cpu: 1)], gpu: [7: 31_000_000_000])))
        expect(interval.usages.first?.gpuSeconds == 30)
    }

    /// Mach ticks for a process start `seconds` on the snapshots' awake clock.
    static func ticks(_ seconds: Double) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64(seconds * 1e9) * UInt64(info.denom) / UInt64(info.numer)
    }

    func processLaunchedBetweenSnapshotsCountsFromZero() throws {
        var accountant = Accountant(resolver: resolver)
        let old = "/Applications/Old.app/Contents/MacOS/Old", new = "/Applications/New.app/Contents/MacOS/New"
        _ = accountant.ingest(snapshot(0, [process(1, path: old)]))
        // New launched 30 s in (awake clock 130 s); Late appears now but started long ago, so its past is unknown.
        let interval = try require(accountant.ingest(snapshot(60, [
            process(1, path: old, cpu: 1_000_000_000, energy: 1_000_000_000),
            process(2, path: new, cpu: 2_000_000_000, energy: 5_000_000_000, start: Self.ticks(130)),
            process(3, path: "/Applications/Late.app/Contents/MacOS/Late", cpu: 9_000_000_000, energy: 9_000_000_000, start: Self.ticks(50)),
        ], gpu: [2: 4_000_000_000])))
        let byName = Dictionary(uniqueKeysWithValues: interval.usages.map { ($0.app.name, $0) })
        expect(byName["New"]?.joules == 5)
        expect(byName["New"]?.gpuSeconds == 4)
        expect(byName["Old"]?.joules == 1)
        expect(byName["Late"] == nil)
    }

    func firstGPUUseOfARunningProcessCounts() throws {
        var accountant = Accountant(resolver: resolver)
        let path = "/Applications/Model.app/Contents/MacOS/Model"
        _ = accountant.ingest(snapshot(0, [process(7, path: path)]))
        let interval = try require(accountant.ingest(snapshot(60, [process(7, path: path, cpu: 1)], gpu: [7: 20_000_000_000])))
        expect(interval.usages.first?.gpuSeconds == 20)
    }

    func systemAppsAreAppsButFrameworkBundlesAreNot() throws {
        let mail = resolver.identity(for: process(1, path: "/System/Applications/Mail.app/Contents/MacOS/Mail"), processes: [:])
        let spotlight = resolver.identity(for: process(2, path: "/System/Library/CoreServices/Spotlight.app/Contents/MacOS/Spotlight"), processes: [:])
        let tool = resolver.identity(for: process(3, path: "/opt/homebrew/bin/node"), processes: [:])
        expect(mail.category == .app)
        expect(spotlight.category == .system)
        expect(tool.category == .tool)
    }
}

struct GraphicsTests {
    func heavyNewcomerGetsTheEnergyNotTheCompositor() throws {
        let model = GPUModel()
        // A compositor alone: a tenth of the time on a nearly idle chip.
        for _ in 0..<5 { _ = model.share(joules: 1.5, duration: 5, seconds: ["ws": 0.5]) }
        // A language model joins; the compositor's time stretches because the chip is busy.
        var shares: [String: Double] = [:]
        for _ in 0..<3 { shares = model.share(joules: 175, duration: 5, seconds: ["ws": 0.9, "llm": 4.2]) }
        let total = shares.values.reduce(0, +)
        expect(abs(total - (175 - 0.15 * 5)) < 0.01)
        expect((shares["llm"] ?? 0) > total * 0.95)
        // It exits mid-interval: its last joules have no owner, the compositor must not inherit them.
        let after = model.share(joules: 60, duration: 5, seconds: ["ws": 0.6], complete: false)
        expect((after["ws"] ?? 0) < 5)
    }

    func twoStrangersShareByTime() throws {
        let shares = GPUModel().share(joules: 100.75, duration: 5, seconds: ["a": 3, "b": 1])
        expect(abs((shares["a"] ?? 0) - 75) < 0.01)
        expect(abs((shares["b"] ?? 0) - 25) < 0.01)
    }

    func gpuEnergyLandsOnTheAppAndItsProcess() throws {
        var accountant = Accountant(resolver: resolver)
        let path = "/Applications/Game.app/Contents/MacOS/Game"
        var first = snapshot(0, [process(7, path: path)], gpu: [7: 1_000_000_000])
        first.gpuEnergy = 5_000_000_000
        _ = accountant.ingest(first)
        var second = snapshot(60, [process(7, path: path, cpu: 1_000_000_000, energy: 10_000_000_000)], gpu: [7: 31_000_000_000])
        second.gpuEnergy = 605_000_000_000
        // The processor rail drew 0.25 W × 60 s = 15 J for 10 J on the counters.
        let interval = try require(accountant.ingest(second, cpuRailWatts: 0.25))
        let game = try require(interval.usages.first)
        expect(interval.cpuScale == 1.5)
        expect(interval.gpuJoules == 600)
        // 600 J minus the chip's idle floor of 0.15 W.
        expect(abs(game.gpuJoules - 591) < 0.01)
        expect(abs(game.joules - 606) < 0.01)
        expect(abs((game.members["Game"] ?? 0) - 606) < 0.01)
    }

    func railScaleStaysWithinBounds() throws {
        var accountant = Accountant(resolver: resolver)
        let path = "/Applications/A.app/Contents/MacOS/A"
        _ = accountant.ingest(snapshot(0, [process(1, path: path)]))
        // Idle: the rail's standing draw is not blown up onto the one process that ran.
        let idle = try require(accountant.ingest(snapshot(60, [process(1, path: path, cpu: 1, energy: 1_000_000_000)]), cpuRailWatts: 1))
        expect(idle.cpuScale == 2)
        expect(idle.usages.first?.joules == 2)
        // A sampled rail below the counters (a burst between samples) never scales down.
        let burst = try require(accountant.ingest(snapshot(120, [process(1, path: path, cpu: 2, energy: 601_000_000_000)]), cpuRailWatts: 5))
        expect(burst.cpuScale == 1)
    }

    func railAverageWeightsByTime() throws {
        let start = Date(timeIntervalSince1970: 0)
        let readings = [RailReading(date: start.addingTimeInterval(1), system: 10, cpu: 2),
                        RailReading(date: start.addingTimeInterval(4), system: 20, cpu: nil, display: 1)]
        let average = RailAverage.of(readings, from: start, maxGap: 15)
        expect(average.system == 17.5)
        expect(average.cpu == 2)
        expect(average.display == 1)
        expect(RailAverage.of([], from: start, maxGap: 15).system == nil)
        expect(RailReading(date: start, system: 30, battery: 31).total(onBattery: true) == 31)
        expect(RailReading(date: start, system: 30, battery: 31).total(onBattery: false) == 30)
        expect(GPUEnergyProbe.nanojoules(3, unit: "mJ") == 3_000_000)
        expect(GPUEnergyProbe.nanojoules(3, unit: "kWh") == nil)
    }
}

struct CoalitionTests {
    let app = "/Applications/Build.app/Contents/MacOS/Build"
    let windowServer = "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"

    /// Coalition 10: an app whose main process (pid 1) is readable. Coalition 20: WindowServer (pid 2), owned by root.
    func snap(_ t: Double, app energy: UInt64, appProcess: UInt64, ws: UInt64 = 0, gpu: (app: UInt64, ws: UInt64) = (0, 0), chip: UInt64? = nil,
              extra: [UInt64: CoalitionReading] = [:]) -> Accountant.Snapshot {
        var snapshot = snapshot(t, [process(1, path: app, cpu: appProcess / 2, energy: appProcess)])
        snapshot.coalitions = [10: CoalitionReading(cpuNanos: energy / 2, gpuNanos: gpu.app / 30, energyNanojoules: energy, gpuEnergyNanojoules: gpu.app, idleWakeups: 0),
                               20: CoalitionReading(cpuNanos: ws / 2, gpuNanos: gpu.ws / 30, energyNanojoules: ws, gpuEnergyNanojoules: gpu.ws, idleWakeups: 0)]
            .merging(extra) { $1 }
        snapshot.membership = [1: 10, 2: 20]
        snapshot.others = [2: windowServer]
        snapshot.gpuEnergy = chip
        return snapshot
    }

    func exitedProcessesAndRootDaemonsAreCounted() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snap(0, app: 0, appProcess: 0))
        // The app's coalition used 100 J, only 20 J of it by the process still alive: compilers came and went.
        let interval = try require(accountant.ingest(snap(60, app: 100_000_000_000, appProcess: 20_000_000_000, ws: 30_000_000_000)))
        expect(interval.byCoalition)
        let build = try require(interval.usages.first { $0.app.name == "Build" })
        expect(build.joules == 100)
        expect(build.cpuSeconds == 50)
        expect(build.members["Build"] == 20)
        expect(build.members[Accountant.otherProcesses] == 80)
        let ws = try require(interval.usages.first { $0.app.name == "WindowServer" })
        expect(ws.joules == 30)
        expect(ws.estimatedJoules == 0)
        expect(ws.app.category == .system)
        expect(ws.members["WindowServer"] == 30)
        // The rail scales everything, members included.
        let scaled = try require(accountant.ingest(snap(120, app: 200_000_000_000, appProcess: 40_000_000_000, ws: 30_000_000_000), cpuRailWatts: 2.5))
        expect(scaled.cpuScale == 1.5)
        expect(scaled.usages.first?.joules == 150)
        expect(scaled.usages.first?.members[Accountant.otherProcesses] == 120)
    }

    func kernelBillsGraphicsPerCoalition() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snap(0, app: 0, appProcess: 0, chip: 0))
        // The chip counted 2000 J; the kernel billed 1800 J to the app and 100 J to WindowServer.
        let interval = try require(accountant.ingest(snap(60, app: 6_000_000_000, appProcess: 6_000_000_000, ws: 1_000_000_000,
                                                          gpu: (1_800_000_000_000, 100_000_000_000), chip: 2_000_000_000_000)))
        let build = try require(interval.usages.first { $0.app.name == "Build" })
        // Proportions from the bill, amount from the chip: 1800 of 1900 billed joules, of 2000 measured.
        expect(abs(build.gpuJoules - 2000 * 18 / 19) < 0.001)
        expect(abs(build.joules - (6 + 2000 * 18 / 19)) < 0.001)
        expect(build.gpuSeconds == 60)
        expect(interval.gpuJoules == 2000)
        let total = interval.usages.reduce(0) { $0 + $1.gpuJoules }
        expect(abs(total - 2000) < 0.001)
    }

    func graphicsOfAnExitedProcessIsNotPinnedOnAHelper() throws {
        var accountant = Accountant(resolver: resolver)
        var first = snap(0, app: 0, appProcess: 0, chip: 0)
        first.gpu = [1: 0]
        _ = accountant.ingest(first)
        // The coalition was on the GPU for 40 s, its surviving process only for 4 s of them.
        var second = snap(60, app: 6_000_000_000, appProcess: 6_000_000_000, gpu: (1_200_000_000_000, 0), chip: 1_200_000_000_000)
        second.gpu = [1: 4_000_000_000]
        let build = try require(try require(accountant.ingest(second)).usages.first { $0.app.name == "Build" })
        expect(build.gpuSeconds == 40)
        expect(abs((build.members["Build"] ?? 0) - (6 + 120)) < 0.001)
        expect(abs((build.members[Accountant.otherProcesses] ?? 0) - 1080) < 0.001)
    }

    func neuralEngineEnergyCountsForItsApp() throws {
        var accountant = Accountant(resolver: resolver)
        var first = snap(0, app: 0, appProcess: 0)
        first.coalitions[10]?.aneEnergyNanojoules = 1_000_000_000
        first.coalitions[20]?.aneEnergyNanojoules = 0
        _ = accountant.ingest(first)
        var second = snap(60, app: 6_000_000_000, appProcess: 6_000_000_000, ws: 1_000_000_000)
        second.coalitions[10]?.aneEnergyNanojoules = 121_000_000_000
        second.coalitions[20]?.aneEnergyNanojoules = 0
        let interval = try require(accountant.ingest(second, cpuRailWatts: 0.175))
        let build = try require(interval.usages.first { $0.app.name == "Build" })
        // 6 J processor × 1.5 from the rail, plus 120 J Neural Engine that the rail factor must not touch.
        expect(interval.cpuScale == 1.5)
        expect(build.aneJoules == 120)
        expect(build.joules == 129)
        expect(build.members[Accountant.neuralEngine] == 120)
        expect(interval.usages.first { $0.app.name == "WindowServer" }?.aneJoules == 0)

        // A misread layout would show as an impossible power and is dropped.
        var third = snap(120, app: 7_000_000_000, appProcess: 7_000_000_000, ws: 1_000_000_000)
        third.coalitions[10]?.aneEnergyNanojoules = 9_000_000_000_000
        third.coalitions[20]?.aneEnergyNanojoules = 0
        let absurd = try require(accountant.ingest(third))
        expect(absurd.usages.first { $0.app.name == "Build" }?.aneJoules == 0)
    }

    func billThatContradictsTheChipIsNotUsed() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snap(0, app: 0, appProcess: 0, chip: 0))
        // A kernel whose layout Joule misreads: the "graphics energy" is some other, huge counter.
        let interval = try require(accountant.ingest(snap(60, app: 6_000_000_000, appProcess: 6_000_000_000,
                                                          gpu: (90_000_000_000_000, 0), chip: 600_000_000_000)))
        let build = try require(interval.usages.first { $0.app.name == "Build" })
        // Falls back to sharing the chip's 600 J by GPU time (minus its idle floor).
        expect(abs(build.gpuJoules - 591) < 0.01)
    }

    func newCoalitionCountsFromZeroAnOldUnseenOneDoesNot() throws {
        var accountant = Accountant(resolver: resolver)
        _ = accountant.ingest(snap(0, app: 0, appProcess: 0))
        var second = snap(60, app: 1_000_000_000, appProcess: 1_000_000_000, extra: [
            // Created since (id above everything seen before): all of its 40 J are new.
            30: CoalitionReading(cpuNanos: 1, energyNanojoules: 40_000_000_000),
            // Older than the newest known one but never seen: its past is unknown.
            15: CoalitionReading(cpuNanos: 1, energyNanojoules: 70_000_000_000),
        ])
        second.membership[3] = 30
        second.membership[4] = 15
        second.others[3] = "/usr/libexec/fresh"
        second.others[4] = "/usr/libexec/stale"
        let interval = try require(accountant.ingest(second))
        expect(interval.usages.first { $0.app.name == "fresh" }?.joules == 40)
        expect(interval.usages.first { $0.app.name == "stale" } == nil)
    }

    func kernelLayoutIsFoundByItsLandmark() throws {
        var fields = [UInt64](repeating: 0, count: 64)
        fields[3] = 24_000_000; fields[5] = 9; fields[8] = 5; fields[11] = 77
        // No landmark: the stable fields are still read, graphics energy is unknown.
        expect(CoalitionProbe.parse(fields)?.gpuEnergyNanojoules == nil)
        expect(CoalitionProbe.parse(fields)?.energyNanojoules == 77)
        expect(CoalitionProbe.parse(fields)?.idleWakeups == 9)
        // The landmark at 23 (this Mac's kernel) and at 21 (older layout) both lead to the field 18 words on.
        fields[23] = 7; fields[41] = 1234; fields[39] = 55
        expect(CoalitionProbe.parse(fields)?.gpuEnergyNanojoules == 1234)
        expect(CoalitionProbe.parse(fields)?.aneEnergyNanojoules == 55)
        fields[23] = 0; fields[21] = 7; fields[39] = 99
        expect(CoalitionProbe.parse(fields)?.gpuEnergyNanojoules == 99)
        expect(CoalitionProbe.parse([1, 2, 3]) == nil)
    }
}

struct ProbeParsingTests {
    func gpuCreatorPID() throws {
        expect(GPUProbe.parsePID("pid 412, WindowServer") == 412)
        expect(GPUProbe.parsePID("WindowServer") == nil)
    }

    func batteryTelemetryUsesSignedValues() throws {
        let props: [String: Any] = [
            "Voltage": NSNumber(value: 12_770), "Amperage": NSNumber(value: UInt64(bitPattern: -2134)),
            "ExternalConnected": false, "IsCharging": false, "CurrentCapacity": NSNumber(value: 80), "MaxCapacity": NSNumber(value: 100),
            "CycleCount": NSNumber(value: 12), "AvgTimeToEmpty": NSNumber(value: 624),
            "PowerTelemetryData": ["SystemLoad": NSNumber(value: 27_251), "BatteryPower": NSNumber(value: UInt64(bitPattern: -27_251))],
            "BatteryData": ["FullChargeCapacity": NSNumber(value: 8596), "RemainingCapacity": NSNumber(value: 6877), "DesignCapacity": NSNumber(value: 8579)],
        ]
        let reading = PowerProbe.parse(props, now: Date())
        expect(abs(reading.systemWatts - 27.251) < 0.001)
        expect(reading.batteryWatts < 0)
        expect(reading.source == .battery)
        expect(reading.percent == 80)
        expect(reading.minutesToEmpty == 624)
        expect(abs(reading.fullWh - 8596 * 11.55 / 1000) < 0.01)
        expect(reading.healthPercent == 100)
    }
}

struct WarningTests {
    let app = AppIdentity(key: "app:/Applications/Hog.app", name: "Hog", bundlePath: "/Applications/Hog.app", category: .app)

    func observation(_ minute: Double, watts: Double, front: String? = nil, source: PowerSource = .battery, blockers: [AppIdentity: String] = [:]) -> Observation {
        Observation(date: Date(timeIntervalSince1970: minute * 60), duration: 60, source: source, percent: 50, systemWatts: 12 + watts,
                    remainingWh: 50, fullWh: 100,
                    usages: [AppUsage(app: app, joules: watts * 60, cpuSeconds: 1, gpuSeconds: 0, idleWakeups: 0, members: [:])],
                    frontmost: front, blockers: blockers)
    }

    func sustainedForegroundDrainWarnsOnceWithinCooldown() throws {
        var engine = WarningEngine()
        var findings: [Finding] = []
        for minute in 1...20 { findings += engine.evaluate(observation(Double(minute), watts: 8, front: app.key)) }
        expect(findings.filter { $0.kind == .appHog }.count == 1)
        expect(findings.first?.title == "Hog braucht viel Energie")
    }

    func shortSpikeDoesNotWarn() throws {
        var engine = WarningEngine()
        var findings = engine.evaluate(observation(1, watts: 30, front: app.key))
        for minute in 2...10 { findings += engine.evaluate(observation(Double(minute), watts: 0.2, front: app.key)) }
        expect(findings.isEmpty)
    }

    func backgroundAppWarnsAtLowerThreshold() throws {
        var engine = WarningEngine()
        var findings: [Finding] = []
        for minute in 1...12 { findings += engine.evaluate(observation(Double(minute), watts: 2, front: "app:/Other.app")) }
        expect(findings.map(\.kind) == [.backgroundHog])
    }

    func noWarningsOnAdapterByDefault() throws {
        var engine = WarningEngine()
        var findings: [Finding] = []
        for minute in 1...20 { findings += engine.evaluate(observation(Double(minute), watts: 20, front: app.key, source: .adapter)) }
        expect(findings.isEmpty)
    }

    func mutedAppsStaySilent() throws {
        var settings = WarningSettings()
        settings.muted = [app.key]
        var engine = WarningEngine(settings: settings)
        var findings: [Finding] = []
        for minute in 1...20 { findings += engine.evaluate(observation(Double(minute), watts: 10, front: app.key)) }
        expect(findings.isEmpty)
    }

    func sleepBlockerAfterThreshold() throws {
        var engine = WarningEngine()
        var findings: [Finding] = []
        for minute in 0...31 { findings += engine.evaluate(observation(Double(minute), watts: 0, front: app.key, blockers: [app: "Video"])) }
        expect(findings.map(\.kind) == [.sleepBlocker])
    }

    func sleepDrain() throws {
        var engine = WarningEngine()
        let bad = SleepRecord(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 8 * 3600), percentBefore: 80, percentAfter: 66, onBattery: true)
        let fine = SleepRecord(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 8 * 3600), percentBefore: 80, percentAfter: 78, onBattery: true)
        expect(engine.evaluate(sleep: bad)?.kind == .sleepDrain)
        expect(engine.evaluate(sleep: fine) == nil)
    }
}

struct StoreTests {
    func temporaryStore() throws -> Store {
        try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("joule-test-\(UUID().uuidString).sqlite"))
    }

    func reportSplitsAppsServicesAndHardware() throws {
        let store = try temporaryStore()
        let now = Date()
        let app = AppIdentity(key: "app:/A.app", name: "A", bundlePath: "/A.app", category: .app)
        let service = AppIdentity(key: "system:mds", name: "mds", bundlePath: nil, category: .system)
        for i in 0..<10 {
            let end = now.addingTimeInterval(Double(i - 10) * 60)
            let start = end.addingTimeInterval(-60)
            let usages = [AppUsage(app: app, joules: 120, cpuSeconds: 6, gpuSeconds: 0, idleWakeups: 10, members: ["A": 120]),
                          AppUsage(app: service, joules: 60, cpuSeconds: 3, gpuSeconds: 0, idleWakeups: 0, members: [:])]
            try store.record(power: PowerSample(start: start, end: end, source: i < 5 ? .battery : .adapter, percent: 90 - Double(i), watts: 10,
                                                remainingWh: 50, fullWh: 100, brightness: 0.5, frontmost: app.key),
                             interval: Interval(start: start, end: end, usages: usages))
        }
        let all = try store.report(DateInterval(start: now.addingTimeInterval(-3600), end: now), bucket: 900, batteryOnly: false)
        expect(all.recordedSeconds == 600)
        expect(abs(all.totalJoules - 6000) < 0.001)
        expect(all.breakdown.apps == 1200)
        expect(all.breakdown.services == 600)
        expect(abs(all.breakdown.hardware - 4200) < 0.001)
        expect(all.apps.first?.app.name == "A")
        expect(all.apps.first?.backgroundShare == 0)
        expect(all.percentUsed == 4)

        let battery = try store.report(DateInterval(start: now.addingTimeInterval(-3600), end: now), bucket: 900, batteryOnly: true)
        expect(battery.recordedSeconds == 300)
        expect(battery.breakdown.apps == 600)

        let sessions = try store.sessions(since: now.addingTimeInterval(-3600))
        expect(sessions.count == 1)
        expect(sessions.first?.percentUsed == 4)
        try expect(try store.members(app: app.key, interval: DateInterval(start: now.addingTimeInterval(-3600), end: now)).first?.name == "A")
    }

    func displayAndGraphicsAreReportedSeparately() throws {
        let store = try temporaryStore()
        let now = Date()
        let app = AppIdentity(key: "app:/A.app", name: "A", bundlePath: "/A.app", category: .app)
        for i in 0..<10 {
            let end = now.addingTimeInterval(Double(i - 10) * 60), start = end.addingTimeInterval(-60)
            var usage = AppUsage(app: app, joules: 300, cpuSeconds: 6, gpuSeconds: 20, idleWakeups: 0, members: ["A": 300])
            usage.gpuJoules = 240
            usage.aneJoules = 30
            // 10 W in all: 5 W the app, 2 W the display, 3 W left.
            try store.record(power: PowerSample(start: start, end: end, source: .battery, percent: 90 - Double(i), watts: 10,
                                                remainingWh: 50, fullWh: 100, brightness: 0.5, frontmost: app.key, displayWatts: 2),
                             interval: Interval(start: start, end: end, usages: [usage]))
        }
        let report = try store.report(DateInterval(start: now.addingTimeInterval(-3600), end: now), bucket: 900, batteryOnly: false)
        expect(report.breakdown.apps == 3000)
        expect(abs(report.breakdown.display - 1200) < 0.001)
        expect(abs(report.breakdown.hardware - 1800) < 0.001)
        expect(abs(report.totalJoules - 6000) < 0.001)
        expect(report.apps.first?.gpuJoules == 2400)
        expect(report.apps.first?.aneJoules == 300)
        expect(report.breakdown.hardwareName == "Übrige Hardware")
        let session = try require(try store.sessions(since: now.addingTimeInterval(-3600)).first)
        let breakdown = try store.breakdown(of: session)
        expect(abs(breakdown.entries.reduce(0) { $0 + $1.percent } - breakdown.percentUsed) < 0.001)
        let display = try require(breakdown.entries.first { $0.kind == .display })
        expect(abs(display.percent - breakdown.percentUsed * 0.2) < 0.001)
    }

    func noticesRoundTrip() throws {
        let store = try temporaryStore()
        try store.addAlert(kind: .appHog, app: "app:/A.app", title: "T", body: "B", value: 1)
        try expect(try store.unreadAlertCount() == 1)
        try store.markAlertsRead()
        try expect(try store.unreadAlertCount() == 0)
        try expect(try store.alerts().first?.title == "T")
    }

    func demoDataProducesAPlausibleWeek() throws {
        let store = try temporaryStore()
        try DemoData.fill(store)
        let week = try store.report(Period.week.interval(), bucket: Period.week.bucket, batteryOnly: false)
        expect(week.apps.count > 5)
        expect(week.averageWatts > 3 && week.averageWatts < 40)
        expect(!week.sleeps.isEmpty)
        try expect(!(try store.sessions(since: Date().addingTimeInterval(-14 * 86400))).isEmpty)
    }
}

struct EstimateTests {
    func psTimeFormats() throws {
        expect(ForeignProbe.cpuSeconds("27:24.68") == 1644.68)
        expect(ForeignProbe.cpuSeconds("1:02:03.50") == 3723.5)
        expect(ForeignProbe.cpuSeconds("2-01:00:00.00") == 2 * 86400 + 3600)
        expect(ForeignProbe.cpuSeconds("abc") == nil)
        let parsed = ForeignProbe.parse("  412   27:24.68 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer\n  88 0:01.00 /usr/sbin/my daemon\n")
        expect(parsed[412]?.name == "WindowServer")
        expect(parsed[88]?.path == "/usr/sbin/my daemon")
    }

    func foreignProcessGetsEstimatedEnergy() throws {
        let ws = "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"
        let app = "/Applications/A.app/Contents/MacOS/A"
        var accountant = Accountant(resolver: resolver)
        var first = snapshot(0, [process(5, path: app)], gpu: [412: 0])
        first.foreign = [412: ForeignReading(pid: 412, cpuNanos: 10_000_000_000, path: ws)]
        _ = accountant.ingest(first)
        // The readable app needs 2 J per CPU-second; WindowServer used 3 CPU-seconds.
        var second = snapshot(60, [process(5, path: app, cpu: 4_000_000_000, energy: 8_000_000_000)], gpu: [412: 5_000_000_000])
        second.foreign = [412: ForeignReading(pid: 412, cpuNanos: 13_000_000_000, path: ws)]
        let interval = try require(accountant.ingest(second))
        let windowServer = try require(interval.usages.first { $0.app.name == "WindowServer" })
        expect(windowServer.joules == 6)
        expect(windowServer.estimatedJoules == 6)
        expect(windowServer.gpuSeconds == 5)
        expect(windowServer.app.category == .system)
        expect(interval.measuredJoules == 14)
    }

    func reusedForeignPidIsIgnored() throws {
        var accountant = Accountant(resolver: resolver)
        var first = snapshot(0, [])
        first.foreign = [9: ForeignReading(pid: 9, cpuNanos: 5_000_000_000, path: "/usr/libexec/a")]
        _ = accountant.ingest(first)
        var second = snapshot(60, [])
        second.foreign = [9: ForeignReading(pid: 9, cpuNanos: 9_000_000_000, path: "/usr/libexec/b")]
        try expect(try require(accountant.ingest(second)).usages.isEmpty)
    }

    func oldDatabaseIsMigratedWithoutLosingRows() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("joule-migrate-\(UUID().uuidString).sqlite")
        let old = try SQLiteDatabase(path: url.path)
        try old.execute("""
            CREATE TABLE usage(t REAL NOT NULL, app TEXT NOT NULL, source TEXT NOT NULL, joules REAL NOT NULL, cpu REAL NOT NULL, gpu REAL NOT NULL, wakeups REAL NOT NULL, fg INTEGER NOT NULL, dt REAL NOT NULL, PRIMARY KEY(t, app)) WITHOUT ROWID;
            CREATE TABLE usage_hourly(hour INTEGER NOT NULL, app TEXT NOT NULL, source TEXT NOT NULL, joules REAL NOT NULL, cpu REAL NOT NULL, gpu REAL NOT NULL, wakeups REAL NOT NULL, fg_seconds REAL NOT NULL, seconds REAL NOT NULL, PRIMARY KEY(hour, app, source)) WITHOUT ROWID;
            INSERT INTO usage VALUES(\(Date().timeIntervalSince1970 - 60), 'app:/A.app', 'battery', 42, 1, 0, 0, 1, 60);
            """)
        let store = try Store(url: url)
        let report = try store.report(DateInterval(start: Date().addingTimeInterval(-3600), end: Date()), bucket: 900, batteryOnly: false)
        expect(report.apps.first?.joules == 42)
        expect(report.apps.first?.isEstimated == false)
        // A new interval with an estimated part can be written into the migrated tables.
        let ws = AppIdentity(key: "system:WindowServer", name: "WindowServer", bundlePath: nil, category: .system)
        var usage = AppUsage(app: ws, joules: 30, cpuSeconds: 10, gpuSeconds: 2, idleWakeups: 0, members: ["WindowServer": 30])
        usage.estimatedJoules = 30
        let end = Date(), start = end.addingTimeInterval(-60)
        try store.record(power: PowerSample(start: start, end: end, source: .battery, percent: 50, watts: 10, remainingWh: 50, fullWh: 100, brightness: nil, frontmost: nil),
                         interval: Interval(start: start, end: end, usages: [usage]))
        let after = try store.report(DateInterval(start: Date().addingTimeInterval(-3600), end: Date().addingTimeInterval(1)), bucket: 900, batteryOnly: false)
        expect(after.apps.first { $0.app.name == "WindowServer" }?.isEstimated == true)
        expect(after.breakdown.services == 30)
    }
}

struct SessionShareTests {
    func sharesAddUpToTheLostPercentage() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("joule-session-\(UUID().uuidString).sqlite"))
        let safari = AppIdentity(key: "app:/Applications/Safari.app", name: "Safari", bundlePath: "/Applications/Safari.app", category: .app)
        let ws = AppIdentity(key: "system:WindowServer", name: "WindowServer", bundlePath: nil, category: .system)
        let base = Date().addingTimeInterval(-3 * 3600)
        // Plugged in first, then 10 awake minutes on battery from 100 % to 90 %, 10 W each minute.
        try store.record(power: PowerSample(start: base.addingTimeInterval(-60), end: base, source: .adapter, percent: 100, watts: 10,
                                            remainingWh: 100, fullWh: 100, brightness: nil, frontmost: nil), interval: nil)
        for i in 0..<10 {
            let start = base.addingTimeInterval(Double(i) * 60), end = start.addingTimeInterval(60)
            var windowServer = AppUsage(app: ws, joules: 60, cpuSeconds: 60, gpuSeconds: 0, idleWakeups: 0, members: [:])
            windowServer.estimatedJoules = 60
            let usages = [AppUsage(app: safari, joules: 180, cpuSeconds: 60, gpuSeconds: 0, idleWakeups: 0, members: [:]), windowServer]
            try store.record(power: PowerSample(start: start, end: end, source: .battery, percent: 99 - Double(i), watts: 10,
                                                remainingWh: 90, fullWh: 100, brightness: nil, frontmost: safari.key),
                             interval: Interval(start: start, end: end, usages: usages))
        }
        // Then two hours asleep losing 3 %, and five more awake minutes to 85 %.
        let sleepStart = base.addingTimeInterval(600), wake = sleepStart.addingTimeInterval(7200)
        try store.recordSleep(SleepRecord(start: sleepStart, end: wake, percentBefore: 90, percentAfter: 87, onBattery: true))
        for i in 0..<5 {
            let start = wake.addingTimeInterval(Double(i) * 60), end = start.addingTimeInterval(60)
            try store.record(power: PowerSample(start: start, end: end, source: .battery, percent: 87 - Double(i) * 0.5, watts: 10,
                                                remainingWh: 87, fullWh: 100, brightness: nil, frontmost: nil),
                             interval: Interval(start: start, end: end, usages: [AppUsage(app: safari, joules: 180, cpuSeconds: 60, gpuSeconds: 0, idleWakeups: 0, members: [:])]))
        }
        let session = try require(try store.sessions(since: base.addingTimeInterval(-3600)).first)
        let breakdown = try store.breakdown(of: session)
        let sum = breakdown.entries.reduce(0) { $0 + $1.percent }
        expect(abs(sum - breakdown.percentUsed) < 0.001)
        expect(breakdown.entries.first { $0.kind == .sleep }?.percent == 3)
        // 15 awake minutes × 600 J = 9000 J; Safari 2700 J = 30 % of the awake drain.
        let awake = breakdown.percentUsed - 3
        expect(abs((breakdown.entries.first { $0.name == "Safari" }?.percent ?? 0) - awake * 2700 / 9000) < 0.001)
        expect(breakdown.entries.first { $0.name == "WindowServer" }?.estimated == true)
        expect(breakdown.entries.contains { $0.kind == .hardware })
        expect(!breakdown.startsAtRecording)
        expect(breakdown.sleepHours == 2)
    }
}

struct NarrativeTests {
    func session(_ used: Double, awake: Double = 3600, watts: Double = 10) -> DischargeSession {
        DischargeSession(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: awake), percentStart: 100, percentEnd: 100 - used,
                         joules: watts * awake, awakeSeconds: awake, ongoing: true)
    }

    func explainsAScreenDominatedLockedSession() throws {
        let chat = AppIdentity(key: "app:/C.app", name: "ChatGPT", bundlePath: nil, category: .app)
        var breakdown = SessionBreakdown(session: session(11), entries: [
            ShareEntry(kind: .hardware, name: "Display & Hardware", app: nil, joules: 0, percent: 10, estimated: false),
            ShareEntry(kind: .app, name: "ChatGPT", app: chat, joules: 0, percent: 0.4, estimated: false),
            ShareEntry(kind: .others, name: "Weitere Apps & Dienste", app: nil, joules: 0, percent: 0.6, estimated: false),
        ], sleepHours: 0, startsAtRecording: true, unrecordedSeconds: 0)
        breakdown.lockedSeconds = 55 * 60
        breakdown.lockedPercent = 7
        breakdown.averageBrightness = 0.8
        let text = Narrative.explain(breakdown, fullWh: 99, blockers: ["Claude"]).joined(separator: " ")
        expect(text.contains("hat dein Mac selbst gebraucht"))
        expect(text.contains("kaum eine Rolle"))
        expect(text.contains("ChatGPT (0,4\u{00A0}%)"))
        expect(text.contains("gesperrt"))
        expect(text.contains("Claude"))
        expect(text.contains("Helligkeit"))
        expect(text.contains("volle Ladung"))
    }

    func namesTheAppWhenOneDominates() throws {
        let steam = AppIdentity(key: "app:/S.app", name: "Steam", bundlePath: nil, category: .app)
        let breakdown = SessionBreakdown(session: session(20), entries: [
            ShareEntry(kind: .app, name: "Steam", app: steam, joules: 0, percent: 12, estimated: false),
            ShareEntry(kind: .hardware, name: "Display & Hardware", app: nil, joules: 0, percent: 8, estimated: false),
        ], sleepHours: 0, startsAtRecording: false, unrecordedSeconds: 0)
        let first = try require(Narrative.explain(breakdown, fullWh: 99).first)
        expect(first == "Am meisten hat Steam verbraucht: 12\u{00A0}% – mehr als die Hälfte des Verlusts.")
        expect(Narrative.explain(SessionBreakdown(session: session(0.4), entries: [], sleepHours: 0, startsAtRecording: false, unrecordedSeconds: 0), fullWh: 99).isEmpty)
    }
}

struct TimelineTests {
    func lanesAndDayStrips() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("joule-timeline-\(UUID().uuidString).sqlite"))
        let calendar = Calendar.current
        let base = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: Date().addingTimeInterval(-86400))!
        let safari = "app:/Applications/Safari.app", chat = "app:/Applications/ChatGPT.app"
        let fronts: [String?] = [safari, safari, safari, nil, chat, chat, Store.loginWindowKey, Store.loginWindowKey, safari, safari]
        for (i, front) in fronts.enumerated() {
            let start = base.addingTimeInterval(Double(i) * 60), end = start.addingTimeInterval(60)
            try store.record(power: PowerSample(start: start, end: end, source: .battery, percent: 90 - Double(i), watts: 8,
                                                remainingWh: 50, fullWh: 100, brightness: nil, frontmost: front), interval: nil)
        }
        try store.recordSleep(SleepRecord(start: base.addingTimeInterval(3600), end: base.addingTimeInterval(7200), percentBefore: 80, percentAfter: 79, onBattery: true))
        let session = try require(try store.sessions(since: base.addingTimeInterval(-60)).first)
        let timeline = try store.timeline(of: session)
        expect(timeline.points.count == 10)
        expect(timeline.lanes.first?.name == "Safari")
        expect(timeline.lanes.first?.blocks.count == 2)
        expect(timeline.lanes.first?.seconds == 300)
        expect(timeline.lanes.last?.kind == .locked)
        expect(timeline.lanes.last?.seconds == 120)

        let strips = try store.dayStrips(DateInterval(start: calendar.startOfDay(for: base), end: calendar.startOfDay(for: base).addingTimeInterval(86400)))
        let day = try require(strips.first)
        expect(day.blocks.contains { $0.kind == .battery && $0.end.timeIntervalSince($0.start) == 600 })
        expect(day.blocks.contains { $0.kind == .sleep })
        expect(day.percentUsed == 9)
    }
}

struct SleepCleanupTests {
    func rowsSpanningSleepAreRemoved() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("joule-sleep-\(UUID().uuidString).sqlite")
        var store: Store? = try Store(url: url)
        let base = Date().addingTimeInterval(-6 * 3600)
        func sample(_ start: Date, _ end: Date) -> PowerSample {
            PowerSample(start: start, end: end, source: .battery, percent: 80, watts: 0.2, remainingWh: 50, fullWh: 100, brightness: nil, frontmost: Store.loginWindowKey)
        }
        // Awake minute right before sleep, a dark-wake row spanning 40 minutes of it, the first minute after wake.
        try store!.record(power: sample(base.addingTimeInterval(-60), base), interval: nil)
        try store!.recordSleep(SleepRecord(start: base, end: base.addingTimeInterval(3 * 3600), percentBefore: 80, percentAfter: 79, onBattery: true))
        try store!.record(power: sample(base.addingTimeInterval(10), base.addingTimeInterval(2400)), interval: nil)
        try store!.record(power: sample(base.addingTimeInterval(3 * 3600), base.addingTimeInterval(3 * 3600 + 60)), interval: nil)
        store = nil
        let reopened = try Store(url: url)
        let report = try reopened.report(DateInterval(start: base.addingTimeInterval(-3600), end: Date()), bucket: 3600, batteryOnly: false)
        expect(report.recordedSeconds == 120)
    }
}

struct SessionSplitTests {
    func chargingWhileAsleepStartsANewSession() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("joule-split-\(UUID().uuidString).sqlite"))
        let base = Date().addingTimeInterval(-3 * 86400)
        func minute(_ at: Date, _ percent: Double) throws {
            try store.record(power: PowerSample(start: at.addingTimeInterval(-60), end: at, source: .battery, percent: percent, watts: 8,
                                                remainingWh: percent, fullWh: 100, brightness: nil, frontmost: nil), interval: nil)
        }
        // Day 1: 77 → 60 in ten minutes, then 20 hours asleep on battery (still the same charge).
        for i in 0..<10 { try minute(base.addingTimeInterval(Double(i) * 60), 77 - Double(i) * 1.9) }
        try store.recordSleep(SleepRecord(start: base.addingTimeInterval(600), end: base.addingTimeInterval(20 * 3600), percentBefore: 60, percentAfter: 58, onBattery: true))
        for i in 0..<10 { try minute(base.addingTimeInterval(20 * 3600 + Double(i) * 60), 58 - Double(i)) }
        // Then charged with the lid closed, never seeing the adapter, and used from 100 %.
        let later = base.addingTimeInterval(30 * 3600)
        try store.recordSleep(SleepRecord(start: base.addingTimeInterval(20 * 3600 + 600), end: later, percentBefore: 49, percentAfter: 100, onBattery: false))
        for i in 0..<10 { try minute(later.addingTimeInterval(Double(i) * 60), 100 - Double(i)) }

        let sessions = try store.sessions(since: base.addingTimeInterval(-3600))
        expect(sessions.count == 2)
        let current = try require(sessions.first)
        expect(current.ongoing)
        expect(current.chargedUnseen)
        expect(current.percentStart == 100)
        expect(current.percentUsed == 9)
        let first = try require(sessions.last)
        expect(first.percentStart == 77)
        expect(first.percentEnd == 49)

        let breakdown = try store.breakdown(of: current)
        expect(!breakdown.startsAtRecording)
        expect(breakdown.unrecordedSeconds < 120)
        try expect(try store.breakdown(of: first).startsAtRecording)

        let strips = try store.dayStrips(DateInterval(start: base.addingTimeInterval(-86400), end: Date()))
        expect(strips.contains { $0.blocks.contains { $0.kind == .charging } })
    }
}

// The Command Line Tools ship neither XCTest nor the Swift Testing macros, so: a tiny harness.
nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var current = ""
nonisolated(unsafe) var passedCount = 0

func expect(_ condition: @autoclosure () throws -> Bool, file: String = #fileID, line: Int = #line) rethrows {
    if try !condition() { failures.append("\(current) – \(file):\(line)") }
}

struct RequirementFailed: Error {}

func require<T>(_ value: T?, file: String = #fileID, line: Int = #line) throws -> T {
    guard let value else { failures.append("\(current) – \(file):\(line) (require)"); throw RequirementFailed() }
    return value
}

func run(_ name: String, _ body: () throws -> Void) {
    current = name
    let before = failures.count
    do { try body() } catch is RequirementFailed {} catch { failures.append("\(name) – \(error)") }
    if failures.count == before { passedCount += 1 }
    print(failures.count == before ? "✓ \(name)" : "✗ \(name)")
}

run("AccountantTests.helpersAndResponsibleProcessesJoinTheirApp") { try AccountantTests().helpersAndResponsibleProcessesJoinTheirApp() }
run("AccountantTests.reusedPidDoesNotProduceADelta") { try AccountantTests().reusedPidDoesNotProduceADelta() }
run("AccountantTests.sleepBetweenSnapshotsDiscardsTheInterval") { try AccountantTests().sleepBetweenSnapshotsDiscardsTheInterval() }
run("AccountantTests.gpuTimeIsDifferenced") { try AccountantTests().gpuTimeIsDifferenced() }
run("AccountantTests.processLaunchedBetweenSnapshotsCountsFromZero") { try AccountantTests().processLaunchedBetweenSnapshotsCountsFromZero() }
run("AccountantTests.firstGPUUseOfARunningProcessCounts") { try AccountantTests().firstGPUUseOfARunningProcessCounts() }
run("AccountantTests.systemAppsAreAppsButFrameworkBundlesAreNot") { try AccountantTests().systemAppsAreAppsButFrameworkBundlesAreNot() }
run("GraphicsTests.heavyNewcomerGetsTheEnergyNotTheCompositor") { try GraphicsTests().heavyNewcomerGetsTheEnergyNotTheCompositor() }
run("GraphicsTests.twoStrangersShareByTime") { try GraphicsTests().twoStrangersShareByTime() }
run("GraphicsTests.gpuEnergyLandsOnTheAppAndItsProcess") { try GraphicsTests().gpuEnergyLandsOnTheAppAndItsProcess() }
run("GraphicsTests.railScaleStaysWithinBounds") { try GraphicsTests().railScaleStaysWithinBounds() }
run("GraphicsTests.railAverageWeightsByTime") { try GraphicsTests().railAverageWeightsByTime() }
run("CoalitionTests.exitedProcessesAndRootDaemonsAreCounted") { try CoalitionTests().exitedProcessesAndRootDaemonsAreCounted() }
run("CoalitionTests.kernelBillsGraphicsPerCoalition") { try CoalitionTests().kernelBillsGraphicsPerCoalition() }
run("CoalitionTests.graphicsOfAnExitedProcessIsNotPinnedOnAHelper") { try CoalitionTests().graphicsOfAnExitedProcessIsNotPinnedOnAHelper() }
run("CoalitionTests.neuralEngineEnergyCountsForItsApp") { try CoalitionTests().neuralEngineEnergyCountsForItsApp() }
run("CoalitionTests.billThatContradictsTheChipIsNotUsed") { try CoalitionTests().billThatContradictsTheChipIsNotUsed() }
run("CoalitionTests.newCoalitionCountsFromZeroAnOldUnseenOneDoesNot") { try CoalitionTests().newCoalitionCountsFromZeroAnOldUnseenOneDoesNot() }
run("CoalitionTests.kernelLayoutIsFoundByItsLandmark") { try CoalitionTests().kernelLayoutIsFoundByItsLandmark() }
run("ProbeParsingTests.gpuCreatorPID") { try ProbeParsingTests().gpuCreatorPID() }
run("ProbeParsingTests.batteryTelemetryUsesSignedValues") { try ProbeParsingTests().batteryTelemetryUsesSignedValues() }
run("WarningTests.sustainedForegroundDrainWarnsOnceWithinCooldown") { try WarningTests().sustainedForegroundDrainWarnsOnceWithinCooldown() }
run("WarningTests.shortSpikeDoesNotWarn") { try WarningTests().shortSpikeDoesNotWarn() }
run("WarningTests.backgroundAppWarnsAtLowerThreshold") { try WarningTests().backgroundAppWarnsAtLowerThreshold() }
run("WarningTests.noWarningsOnAdapterByDefault") { try WarningTests().noWarningsOnAdapterByDefault() }
run("WarningTests.mutedAppsStaySilent") { try WarningTests().mutedAppsStaySilent() }
run("WarningTests.sleepBlockerAfterThreshold") { try WarningTests().sleepBlockerAfterThreshold() }
run("WarningTests.sleepDrain") { try WarningTests().sleepDrain() }
run("StoreTests.reportSplitsAppsServicesAndHardware") { try StoreTests().reportSplitsAppsServicesAndHardware() }
run("StoreTests.displayAndGraphicsAreReportedSeparately") { try StoreTests().displayAndGraphicsAreReportedSeparately() }
run("StoreTests.noticesRoundTrip") { try StoreTests().noticesRoundTrip() }
run("StoreTests.demoDataProducesAPlausibleWeek") { try StoreTests().demoDataProducesAPlausibleWeek() }
run("EstimateTests.psTimeFormats") { try EstimateTests().psTimeFormats() }
run("EstimateTests.foreignProcessGetsEstimatedEnergy") { try EstimateTests().foreignProcessGetsEstimatedEnergy() }
run("EstimateTests.reusedForeignPidIsIgnored") { try EstimateTests().reusedForeignPidIsIgnored() }
run("EstimateTests.oldDatabaseIsMigratedWithoutLosingRows") { try EstimateTests().oldDatabaseIsMigratedWithoutLosingRows() }
run("SessionShareTests.sharesAddUpToTheLostPercentage") { try SessionShareTests().sharesAddUpToTheLostPercentage() }
run("NarrativeTests.explainsAScreenDominatedLockedSession") { try NarrativeTests().explainsAScreenDominatedLockedSession() }
run("NarrativeTests.namesTheAppWhenOneDominates") { try NarrativeTests().namesTheAppWhenOneDominates() }
run("TimelineTests.lanesAndDayStrips") { try TimelineTests().lanesAndDayStrips() }
run("SleepCleanupTests.rowsSpanningSleepAreRemoved") { try SleepCleanupTests().rowsSpanningSleepAreRemoved() }
run("SessionSplitTests.chargingWhileAsleepStartsANewSession") { try SessionSplitTests().chargingWhileAsleepStartsANewSession() }
print("")
if failures.isEmpty { print("\(passedCount) Prüfungen bestanden.") } else { failures.forEach { print("FEHLER", $0) }; exit(1) }
