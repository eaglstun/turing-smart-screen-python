import XCTest
@testable import TuringSensors

final class NeuralEngineTests: XCTestCase {
    private let cpu = IOReport.Counter(name: "CPU Energy", unit: "mJ", delta: 200)
    private let idle = IOReport.Counter(name: "ANE", unit: "mJ", delta: 0)

    func testEnergyAcrossDiesUsesActualElapsedTime() throws {
        let counters = [
            cpu,
            .init(name: "ANE0_0", unit: "mJ", delta: 750),
            .init(name: "ANE0_1", unit: "uJ", delta: 250_000)
        ]
        XCTAssertEqual(try XCTUnwrap(NeuralEngine.watts(counters, seconds: 2)), 0.5, accuracy: 1e-9)
        let nano = IOReport.Counter(name: "ANE0", unit: "nJ", delta: 500_000)
        XCTAssertEqual(try XCTUnwrap(NeuralEngine.watts([cpu, nano], seconds: 0.5)), 0.001, accuracy: 1e-9)
    }

    func testIdleIsDistinctFromMissingOrStalledCounters() {
        XCTAssertEqual(NeuralEngine.watts([cpu, idle], seconds: 1), 0)
        XCTAssertNil(NeuralEngine.watts([cpu], seconds: 1))
        XCTAssertNil(NeuralEngine.watts([idle, .init(name: "CPU Energy", unit: "mJ", delta: 0)], seconds: 1))
        XCTAssertNil(NeuralEngine.watts([cpu, idle], seconds: 0))
        XCTAssertNil(NeuralEngine.watts([cpu, .init(name: "ANE", unit: "mJ", delta: -1)], seconds: 1))
        XCTAssertNil(NeuralEngine.watts([cpu, .init(name: "ANE", unit: "events", delta: 60)], seconds: 1))
    }

    func testInterruptRateExcludesOtherHandlersAndCounterResets() {
        let name = "First Level Interrupt Handler Count"
        let burst = IOReport.Counter(name: name, unit: "", delta: 12)
        let other = IOReport.Counter(name: "Second Level Interrupt Handler Count", unit: "", delta: 100)
        XCTAssertEqual(NeuralEngine.interruptRate([other, burst], seconds: 0.5), 24)
        XCTAssertNil(NeuralEngine.interruptRate([other], seconds: 1))
        XCTAssertNil(NeuralEngine.interruptRate([burst], seconds: 0))
        XCTAssertNil(NeuralEngine.interruptRate([.init(name: name, unit: "", delta: -1)], seconds: 1))
    }
}
