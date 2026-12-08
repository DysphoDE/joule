import Darwin
import Foundation

public enum AppCategory: String, Codable, Sendable {
    /// A regular app with a bundle, including its helpers and the XPC services working for it.
    case app
    /// macOS services outside any app (WindowServer is root-owned and not visible).
    case system
    /// Command-line tools and other standalone executables.
    case tool
}

public struct AppIdentity: Hashable, Codable, Sendable {
    public var key: String
    public var name: String
    public var bundlePath: String?
    public var category: AppCategory

    public init(key: String, name: String, bundlePath: String?, category: AppCategory) {
        self.key = key
        self.name = name
        self.bundlePath = bundlePath
        self.category = category
    }
}

/// Energy one app group used during one interval.
public struct AppUsage: Sendable {
    public var app: AppIdentity
    public var joules: Double
    public var cpuSeconds: Double
    public var gpuSeconds: Double
    public var idleWakeups: Double
    /// Process name → joules, for the detail view.
    public var members: [String: Double]
    /// Part of `joules` estimated from CPU time (processes Joule cannot read directly).
    public var estimatedJoules: Double = 0
    /// Part of `joules` the graphics chip used for this app.
    public var gpuJoules: Double = 0
    /// Part of `joules` the Neural Engine used for this app.
    public var aneJoules: Double = 0
}

public struct Interval: Sendable {
    public var start: Date
    public var end: Date
    public var usages: [AppUsage]
    /// Factor that brought the per-process energy counters up to the measured processor rail (1 = unscaled).
    public var cpuScale: Double = 1
    /// Energy the graphics chip used in the interval, nil if this Mac does not report it.
    public var gpuJoules: Double?
    /// The usages come from the kernel's per-coalition counters (complete), not from per-process ones.
    public var byCoalition = false
    public var duration: Double { end.timeIntervalSince(start) }
    public var measuredJoules: Double { usages.reduce(0) { $0 + $1.joules } }

    public init(start: Date, end: Date, usages: [AppUsage], cpuScale: Double = 1, gpuJoules: Double? = nil) {
        self.start = start
        self.end = end
        self.usages = usages
        self.cpuScale = cpuScale
        self.gpuJoules = gpuJoules
    }
}

/// Turns cumulative kernel counters into per-app deltas.
///
/// Where the kernel exposes them, the counters of its resource coalitions are used: one per app
/// (with its helpers and child processes) or daemon. They cover every process on the Mac, whoever
/// owns it, and keep what a process used after it has exited. An app's energy then has two parts.
/// Processor: the coalition's energy counter, which models only part of what the processor rail
/// really draws, scaled up to the rail where a sensor exists. Graphics: the GPU energy the kernel
/// billed to the coalition, cross-checked against the chip's own counter. Neural Engine: the
/// energy the kernel billed to the coalition, taken as it is – nothing else measures that chip.
///
/// Without coalitions, per-process counters stand in: other users' processes are estimated from
/// CPU time, what a process did in the interval in which it exited is lost, and the GPU's energy
/// is shared out by GPU time weighted with a learned cost per app (`GPUModel`).
public struct Accountant {
    public struct Snapshot: Sendable {
        public var date: Date
        public var continuous: Double
        public var awake: Double
        public var processes: [ProcessReading]
        public var gpu: [pid_t: UInt64]
        /// CPU time of the processes missing from `processes`, via ps.
        public var foreign: [pid_t: ForeignReading]
        /// Cumulative energy of the graphics chip in nanojoules, nil if unknown.
        public var gpuEnergy: UInt64?
        /// Kernel counters per resource coalition; empty where the kernel does not expose them.
        public var coalitions: [UInt64: CoalitionReading] = [:]
        /// Process → its coalition, for every process on the Mac.
        public var membership: [pid_t: UInt64] = [:]
        /// Executable paths of the processes missing from `processes` (not readable by this user).
        public var others: [pid_t: String] = [:]

