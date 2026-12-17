import Foundation
import IOKit

/// CPU, GPU and Neural Engine activity for the menu bar popover.
///
/// An instance owns its IOReport subscriptions and SMC connection, so sampling it never disturbs the
/// since-last-call deltas behind `CPU.frequency()` / `GPU.frequency()` that the display's update loop reads.
public final class ChipActivity {
    public struct Core: Identifiable {
        public enum Kind { case efficiency, performance }
        /// IOReport channel name, e.g. "PCPU130" (P cluster 1, core 3).
        public let id: String
        public let kind: Kind
        public let cluster: Int
        public let index: Int
        /// Share of the interval the core was running (not idle, not powered down), 0...1.
        public let active: Double
        /// Share of the interval its cluster was powered down, 0...1.
        public let poweredDown: Double
        /// Residency-weighted frequency while running (MHz); nil if it never ran.
        public let mhz: Double?
    }

    public struct Cluster: Identifiable {
        /// "E", "P0", "P1"...
        public let id: String
        public let cores: [Core]
        public var active: Double { cores.map(\.active).reduce(0, +) / Double(max(cores.count, 1)) }
        public var poweredDown: Bool { cores.allSatisfy { $0.poweredDown > 0.5 } }
        /// Average frequency of its running cores, weighted by how long each ran (MHz).
        public var mhz: Double? {
            let running = cores.compactMap { c in c.mhz.map { (mhz: $0, weight: c.active) } }
            let weight = running.map(\.weight).reduce(0, +)
            return weight > 0 ? running.map { $0.mhz * $0.weight }.reduce(0, +) / weight : nil
        }
    }

    public struct GPUActivity {
        public let cores: Int?
        /// Device utilization (%).
        public let load: Double
        /// Renderer (fragment / pixel work) and tiler (geometry work) utilization (%).
        public let rendererLoad: Double, tilerLoad: Double
        /// One reading per GPU temperature sensor, in SMC key order; nil while a sensor is parked.
        /// Sensors are spread over the GPU but Apple doesn't document which cores each one sits next to.
        public let sensors: [(key: String, celsius: Double?)]
        /// Average active frequency (MHz); 0 if the GPU was off throughout.
        public let mhz: Double
        public let temperature: Double
    }

    public struct Snapshot {
        public let clusters: [Cluster]
        public let performanceTemperature: Double
        public let efficiencyTemperature: Double
        public let gpu: GPUActivity
        public let ane: NeuralEngine.Reading?
    }

    private let cpuSampler = IOReport.Sampler(group: "CPU Stats", subgroup: "CPU Core Performance States")
    private let gpuSampler = IOReport.Sampler(group: "GPU Stats", subgroup: "GPU Performance States")
    private lazy var ane = NeuralEngine()
    private let smc = SMC()
    private lazy var pKeys = smc?.temperatureSensors(prefix: "Tp") ?? []
    private lazy var eKeys = smc?.temperatureSensors(prefix: "Te") ?? []
    private lazy var gKeys = smc?.temperatureSensors(prefix: "Tg") ?? []
    private lazy var gSensorKeys = Self.distinctSensors(gKeys)

    private static let idleStates: Set<String> = ["IDLE", "DOWN", "OFF"]

    public init() {}

    /// Number of GPU cores, from the GPU driver's registry entry.
    public static let gpuCoreCount: Int? = {
        guard let service = IORegistry.service("IOAccelerator") else { return nil }
        defer { IOObjectRelease(service) }
        return (IORegistry.property(service, "gpu-core-count") as? NSNumber)?.intValue
    }()

    /// CPU cores only, by cluster (E first, then P0, P1...), since the previous `cores()` or `sample()` call.
    /// Cheaper than `sample()`: no GPU or SMC reads. Use one instance per caller, since both advance the same interval.
    public func cores() -> [Cluster] {
        let cores = (cpuSampler?.sample() ?? []).compactMap(Self.core)
        return Dictionary(grouping: cores) { $0.kind == .efficiency ? "E" : "P\($0.cluster)" }
            .map { Cluster(id: $0.key, cores: $0.value.sorted { $0.index < $1.index }) }
            .sorted { ($0.id == "E" ? "" : $0.id) < ($1.id == "E" ? "" : $1.id) }
    }

    /// Activity since the previous call (since `init` for the first one).
    public func sample() -> Snapshot {
        let clusters = cores()

        var perf: [String: Any] = [:]
        if let service = IORegistry.service("IOAccelerator") {
            defer { IOObjectRelease(service) }
            perf = IORegistry.property(service, "PerformanceStatistics") as? [String: Any] ?? [:]
        }
        func percent(_ key: String) -> Double { (perf[key] as? NSNumber)?.doubleValue ?? .nan }
        var gpuMHz = Double.nan
        if let table = PMGR.tables["GPU"], let ph = gpuSampler?.sample().first(where: { $0.name == "GPUPH" }) {
            gpuMHz = PMGR.averageMHz(ph, table: table) ?? 0
        }
        return Snapshot(clusters: clusters,
                        performanceTemperature: smc?.average(pKeys) ?? .nan,
                        efficiencyTemperature: smc?.average(eKeys) ?? .nan,
                        gpu: GPUActivity(cores: Self.gpuCoreCount, load: percent("Device Utilization %"),
                                         rendererLoad: percent("Renderer Utilization %"),
                                         tilerLoad: percent("Tiler Utilization %"),
                                         sensors: gSensorKeys.map { (key: $0, celsius: smc?.temperature($0)) },
                                         mhz: gpuMHz, temperature: smc?.average(gKeys) ?? .nan),
                        ane: ane.sample())
    }

    /// The SMC lists each GPU sensor twice, under a key and the next one in 0-9A-Za-z order (Tg04/Tg05, Tg3Z/Tg3a):
    /// the second reads the same or a constant offset higher (a derived hotspot value). Keeps the first of each pair;
    /// keys without a partner are kept as they are.
    static func distinctSensors(_ keys: [String]) -> [String] {
        let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        func next(_ key: String) -> String? {
            guard let last = key.last, let i = digits.firstIndex(of: last), i + 1 < digits.count else { return nil }
            return String(key.dropLast()) + String(digits[i + 1])
        }
        var result: [String] = [], i = 0
        while i < keys.count {
            result.append(keys[i])
            i += (i + 1 < keys.count && keys[i + 1] == next(keys[i])) ? 2 : 1
        }
        return result
    }

    /// Parses "ECPU030" / "PCPU150": kind, cluster digit, core digit; residency shares; frequency.
    private static func core(_ channel: IOReport.Channel) -> Core? {
        let name = Array(channel.name)
        guard name.count == 7, name[1...3] == ["C", "P", "U"], let cluster = name[4].wholeNumberValue,
              let index = name[5].wholeNumberValue else { return nil }
        let kind: Core.Kind
        switch name[0] {
        case "E": kind = .efficiency
        case "P": kind = .performance
        default: return nil
        }
        let total = channel.states.map(\.residency).reduce(0, +)
        guard total > 0 else { return nil }
        let running = channel.states.filter { !idleStates.contains($0.name) }.map(\.residency).reduce(0, +)
        let down = channel.states.first { $0.name == "DOWN" }?.residency ?? 0
        let table = PMGR.tables[kind == .efficiency ? "E" : "P"]
        return Core(id: channel.name, kind: kind, cluster: cluster, index: index,
                    active: Double(running) / Double(total), poweredDown: Double(down) / Double(total),
                    mhz: table.flatMap { PMGR.averageMHz(channel, table: $0) })
    }
}
