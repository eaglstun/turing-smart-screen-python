import Foundation
import IOKit

/// One interval per consumer. The popover and LCD must never advance each other's counters.
public final class NeuralEngine {
    public struct Reading {
        public let cores: Int?
        /// Instantaneous driver power state. A powered engine can still be idle.
        public let powered: Bool?
        /// Estimated average power over the interval.
        public let watts: Double?
        /// Hardware interrupts, including bursts that may have ended before the power-state read.
        public let interruptsPerSecond: Double?
    }

    private static let interrupt = "First Level Interrupt Handler Count"
    private let interrupts = IOReport.Sampler(group: "Interrupt Statistics (by index)", subgroup: "ane0 0") {
        $0 == NeuralEngine.interrupt
    }
    private let energy = IOReport.Sampler(group: "Energy Model") {
        $0.hasPrefix("ANE") || $0.hasSuffix("CPU Energy")
    }

    private var energyStalled = false
    private static let driver = IORegistry.service("H11ANEIn")
    private static let cores: Int? = {
        guard let driver, let properties = IORegistry.property(driver, "DeviceProperties") as? [String: Any],
              let count = properties["ANEDevicePropertyNumANECores"] as? Int, count > 0 else { return nil }
        return count
    }()

    public init() {}

    public func sample() -> Reading? {
        var powered: Bool?
        if let driver = Self.driver,
           let power = IORegistry.property(driver, "IOPowerManagement") as? [String: Any],
           let state = power["CurrentPowerState"] as? Int, state >= 0 {
            powered = state > 0
        }
        let power = energy?.counters().flatMap { Self.watts($0.values, seconds: $0.seconds) }
        // The first good delta after a freeze can contain all the missed intervals.
        let watts = energyStalled ? nil : power
        energyStalled = power == nil
        let rate = interrupts?.counters().flatMap { Self.interruptRate($0.values, seconds: $0.seconds) }
        guard powered != nil || watts != nil || rate != nil else { return nil }
        return Reading(cores: Self.cores, powered: powered, watts: watts, interruptsPerSecond: rate)
    }

    static func interruptRate(_ counters: [IOReport.Counter], seconds: Double) -> Double? {
        guard seconds.isFinite, seconds > 0,
              let count = counters.first(where: { $0.name == interrupt })?.delta, count >= 0 else { return nil }
        return Double(count) / seconds
    }

    static func watts(_ counters: [IOReport.Counter], seconds: Double) -> Double? {
        // Some macOS versions expose but freeze Energy Model counters. A running CPU should
        // consume energy every interval. Drop a frozen interval instead of reporting idle ANE.
        guard seconds.isFinite, seconds > 0,
              counters.contains(where: { $0.name.hasSuffix("CPU Energy") && $0.delta > 0 }) else { return nil }
        let ane = counters.filter { $0.name.hasPrefix("ANE") }
        guard !ane.isEmpty else { return nil }
        var joules = 0.0
        for counter in ane {
            guard counter.delta >= 0 else { return nil }
            let scale: Double
            switch counter.unit {
            case "J": scale = 1
            case "mJ": scale = 1e-3
            case "uJ", "µJ": scale = 1e-6
            case "nJ": scale = 1e-9
            default: return nil
            }
            joules += Double(counter.delta) * scale
        }
        return joules / seconds
    }
}