        public init(date: Date, continuous: Double, awake: Double, processes: [ProcessReading], gpu: [pid_t: UInt64], foreign: [pid_t: ForeignReading] = [:], gpuEnergy: UInt64? = nil) {
            self.date = date
            self.continuous = continuous
            self.awake = awake
            self.processes = processes
            self.gpu = gpu
            self.foreign = foreign
            self.gpuEnergy = gpuEnergy
        }

        public static func capture() -> Snapshot {
            let scan = ProcessProbe.scan()
            var coalitions: [UInt64: CoalitionReading] = [:]
            var membership: [pid_t: UInt64] = [:]
            if CoalitionProbe.isAvailable {
                for pid in scan.processes.map(\.pid) + scan.others.keys {
                    guard let id = CoalitionProbe.id(of: pid) else { continue }
                    membership[pid] = id
                    if coalitions[id] == nil, let reading = CoalitionProbe.read(id) { coalitions[id] = reading }
                }
            }
            // ps is only needed to estimate other users' processes where the kernel's own grouping is missing.
            var foreign: [pid_t: ForeignReading] = [:]
            if coalitions.isEmpty {
                let readable = Set(scan.processes.map(\.pid))
                foreign = ForeignProbe.readAll().filter { !readable.contains($0.key) }
            }
            var snapshot = Snapshot(date: Date(), continuous: Clock.continuous(), awake: Clock.awake(), processes: scan.processes, gpu: GPUProbe.readAll(),
                                    foreign: foreign, gpuEnergy: GPUEnergyProbe.shared.nanojoules())
            snapshot.coalitions = coalitions
            snapshot.membership = membership
            snapshot.others = scan.others
            return snapshot
        }
    }

    private struct Key: Hashable { var pid: pid_t; var start: UInt64 }

    private var previous: Snapshot?
    private var previousByKey: [Key: ProcessReading] = [:]
    private var previousGPU: [Key: UInt64] = [:]
    /// Processes that used the GPU in the last interval; if one is gone, part of this interval's GPU energy has no owner left.
    private var gpuActive: Set<pid_t> = []
    /// Which app each coalition belongs to; decided once so it does not change when its first process exits.
    private var coalitionApps: [UInt64: AppIdentity] = [:]
    /// Running totals of GPU energy, the kernel's per-coalition sum against the chip's own counter.
    private var gpuEvidence = (kernel: 0.0, chip: 0.0)
    private let resolver: AppResolver
    private let gpuModel: GPUModel
    /// Joules per CPU-second seen on readable processes; carried over quiet intervals.
    private(set) var efficiency = 1.0

    /// - Parameter gpuModel: share one between accountants so they learn from each other's intervals.
    public init(resolver: AppResolver = AppResolver(), gpuModel: GPUModel = GPUModel()) {
        self.resolver = resolver
        self.gpuModel = gpuModel
    }

    /// Forget the baseline, e.g. on sleep, so no delta spans the boundary.
    public mutating func reset() {
        previous = nil
        previousByKey = [:]
        previousGPU = [:]
        gpuActive = []
        coalitionApps = [:]
    }

