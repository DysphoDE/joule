import Darwin
import Foundation
import IOKit

/// Power on the Mac's supply rails right now, in watts. A value is nil where this Mac has no such sensor.
public struct RailReading: Sendable, Equatable {
    public var date: Date
    /// Everything the Mac draws, whatever the source (`PSTR`). Trails changes by two to three seconds.
    public var system: Double?
    /// What leaves the battery (`PPBR`), without delay; only meaningful while discharging.
    public var battery: Double?
    /// Processor cores (`PPMC`).
    public var cpu: Double?
    /// Display backlight (`PDBR`).
    public var display: Double?

    public init(date: Date, system: Double? = nil, battery: Double? = nil, cpu: Double? = nil, display: Double? = nil) {
        self.date = date
        self.system = system
        self.battery = battery
        self.cpu = cpu
        self.display = display
    }

    /// On battery the battery rail is the whole Mac, and it reacts at once; on the adapter only `PSTR` knows.
    public func total(onBattery: Bool) -> Double? {
        if onBattery, let battery, battery > 0.5 { return battery }
        return system
    }

    /// The reading with `system` replaced by the best total for the power source.
    public func resolved(onBattery: Bool) -> RailReading {
        var copy = self
        copy.system = total(onBattery: onBattery)
        return copy
    }
}

/// Time-weighted mean of rail readings over an interval.
public struct RailAverage: Sendable, Equatable {
    public var system: Double?
    public var cpu: Double?
    public var display: Double?

    public init(system: Double? = nil, cpu: Double? = nil, display: Double? = nil) {
        self.system = system
        self.cpu = cpu
        self.display = display
    }

    /// Each reading stands for the time since the one before it, at most `maxGap` seconds
    /// (a longer gap means the sampler paused, not that the value held).
    public static func of(_ readings: [RailReading], from start: Date, maxGap: Double) -> RailAverage {
        func mean(_ value: KeyPath<RailReading, Double?>) -> Double? {
            var previous = start, energy = 0.0, seconds = 0.0
            for reading in readings {
                let dt = min(maxGap, max(0, reading.date.timeIntervalSince(previous)))
                previous = reading.date
                guard let watts = reading[keyPath: value] else { continue }
                energy += watts * dt
                seconds += dt
            }
            if seconds > 0 { return energy / seconds }
            // All readings at the start instant: plain mean.
            let values = readings.compactMap { $0[keyPath: value] }
            return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        return RailAverage(system: mean(\.system), cpu: mean(\.cpu), display: mean(\.display))
    }
}

/// Reads power sensors from the System Management Controller. Works without privileges.
///
/// The keys are undocumented and differ between Mac models; a key that is missing or not a
/// float simply yields nil, and Joule falls back to the battery gauge.
public final class SMCProbe: @unchecked Sendable {
    public static let shared = SMCProbe()

    private struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var attributes: UInt8 = 0
    }

    /// Mirrors the kernel's `SMCParamStruct` (80 bytes).
    private struct Param {
        var key: UInt32 = 0
        var version: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var limits: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var info = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var command: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }

    private static let readKey: UInt8 = 5
    private static let readInfo: UInt8 = 9
    private static let floatType = fourCC("flt ")

    private let lock = NSLock()
    private var connection: io_connect_t = 0
    /// Size of each float key; nil for keys this Mac does not have.
    private var known: [UInt32: UInt32?] = [:]

    private init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        if IOServiceOpen(service, mach_task_self_, 0, &connection) != KERN_SUCCESS { connection = 0 }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    public var isAvailable: Bool { connection != 0 }

    public func read(now: Date = Date()) -> RailReading? {
        lock.lock(); defer { lock.unlock() }
        guard connection != 0 else { return nil }
        let reading = RailReading(date: now, system: watts("PSTR"), battery: watts("PPBR"), cpu: watts("PPMC"), display: watts("PDBR"))
        return reading.system == nil && reading.cpu == nil && reading.display == nil ? nil : reading
    }

    /// A plausible power value, or nil.
    private func watts(_ key: String) -> Double? {
        guard let value = float(Self.fourCC(key)), value.isFinite, value >= 0, value < 1000 else { return nil }
        return Double(value)
    }

