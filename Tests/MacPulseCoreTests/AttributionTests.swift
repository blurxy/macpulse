import Foundation
import XCTest
@testable import MacPulseCore

final class AttributionTests: XCTestCase {
    private let cpu = ProcessActivity(pid: 1, name: "compiler", value: 410)
    private let gpu = ProcessActivity(pid: 2, name: "python", value: 75)

    func testTemperatureConversion() {
        XCTAssertEqual(TemperatureUnit.fahrenheit.value(-40), -40)
        XCTAssertEqual(TemperatureUnit.fahrenheit.value(85), 185)
        XCTAssertEqual(TemperatureUnit.fahrenheit.display(85), "185°F")
        XCTAssertEqual(TemperatureUnit.celsius.display(nil), "—")
    }

    func testPowerSplitCombinesCPUAndGPUByPIDAndPreservesTotal() {
        let energy = [ProcessActivity(pid: 1, name: "compiler", value: 7),
                      ProcessActivity(pid: 2, name: "python", value: 2)]
        let leaders = ProcessLeaders(windowSeconds: 2, cpu: [cpu], gpu: [gpu], energy: energy, energyUnavailable: 1)
        let shares = Attribution.watts(total: 40, gpuWatts: 16, leaders: leaders, names: [2: "Small model"])
        XCTAssertEqual(shares.map(\.label), ["Small model", "compiler", "Everything else"])
        XCTAssertEqual(shares.map(\.watts), [14, 7, 19])
        let saturated = Attribution.watts(total: 3, gpuWatts: 16, leaders: leaders)
        XCTAssertEqual(saturated.reduce(0) { $0 + $1.watts }, 3, accuracy: 0.001)
        XCTAssertTrue(saturated.allSatisfy { $0.watts >= 0 })
        XCTAssertEqual(Attribution.watts(total: 5, gpuWatts: nil, leaders: nil).first?.watts, 5)
        XCTAssertTrue(Attribution.watts(total: 0, gpuWatts: nil, leaders: nil).isEmpty)
    }

    func testCauseUsesModelAliasAndAvoidsAttributingAnIdleGPU() {
        let leaders = ProcessLeaders(windowSeconds: 2, cpu: [cpu], gpu: [gpu], energy: [], energyUnavailable: 0)
        let combined = Attribution.cause(hot: true, hasReading: true, leaders: leaders,
                                         names: [2: "Small model"], gpuBusy: true, past: true)
        XCTAssertTrue(combined.hasPrefix("Small model led GPU activity while compiler used"))
        XCTAssertFalse(Attribution.cause(hot: true, hasReading: true, leaders: leaders,
                                         names: [2: "Small model"]).contains("Small model"))
        XCTAssertEqual(Attribution.cause(hot: false, hasReading: true, leaders: leaders), "Below the heat triggers.")
    }

    func testMinimumDurationResetsAfterDipOrGapAndThermalCanBypassIt() {
        var config = Configuration()
        config.minimumHeatSeconds = 30
        var tracker = HeatTracker(config: config)
        let start = Date(timeIntervalSince1970: 1000)
        let hot = HeatValues(cpuC: 87, gpuC: nil, powerW: 51, thermal: .nominal)
        let cool = HeatValues(cpuC: 67, gpuC: nil, powerW: 14, thermal: .nominal)
        XCTAssertNil(tracker.observe(hot, at: start, maximumGap: 10))
        XCTAssertNil(tracker.observe(hot, at: start + 6, maximumGap: 10))
        XCTAssertNil(tracker.observe(cool, at: start + 8, maximumGap: 10))
        XCTAssertNil(tracker.observe(hot, at: start + 12, maximumGap: 10))
        for offset in [40.0, 50, 60] {
            XCTAssertNil(tracker.observe(hot, at: start + offset, maximumGap: 10))
        }
        guard case .started(let event) = tracker.observe(hot, at: start + 70, maximumGap: 10) else {
            return XCTFail("Sustained heat did not start an event")
        }
        XCTAssertEqual(event.start, start + 40)
        XCTAssertEqual(event.end, start + 70)

        let serious = HeatValues(cpuC: nil, gpuC: nil, powerW: nil, thermal: .serious)
        tracker = HeatTracker(config: config)
        guard case .started = tracker.observe(serious, at: start) else { return XCTFail("Thermal override did not trigger") }
        config.watchThermal = false
        tracker = HeatTracker(config: config)
        XCTAssertNil(tracker.observe(serious, at: start))
    }

    func testRuntimeDetection() {
        XCTAssertEqual(ModelRuntime.detect(process: "python", arguments: ["python", "-m", "mlx_lm.server"]), .mlxLM)
        XCTAssertEqual(ModelRuntime.detect(process: "python", arguments: [], model: "example/whisper-tiny"), .mlxWhisper)
        XCTAssertEqual(ModelRuntime.detect(process: "ollama", arguments: ["ollama", "runner"]), .ollama)
    }
}