    /// Bounds for the processor scale: the counters never exceed the rail, and at idle the rail's
    /// standing draw belongs to no process, so it is not blown up onto the few that ran.
    static let scaleRange = 1.0...2.0
    /// Returns nil for the first snapshot and whenever the interval is not trustworthy.
    ///
    /// - Parameter cpuRailWatts: mean power on the processor rail over the interval, if a sensor exists.
    public mutating func ingest(_ snapshot: Snapshot, cpuRailWatts: Double? = nil) -> Interval? {
        let byKey = Dictionary(snapshot.processes.map { (Key(pid: $0.pid, start: $0.startTime), $0) }, uniquingKeysWith: { a, _ in a })
        var gpuByKey: [Key: UInt64] = [:]
        for reading in snapshot.processes {
            if let gpu = snapshot.gpu[reading.pid] { gpuByKey[Key(pid: reading.pid, start: reading.startTime)] = gpu }
        }
        defer {
            previous = snapshot
            previousByKey = byKey
            previousGPU = gpuByKey
        }
        guard let previous else { return nil }
        let wall = snapshot.date.timeIntervalSince(previous.date)
        let continuous = snapshot.continuous - previous.continuous
        let awake = snapshot.awake - previous.awake
        // Sleep in between, a clock change or a long stall: start over.
        guard wall > 0.5, continuous > 0.5, continuous - awake < 2, abs(wall - continuous) < 5, continuous < 15 * 60 else { return nil }

        let pidMap = Dictionary(snapshot.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var deltas: [ProcessDelta] = []
        for (key, now) in byKey {
            // Launched since the last snapshot: everything it has used so far falls into this interval.
            let launched = previousByKey[key] == nil && Double(ProcessProbe.machToNanos(now.startTime)) / 1e9 > previous.awake
            guard let before = previousByKey[key] ?? (launched ? ProcessReading(pid: now.pid, startTime: now.startTime, path: now.path, name: now.name,
                                                                               responsiblePID: now.responsiblePID, cpuNanos: 0, energyNanojoules: 0, idleWakeups: 0) : nil) else { continue }
            guard now.cpuNanos >= before.cpuNanos, now.energyNanojoules >= before.energyNanojoules else { continue }
            let joules = Double(now.energyNanojoules - before.energyNanojoules) / 1e9
            let cpu = Double(now.cpuNanos - before.cpuNanos) / 1e9
            // No GPU entry last time means the process had not used the GPU yet: all of its time is new.
            let gpuNow = gpuByKey[key] ?? 0, gpuBefore = previousGPU[key] ?? 0
            let gpu = gpuNow >= gpuBefore ? Double(gpuNow - gpuBefore) / 1e9 : 0
            let wakeups = now.idleWakeups >= before.idleWakeups ? Double(now.idleWakeups - before.idleWakeups) : 0
            guard joules > 0 || cpu > 0 || gpu > 0 else { continue }
            deltas.append(ProcessDelta(reading: now, joules: joules, cpu: cpu, gpu: gpu, wakeups: wakeups))
        }
        if !snapshot.coalitions.isEmpty, !previous.coalitions.isEmpty {
            return coalitionInterval(snapshot, previous: previous, deltas: deltas, pidMap: pidMap, seconds: continuous, cpuRailWatts: cpuRailWatts)
        }

        var grouped: [String: AppUsage] = [:]
        var gpuParts: [GPUPart] = []
        var gpuUsers: Set<pid_t> = []
        for delta in deltas {
            let now = delta.reading
            if delta.gpu > 0 { gpuUsers.insert(now.pid) }
            let app = resolver.identity(for: now, processes: pidMap)
            var usage = grouped[app.key] ?? AppUsage(app: app, joules: 0, cpuSeconds: 0, gpuSeconds: 0, idleWakeups: 0, members: [:])
            usage.joules += delta.joules
            usage.cpuSeconds += delta.cpu
            usage.gpuSeconds += delta.gpu
            usage.idleWakeups += delta.wakeups
            usage.members[now.name, default: 0] += delta.joules
            grouped[app.key] = usage
            if delta.gpu > 0 { gpuParts.append(GPUPart(app: app.key, member: now.name, seconds: delta.gpu)) }
        }
        estimateForeign(snapshot, previous: previous, pidMap: pidMap, into: &grouped, gpuParts: &gpuParts, gpuUsers: &gpuUsers)
        let scale = scaleToRail(&grouped, railJoules: cpuRailWatts.map { $0 * continuous })
        // A process that was on the GPU a moment ago and has exited took its GPU time with it.
        let complete = gpuActive.allSatisfy { snapshot.gpu[$0] != nil }
        gpuActive = gpuUsers
        let gpuJoules = shareOutGPU(snapshot, previous: previous, parts: gpuParts, seconds: continuous, complete: complete, into: &grouped)
        return Interval(start: previous.date, end: snapshot.date, usages: grouped.values.sorted { $0.joules > $1.joules },
                        cpuScale: scale, gpuJoules: gpuJoules)
    }

    private struct ProcessDelta { var reading: ProcessReading; var joules: Double; var cpu: Double; var gpu: Double; var wakeups: Double }

    // MARK: By coalition

    /// Name of the member entry for what an app's exited or unreadable processes used.
    public static var otherProcesses: String { String(localized: "Weitere Prozesse") }
    /// Member entry for an app's Neural Engine energy, which the kernel does not split by process.
    public static let neuralEngine = "Neural Engine"
    /// The Neural Engine draws a few watts at most; a "reading" far above that is a misread kernel layout.
    static let maxNeuralEngineWatts = 40.0

    private mutating func coalitionInterval(_ snapshot: Snapshot, previous: Snapshot, deltas: [ProcessDelta], pidMap: [pid_t: ProcessReading],
                                            seconds: Double, cpuRailWatts: Double?) -> Interval {
        var membersOf: [UInt64: [pid_t]] = [:]
        for (pid, id) in snapshot.membership { membersOf[id, default: []].append(pid) }
        coalitionApps = coalitionApps.filter { snapshot.coalitions[$0.key] != nil }
        // Ids only grow: one above everything seen before was created since, so its counters started in this interval.
        let newestBefore = previous.coalitions.keys.max() ?? 0

        var grouped: [String: AppUsage] = [:]
        var kernelGPU: [String: Double] = [:]
        var kernelKnowsGPU = true
        var neural: [String: Double] = [:]
        for (id, now) in snapshot.coalitions {
            let known = previous.coalitions[id]
            guard let before = known ?? (id > newestBefore ? CoalitionReading() : nil) else { continue }
            guard now.cpuNanos >= before.cpuNanos, now.energyNanojoules >= before.energyNanojoules, now.gpuNanos >= before.gpuNanos else { continue }
            let joules = Double(now.energyNanojoules - before.energyNanojoules) / 1e9
            let cpu = Double(now.cpuNanos - before.cpuNanos) / 1e9
            let gpu = Double(now.gpuNanos - before.gpuNanos) / 1e9
            var gpuJoules = 0.0
            if let gpuNow = now.gpuEnergyNanojoules, let gpuBefore = known == nil ? 0 : before.gpuEnergyNanojoules {
                if gpuNow >= gpuBefore { gpuJoules = Double(gpuNow - gpuBefore) / 1e9 }
            } else {
                kernelKnowsGPU = false
            }
            var aneJoules = 0.0
            if let aneNow = now.aneEnergyNanojoules, let aneBefore = known == nil ? 0 : before.aneEnergyNanojoules, aneNow >= aneBefore {
                aneJoules = Double(aneNow - aneBefore) / 1e9
            }
            guard joules > 0 || cpu > 0 || gpu > 0 || gpuJoules > 0 || aneJoules > 0 else { continue }
            guard let app = identity(of: id, members: membersOf[id] ?? [], snapshot: snapshot, pidMap: pidMap) else { continue }
            var usage = grouped[app.key] ?? AppUsage(app: app, joules: 0, cpuSeconds: 0, gpuSeconds: 0, idleWakeups: 0, members: [:])
            usage.joules += joules
            usage.cpuSeconds += cpu
            usage.gpuSeconds += gpu
            usage.idleWakeups += now.idleWakeups >= before.idleWakeups ? Double(now.idleWakeups - before.idleWakeups) : 0
            grouped[app.key] = usage
            kernelGPU[app.key, default: 0] += gpuJoules
            neural[app.key, default: 0] += aneJoules
        }

        // Which of an app's processes: the readable ones by their own counters, the exited and unreadable ones as one entry.
        var byProcess: [String: [String: Double]] = [:]
        for delta in deltas {
            guard let id = snapshot.membership[delta.reading.pid], let app = coalitionApps[id] else { continue }
            byProcess[app.key, default: [:]][delta.reading.name, default: 0] += delta.joules
        }
        for key in grouped.keys {
            let total = grouped[key]!.joules
            var members = byProcess[key] ?? [:]
            let counted = members.values.reduce(0, +)
            if counted > total, counted > 0 {
                members = members.mapValues { $0 * total / counted }
            } else if total - counted > max(0.05 * total, 0.01) {
                members[members.isEmpty ? grouped[key]!.app.name : Self.otherProcesses, default: 0] += total - counted
            }
            grouped[key]!.members = members
        }
        let scale = scaleToRail(&grouped, railJoules: cpuRailWatts.map { $0 * seconds })

        // Graphics: the kernel's bill per coalition, unless it contradicts what the chip itself counted.
        var chip: Double?
        if let now = snapshot.gpuEnergy, let before = previous.gpuEnergy, now >= before, Double(now - before) / 1e9 / seconds < 500 {
            chip = Double(now - before) / 1e9
        }
        let billed = kernelGPU.values.reduce(0, +)
        if kernelKnowsGPU, let chip {
            // Decaying totals: one interval in which a counter lags does not decide, a lasting mismatch does.
            gpuEvidence = (gpuEvidence.kernel * 0.9 + billed, gpuEvidence.chip * 0.9 + chip)
        }
        let consistent = gpuEvidence.chip < 20 || (0.6...1.4).contains(gpuEvidence.kernel / gpuEvidence.chip)
        let plausible = chip.map { billed <= $0 * 1.5 + 5 } ?? (billed / seconds < 500)
        var shares: [String: Double] = [:]
        if kernelKnowsGPU, consistent, plausible {
            // The bill gives the proportions, the chip the amount: while a load ramps up the kernel bills a little late.
            let factor = chip.map { billed > 0 ? min(2, max(0.5, $0 / billed)) : 1 } ?? 1
            shares = kernelGPU.mapValues { $0 * factor }
        } else if let chip {
            shares = gpuModel.share(joules: chip, duration: seconds, seconds: grouped.mapValues(\.gpuSeconds))
        }
        // Within an app, by the GPU time of its processes that are still there.
        var gpuTime: [String: [String: Double]] = [:]
        for (pid, now) in snapshot.gpu {
            guard let id = snapshot.membership[pid], let app = coalitionApps[id], now > previous.gpu[pid] ?? 0 else { continue }
            let name = pidMap[pid]?.name ?? snapshot.others[pid].map { Self.name(pid: pid, path: $0) } ?? app.name
            gpuTime[app.key, default: [:]][name, default: 0] += Double(now - (previous.gpu[pid] ?? 0)) / 1e9
        }
        for (key, share) in shares where share > 0 && grouped[key] != nil {
            grouped[key]!.joules += share
            grouped[key]!.gpuJoules += share
            // The coalition's GPU time is complete; what its remaining processes do not cover was used by exited ones.
            let times = gpuTime[key] ?? [:], covered = times.values.reduce(0, +)
            let whole = max(covered, grouped[key]!.gpuSeconds)
            guard whole > 0 else {
                grouped[key]!.members[Self.otherProcesses, default: 0] += share
                continue
            }
            for (name, time) in times { grouped[key]!.members[name, default: 0] += share * time / whole }
            if whole - covered > 0.05 * whole { grouped[key]!.members[Self.otherProcesses, default: 0] += share * (whole - covered) / whole }
        }
        // Neural Engine: no second counter to check against, only a bound on what is physically possible.
        if neural.values.reduce(0, +) / seconds <= Self.maxNeuralEngineWatts {
            for (key, share) in neural where share > 0 && grouped[key] != nil {
                grouped[key]!.joules += share
                grouped[key]!.aneJoules += share
                grouped[key]!.members[Self.neuralEngine, default: 0] += share
            }
        }
        var interval = Interval(start: previous.date, end: snapshot.date, usages: grouped.values.sorted { $0.joules > $1.joules },
                                cpuScale: scale, gpuJoules: chip ?? (kernelKnowsGPU ? billed : nil))
        interval.byCoalition = true
        return interval
    }

    /// The process that founded a coalition names it: the oldest one still running.
    private mutating func identity(of id: UInt64, members: [pid_t], snapshot: Snapshot, pidMap: [pid_t: ProcessReading]) -> AppIdentity? {
        if let known = coalitionApps[id] { return known }
        let app: AppIdentity
        if let founder = members.compactMap({ pidMap[$0] }).min(by: { ($0.startTime, $0.pid) < ($1.startTime, $1.pid) }) {
            app = resolver.identity(for: founder, processes: pidMap)
        } else if let pid = members.min(), let path = snapshot.others[pid] {
            let reading = ProcessReading(pid: pid, startTime: 0, path: path, name: Self.name(pid: pid, path: path), responsiblePID: pid,
                                         cpuNanos: 0, energyNanojoules: 0, idleWakeups: 0)
            app = resolver.identity(for: reading, processes: pidMap)
        } else {
            return nil
        }
        coalitionApps[id] = app
        return app
    }

    private static func name(pid: pid_t, path: String) -> String {
        if pid == 0 { return "kernel_task" }
        return path.isEmpty ? "pid \(pid)" : (path as NSString).lastPathComponent
    }

    // MARK: By process (fallback)

    private struct GPUPart { var app: String; var member: String; var seconds: Double }

    /// Processes Joule cannot read get energy = their CPU time × the joules per CPU-second
    /// the readable processes needed in the same interval.
    private mutating func estimateForeign(_ snapshot: Snapshot, previous: Snapshot, pidMap: [pid_t: ProcessReading], into grouped: inout [String: AppUsage], gpuParts: inout [GPUPart], gpuUsers: inout Set<pid_t>) {
        let measured = grouped.values.reduce((joules: 0.0, cpu: 0.0)) { ($0.joules + $1.joules, $0.cpu + $1.cpuSeconds) }
        // Too little activity gives a noisy ratio; keep the last one then.
        if measured.cpu >= 0.5 { efficiency = min(5, max(0.2, measured.joules / measured.cpu)) }
        for (pid, now) in snapshot.foreign {
            // Same pid and same executable; a decreasing counter means the pid was reused.
            guard let before = previous.foreign[pid], before.path == now.path, now.cpuNanos >= before.cpuNanos else { continue }
            let cpu = Double(now.cpuNanos - before.cpuNanos) / 1e9
            let gpuNow = snapshot.gpu[pid] ?? 0, gpuBefore = previous.gpu[pid] ?? 0
            let gpu = gpuNow >= gpuBefore ? Double(gpuNow - gpuBefore) / 1e9 : 0
            guard cpu > 0 || gpu > 0 else { continue }
            let joules = cpu * efficiency
            let reading = ProcessReading(pid: pid, startTime: 0, path: now.path, name: now.name, responsiblePID: pid,
                                         cpuNanos: now.cpuNanos, energyNanojoules: 0, idleWakeups: 0)
            let app = resolver.identity(for: reading, processes: pidMap)
            var usage = grouped[app.key] ?? AppUsage(app: app, joules: 0, cpuSeconds: 0, gpuSeconds: 0, idleWakeups: 0, members: [:])
            usage.joules += joules
            usage.estimatedJoules += joules
            usage.cpuSeconds += cpu
            usage.gpuSeconds += gpu
            usage.members[now.name, default: 0] += joules
            grouped[app.key] = usage
            if gpu > 0 {
                gpuParts.append(GPUPart(app: app.key, member: now.name, seconds: gpu))
                gpuUsers.insert(pid)
            }
        }
    }

    /// Brings the sum of the process counters up to what the processor rail measured.
    private func scaleToRail(_ grouped: inout [String: AppUsage], railJoules: Double?) -> Double {
        let counted = grouped.values.reduce(0) { $0 + $1.joules }
        guard let railJoules, railJoules > 0, counted > 0 else { return 1 }
        let scale = min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, railJoules / counted))
        guard scale != 1 else { return 1 }
        for key in grouped.keys {
            grouped[key]!.joules *= scale
            grouped[key]!.estimatedJoules *= scale
            for member in grouped[key]!.members.keys { grouped[key]!.members[member]! *= scale }
        }
        return scale
    }

    /// Splits the GPU's measured energy between the apps, and within an app between its processes by GPU time.
    private func shareOutGPU(_ snapshot: Snapshot, previous: Snapshot, parts: [GPUPart], seconds: Double, complete: Bool, into grouped: inout [String: AppUsage]) -> Double? {
        guard let now = snapshot.gpuEnergy, let before = previous.gpuEnergy, now >= before else { return nil }
        let joules = Double(now - before) / 1e9
        // A counter reset or a unit mix-up would show as an absurd power.
        guard joules / seconds < 500 else { return nil }
        var perApp: [String: Double] = [:]
        for part in parts { perApp[part.app, default: 0] += part.seconds }
        let shares = gpuModel.share(joules: joules, duration: seconds, seconds: perApp, complete: complete)
        for part in parts {
            guard let appShare = shares[part.app], let appSeconds = perApp[part.app], appSeconds > 0 else { continue }
            let share = appShare * part.seconds / appSeconds
            grouped[part.app]?.joules += share
            grouped[part.app]?.gpuJoules += share
            grouped[part.app]?.members[part.member, default: 0] += share
        }
        return joules
    }
}