    private func float(_ key: UInt32) -> Float? {
        if known[key] == nil {
            var input = Param()
            input.key = key
            input.command = Self.readInfo
            if let output = call(&input), output.info.dataType == Self.floatType, output.info.dataSize == 4 {
                known[key] = .some(output.info.dataSize)
            } else {
                known[key] = .some(nil)
            }
        }
        guard let size = known[key] ?? nil else { return nil }
        var input = Param()
        input.key = key
        input.info.dataSize = size
        input.command = Self.readKey
        guard let output = call(&input) else { return nil }
        return withUnsafeBytes(of: output.bytes) { $0.loadUnaligned(as: Float.self) }
    }

    private func call(_ input: inout Param) -> Param? {
        var output = Param()
        var size = MemoryLayout<Param>.stride
        let status = IOConnectCallStructMethod(connection, 2, &input, MemoryLayout<Param>.stride, &output, &size)
        return status == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    static func fourCC(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// Energy the graphics chip has used since boot, from the GPU driver's IOReport channel.
///
/// `libIOReport` is a private system library; it is loaded at run time so a Mac without it
/// (or without the channel) only loses the GPU attribution.
public final class GPUEnergyProbe: @unchecked Sendable {
    public static let shared = GPUEnergyProbe()

    private typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
    private typealias Sample = @convention(c) (AnyObject, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias IntegerValue = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias Label = @convention(c) (CFDictionary) -> Unmanaged<CFString>?

    private let lock = NSLock()
    private var subscription: AnyObject?
    private var channels: CFMutableDictionary?
    private var sample: Sample?
    private var integerValue: IntegerValue?
    private var channelName: Label?
    private var unitLabel: Label?

    private init() {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        func symbol<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let copy = symbol("IOReportCopyChannelsInGroup", CopyChannels.self),
              let subscribe = symbol("IOReportCreateSubscription", Subscribe.self),
              let sample = symbol("IOReportCreateSamples", Sample.self),
              let integerValue = symbol("IOReportSimpleGetIntegerValue", IntegerValue.self),
              let channelName = symbol("IOReportChannelGetChannelName", Label.self),
              let unitLabel = symbol("IOReportChannelGetUnitLabel", Label.self),
              let all = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return }
        // Subscribe to the one channel needed, not the few hundred in the group.
        let wanted = all as NSMutableDictionary
        guard let list = wanted["IOReportChannels"] as? [CFDictionary] else { return }
        let gpu = list.filter { (channelName($0)?.takeUnretainedValue() as String?) == Self.channel }
        guard !gpu.isEmpty else { return }
        wanted["IOReportChannels"] = gpu
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, wanted as CFMutableDictionary, &subscribed, 0, nil)?.takeRetainedValue() else { return }
        self.subscription = subscription
        self.channels = subscribed?.takeRetainedValue()
        self.sample = sample
        self.integerValue = integerValue
        self.channelName = channelName
        self.unitLabel = unitLabel
    }

    static let channel = "GPU Energy"

    public var isAvailable: Bool { subscription != nil }

    /// Cumulative GPU energy in nanojoules, nil if this Mac does not report it.
    public func nanojoules() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard let subscription, let sample, let integerValue, let channelName, let unitLabel,
              let samples = sample(subscription, channels, nil)?.takeRetainedValue() as? [String: Any],
              let list = samples["IOReportChannels"] as? [CFDictionary] else { return nil }
        for item in list where (channelName(item)?.takeUnretainedValue() as String?) == Self.channel {
            let value = integerValue(item, 0)
            guard value >= 0 else { return nil }
            let unit = (unitLabel(item)?.takeUnretainedValue() as String?) ?? ""
            return Self.nanojoules(UInt64(value), unit: unit)
        }
        return nil
    }

    /// The driver reports nJ on current chips; older ones used µJ or mJ.
    static func nanojoules(_ value: UInt64, unit: String) -> UInt64? {
        switch unit.trimmingCharacters(in: .whitespaces) {
        case "nJ": value
        case "uJ", "µJ": value &* 1_000
        case "mJ": value &* 1_000_000
        default: nil
        }
    }
}

/// What the kernel has counted for one resource coalition since it was created.
///
/// A coalition is the kernel's own grouping of an app with its helpers, XPC services and child
/// processes, or of one launchd daemon. Its counters include processes that have already exited
/// and are readable for every coalition, whoever owns it.
public struct CoalitionReading: Sendable, Equatable {
    public var cpuNanos: UInt64
    public var gpuNanos: UInt64
    /// Processor energy, from the same model as the per-process counter.
    public var energyNanojoules: UInt64
    /// Graphics energy the kernel billed to this coalition; nil where the kernel's layout is not recognised.
    public var gpuEnergyNanojoules: UInt64?
    /// Neural Engine energy billed to this coalition; nil like the graphics energy.
    public var aneEnergyNanojoules: UInt64?
    public var idleWakeups: UInt64