/// Decides which app gets how much of the GPU's energy.
///
/// macOS reports GPU energy only for the whole chip, and per process only GPU *time*. Time alone
/// misleads: a second of compositing a window costs a fraction of a second of running a language
/// model, and a light app's time stretches while a heavy one keeps the chip busy. So the model
/// learns, per app, the joules one second of its GPU time has been costing – from every interval,
/// by nudging the estimates towards the energy actually measured – and shares by time × that cost.
public final class GPUModel: @unchecked Sendable {
    /// Joules per second of GPU time.
    static let costRange = 0.3...300.0
    /// Idle draw of the chip in watts, which no app causes.
    static let floorRange = 0.0...0.5
    /// How far one interval moves the estimates towards what it measured.
    static let rate = 0.5

    private let lock = NSLock()
    private var cost: [String: Double] = [:]
    private var floor = 0.15

    public init() {}

    /// Splits `joules`, used by the GPU over `duration` seconds, between apps given their GPU seconds.
    /// The shares add up to the energy above the chip's idle draw.
    ///
    /// - Parameter complete: false if a process that used the GPU has exited in the interval. Its
    ///   share has no owner left, so nothing is learned and no app gets much more than it usually costs.
    public func share(joules: Double, duration: Double, seconds: [String: Double], complete: Bool = true) -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        let seconds = seconds.filter { $0.value > 0 }
        let total = seconds.values.reduce(0, +)
        guard duration > 0 else { return [:] }
        // Nearly nobody used the GPU: what it drew anyway is its idle floor.
        if complete, total < duration * 0.02 {
            floor = Self.clamp(floor + Self.rate * (joules / duration - floor), Self.floorRange)
        }
        // Zero is information too: apps that hold GPU time while the chip idles are cheap ones.
        let active = max(0, joules - floor * duration)
        guard total > 0 else { return [:] }
        guard complete else {
            let average = Self.clamp(active / total, Self.costRange)
            let usual = seconds.reduce(into: [String: Double]()) { $0[$1.key] = (cost[$1.key] ?? average) * $1.value }
            let sum = usual.values.reduce(0, +)
            return sum > 0 && active > 0 ? usual.mapValues { min(active * $0 / sum, $0 * 1.5) } : [:]
        }

        // An app seen for the first time: if it accounts for a real part of the GPU time, it explains
        // what the known apps do not; a sliver of time tells nothing, so it starts at the average.
        let fresh = seconds.filter { cost[$0.key] == nil }
        if !fresh.isEmpty {
            let freshSeconds = fresh.values.reduce(0, +)
            let explained = seconds.reduce(0.0) { $0 + (cost[$1.key] ?? 0) * $1.value }
            let start = freshSeconds >= total * 0.1 ? (active - explained) / freshSeconds : active / total
            for key in fresh.keys { cost[key] = Self.clamp(start, Self.costRange) }
        }

        // Normalised least-mean-squares step towards the measured energy.
        let predicted = seconds.reduce(0.0) { $0 + cost[$1.key]! * $1.value }
        let norm = seconds.values.reduce(0) { $0 + $1 * $1 }
        if norm > 0 {
            let step = Self.rate * (active - predicted) / norm
            for (key, value) in seconds { cost[key] = Self.clamp(cost[key]! + step * value, Self.costRange) }
        }
        // Bound the memory if apps come and go for weeks.
        if cost.count > 2000 { cost = cost.filter { seconds[$0.key] != nil } }

        let weights = seconds.reduce(into: [String: Double]()) { $0[$1.key] = cost[$1.key]! * $1.value }
        let sum = weights.values.reduce(0, +)
        return sum > 0 && active > 0 ? weights.mapValues { active * $0 / sum } : [:]
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value))
    }
}