    public init(cpuNanos: UInt64 = 0, gpuNanos: UInt64 = 0, energyNanojoules: UInt64 = 0, gpuEnergyNanojoules: UInt64? = nil,
                aneEnergyNanojoules: UInt64? = nil, idleWakeups: UInt64 = 0) {
        self.cpuNanos = cpuNanos
        self.gpuNanos = gpuNanos
        self.energyNanojoules = energyNanojoules
        self.gpuEnergyNanojoules = gpuEnergyNanojoules
        self.aneEnergyNanojoules = aneEnergyNanojoules
        self.idleWakeups = idleWakeups
    }
}

/// Reads `coalition_resource_usage` through the wrappers in libsystem_kernel. Private interface,
/// no privileges needed; where it is missing Joule falls back to per-process counters.
public enum CoalitionProbe {
    private typealias Usage = @convention(c) (UInt64, UnsafeMutableRawPointer, Int) -> Int32
    private static let usage: Usage? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "coalition_info_resource_usage").map { unsafeBitCast($0, to: Usage.self) }
    /// `PROC_PIDCOALITIONINFO`; the struct is two coalition ids (resource, jetsam) and three reserved words.
    private static let coalitionInfoFlavor: Int32 = 20
    /// More than any kernel's struct so far (about 50 words); the kernel fills what it knows.
    private static let words = 128

    public static let isAvailable: Bool = {
        guard usage != nil, let own = id(of: getpid()) else { return false }
        return read(own) != nil
    }()

    /// The resource coalition a process belongs to.
    public static func id(of pid: pid_t) -> UInt64? {
        var info = [UInt64](repeating: 0, count: 5)
        let size = Int32(info.count * MemoryLayout<UInt64>.size)
        return proc_pidinfo(pid, coalitionInfoFlavor, 0, &info, size) == size ? info[0] : nil
    }

    public static func read(_ id: UInt64) -> CoalitionReading? {
        guard let usage else { return nil }
        var fields = [UInt64](repeating: 0, count: words)
        let status = fields.withUnsafeMutableBytes { usage(id, $0.baseAddress!, $0.count) }
        return status == 0 ? parse(fields) : nil
    }

    /// The first fields have kept their place since the struct appeared. Later kernels inserted and
    /// appended fields, so the graphics energy is found relative to a landmark: the length of the
    /// per-QoS CPU time array, always 7, which the struct stores right before that array.
    static func parse(_ fields: [UInt64]) -> CoalitionReading? {
        guard fields.count > 11 else { return nil }
        var reading = CoalitionReading(cpuNanos: ProcessProbe.machToNanos(fields[3]), gpuNanos: fields[8], energyNanojoules: fields[11], idleWakeups: fields[5])
        if let marker = (20...26).first(where: { $0 < fields.count && fields[$0] == qosClasses }), marker + gpuEnergyOffset < fields.count {
            reading.gpuEnergyNanojoules = fields[marker + gpuEnergyOffset]
            reading.aneEnergyNanojoules = fields[marker + aneEnergyOffset]
        }
        return reading
    }

    static let qosClasses: UInt64 = 7
    /// After the landmark: 7 QoS times, instructions, cycles, 2 write counters, P-core instructions and cycles,
    /// conclave memory, neural engine time and energy, memory footprint – then `gpu_energy_nj`.
    static let gpuEnergyOffset = 18
    static let aneEnergyOffset = 16
}