/// Maps a process to the app it belongs to.
public final class AppResolver: @unchecked Sendable {
    private var cache: [String: AppIdentity] = [:]
    private let lock = NSLock()
    private let bundleName: (String) -> String?

    public init(bundleName: @escaping (String) -> String? = AppResolver.displayName) {
        self.bundleName = bundleName
    }

    static let systemPrefixes = ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/", "/private/var/db/", "/Library/Developer/CommandLineTools/"]

    public func identity(for process: ProcessReading, processes: [pid_t: ProcessReading]) -> AppIdentity {
        // 1. Inside an app bundle: the outermost bundle wins (helpers live in nested .app folders).
        if let bundle = Self.outermostBundle(process.path) { return app(bundle) }
        // 2. Working on behalf of an app (WebKit content processes, node spawned by an app …).
        if process.responsiblePID > 0, process.responsiblePID != process.pid,
           let owner = processes[process.responsiblePID], let bundle = Self.outermostBundle(owner.path) {
            return app(bundle)
        }
        // 3. Everything else stands on its own.
        let isSystem = process.path.isEmpty || Self.systemPrefixes.contains { process.path.hasPrefix($0) }
        let category: AppCategory = isSystem ? .system : .tool
        return AppIdentity(key: "\(category.rawValue):\(process.name)", name: process.name, bundlePath: nil, category: category)
    }

    public static func outermostBundle(_ path: String) -> String? {
        guard let range = path.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(path[..<path.index(range.upperBound, offsetBy: -1)])
    }

    private func app(_ bundle: String) -> AppIdentity {
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[bundle] { return cached }
        let name = bundleName(bundle) ?? ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
        // Mail, Music & Co. live in /System/Applications and are regular apps; frameworks' helper bundles are not.
        let isSystem = bundle.hasPrefix("/System/Library/") && !bundle.hasSuffix("/Finder.app")
        let identity = AppIdentity(key: "app:\(bundle)", name: name, bundlePath: bundle, category: isSystem ? .system : .app)
        cache[bundle] = identity
        return identity
    }

    public static func displayName(_ bundlePath: String) -> String? {
        guard let bundle = Bundle(path: bundlePath) else { return nil }
        return (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
    }
}
