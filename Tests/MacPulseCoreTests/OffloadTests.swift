import Darwin
import Foundation
import MCP
import XCTest
@testable import MacPulseCore
@testable import macpulse_mcp

final class OffloadTests: XCTestCase {
    private let configJSON = """
        {"offload": {
          "name": "Build box", "sshHost": "user@build-box", "shell": "pwsh",
          "sshOptions": ["-i", "~/.ssh/id_ed25519", "-o", "IdentitiesOnly=yes"],
          "probeCommand": "Get-LoadMetrics", "portableKinds": "Python and Node",
          "notes": "Use the scratch directory."
        }}
        """

    func testConfigurationWithAndWithoutOffload() throws {
        let url = try scratch().appendingPathComponent("config.json")
        XCTAssertNil(try Configuration.load(from: url, createIfMissing: false).offload)
        try Data(#"{"powerW":55}"#.utf8).write(to: url)
        XCTAssertNil(try Configuration.load(from: url).offload)

        try Data(configJSON.utf8).write(to: url)
        let config = try Configuration.load(from: url)
        let target = try XCTUnwrap(config.offload)
        XCTAssertEqual(target.name, "Build box")
        XCTAssertEqual(target.sshHost, "user@build-box")
        XCTAssertEqual(target.sshOptions, ["-i", "~/.ssh/id_ed25519", "-o", "IdentitiesOnly=yes"])
        XCTAssertEqual(target.shell, .pwsh)
        XCTAssertEqual(target.probeCommand, "Get-LoadMetrics")
        XCTAssertEqual(target.portableKinds, "Python and Node")
        XCTAssertEqual(target.notes, "Use the scratch directory.")
        try config.save(to: url)
        XCTAssertEqual(try Configuration.load(from: url).offload, target)
    }

    func testLoadedReasonsUseInclusiveHeatAndPressureThresholds() {
        var config = Configuration()
        config.temperatureC = 80
        config.powerW = 50
        config.watchThermal = false
        config.thermalThreshold = .critical
        func reasons(_ sample: SystemSample, heat: Bool = false, busy: Bool = false) -> [String] {
            OffloadLoad.reasons(config: config, sample: sample, heatEventOngoing: heat, slotBusy: busy)
        }

        XCTAssertEqual(reasons(sample(gpuC: 79, power: 49, pressure: 0, thermal: .fair)), [])
        XCTAssertEqual(reasons(sample(), busy: true), ["slot_busy"])
        XCTAssertEqual(reasons(sample(), heat: true), ["heat_event_active"])
        XCTAssertEqual(reasons(sample(gpuC: 80)), ["temperature_trigger"])
        XCTAssertEqual(reasons(sample(power: 50)), ["power_trigger"])
        XCTAssertEqual(reasons(sample(pressure: 1)), ["memory_pressure"])
        XCTAssertEqual(reasons(sample(thermal: .serious)), ["thermal_state"])
        XCTAssertEqual(reasons(sample(gpuC: 81, power: 51, pressure: 2, thermal: .critical), heat: true, busy: true),
                       ["slot_busy", "heat_event_active", "temperature_trigger", "power_trigger", "memory_pressure", "thermal_state"])
    }

    func testHintsFollowConfigurationAndClaimOutcome() async throws {
        let directory = try scratch()
        let lock = open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return XCTFail("Expected a monitor lock file") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return XCTFail("Expected to hold the monitor lock") }
        try publish(sample(), in: directory)

        let fake = ProbeClock()
        let probe = OffloadProbe(run: { _, _ in
            fake.recordRun()
            return .output(Data(#"{"cpuPercent":12,"memFreeGB":20,"extra":"private probe output"}"#.utf8))
        })
        let tools = AgentTools(directory: directory, offloadProbe: probe)
        let disabled = try await status(tools, name: "check_offload")
        XCTAssertEqual(disabled["status"]?.stringValue, "not_configured")
        XCTAssertNil(disabled["offload"])
        let initial = try await claim(tools)
        XCTAssertEqual(initial["status"]?.stringValue, "held")
        XCTAssertNil(initial["offload"])
        let busyWithoutConfig = try await claim(tools)
        XCTAssertEqual(busyWithoutConfig["status"]?.stringValue, "busy")
        XCTAssertNil(busyWithoutConfig["offload"])
        let statusWithoutConfig = try await status(tools)
        XCTAssertNil(statusWithoutConfig["offload"])
        XCTAssertEqual(fake.runs, 0)

        try Data(configJSON.utf8).write(to: directory.appendingPathComponent("config.json"))
        let busy = try await claim(tools)
        let busyHint = try XCTUnwrap(busy["offload"]?.objectValue)
        XCTAssertEqual(busy["status"]?.stringValue, "busy")
        XCTAssertEqual(busyHint["loaded_reasons"]?.arrayValue, [.string("slot_busy")])
        XCTAssertEqual(busyHint["host"]?.stringValue, "user@build-box")
        XCTAssertEqual(busyHint["reachable"]?.boolValue, true)
        XCTAssertEqual(busyHint["instruction"]?.stringValue?.contains(".ps1"), true)
        XCTAssertNil(busyHint["sshOptions"])
        XCTAssertNil(busyHint["probeCommand"])
        XCTAssertEqual(busyHint["remote_load"]?.objectValue?.count, 2)
        XCTAssertEqual(busyHint["remote_load"]?.objectValue?["cpuPercent"]?.doubleValue, 12)

        let mac = try await status(tools)
        let onDemand = try await status(tools, name: "check_offload")
        XCTAssertEqual(mac["offload"], busy["offload"])
        XCTAssertEqual(onDemand["offload"], busy["offload"])
        XCTAssertEqual(fake.runs, 1)

        let independent = await tools.call(.init(name: "claim_slot", arguments: ["kind": "gpu_model", "reason": "test job"]))
        let independentClaim = try XCTUnwrap(independent.structuredContent?.objectValue)
        XCTAssertEqual(independentClaim["status"]?.stringValue, "held")
        XCTAssertEqual(independentClaim["offload"]?.objectValue?["loaded_reasons"]?.arrayValue, [.string("slot_busy")])
        let store = SlotStore(directory: directory)
        for hold in try store.status() { try store.release(hold.id) }

        try publish(sample(thermal: .serious), in: directory)
        let loadedClaim = try await claim(tools)
        XCTAssertEqual(loadedClaim["status"]?.stringValue, "held")
        XCTAssertEqual(loadedClaim["offload"]?.objectValue?["loaded_reasons"]?.arrayValue, [.string("thermal_state")])
        let id = try XCTUnwrap(loadedClaim["hold"]?.objectValue?["hold_id"]?.stringValue)
        XCTAssertTrue(try store.release(id))

        try publish(sample(), in: directory)
        let unloadedClaim = try await claim(tools)
        XCTAssertEqual(unloadedClaim["status"]?.stringValue, "held")
        XCTAssertNil(unloadedClaim["offload"])
    }

    func testProbeTimeoutFailureAndMissingCommand() async throws {
        let target = try configuredTarget()
        let expired = OffloadProbe(run: { _, _ in
            XCTFail("An expired deadline should skip the runner")
            return .failed
        })
        let timedOut = await expired.check(target, deadline: .now())
        XCTAssertFalse(timedOut.reachable)
        XCTAssertEqual(timedOut.failureReason, "SSH probe timed out.")

        for (result, reason) in [(OffloadProbe.RunResult.timedOut, "SSH probe timed out."),
                                 (.failed, "SSH connection or remote command failed."),
                                 (.output(Data("private probe output".utf8)), "SSH probe did not return valid load metrics.")] {
            let probe = OffloadProbe(run: { _, _ in result })
            let check = await probe.check(target)
            XCTAssertFalse(check.reachable)
            XCTAssertNil(check.remoteLoad)
            XCTAssertEqual(check.failureReason, reason)
        }

        let noCommand = try JSONDecoder().decode(OffloadTarget.self, from: Data(
            #"{"name":"Build box","sshHost":"user@build-box","shell":"posix"}"#.utf8))
        let probe = OffloadProbe(run: { _, _ in .output(Data()) })
        let check = await probe.check(noCommand)
        XCTAssertTrue(check.reachable)
        XCTAssertNil(check.remoteLoad)
    }

    func testProbeCacheExpiresAfterOneMinute() async throws {
        let target = try configuredTarget()
        let fake = ProbeClock()
        let probe = OffloadProbe(run: { _, _ in
            fake.recordRun()
            return .failed
        }, uptime: { fake.uptime })

        let first = await probe.check(target)
        fake.advance(59)
        let cached = await probe.check(target)
        XCTAssertEqual(cached, first)
        XCTAssertEqual(fake.runs, 1)
        fake.advance(1)
        _ = await probe.check(target)
        XCTAssertEqual(fake.runs, 2)
    }

    private func configuredTarget() throws -> OffloadTarget {
        let url = try scratch().appendingPathComponent("config.json")
        try Data(configJSON.utf8).write(to: url)
        return try XCTUnwrap(Configuration.load(from: url).offload)
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacPulse-offload-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func sample(gpuC: Double = 50, power: Double = 20, pressure: Int = 0, thermal: Thermal = .nominal) -> SystemSample {
        let reading = MacmonReading(temp: .init(cpuTempAvg: 60, gpuTempAvg: gpuC), fans: [], cpuPower: nil,
                                   gpuPower: nil, anePower: nil, sysPower: 10, allPower: power, cpuUsagePct: nil,
                                   gpuUsage: [], memory: .init(ramTotal: 16, ramUsage: 4, swapTotal: 0, swapUsage: 0,
                                                              pressureLevel: pressure, pressurePercent: nil))
        return SystemSample(reading: reading, thermal: thermal)
    }

    private func publish(_ sample: SystemSample, in directory: URL) throws {
        let state = AgentState(sample: sample, intervalSeconds: 4, heatEventOngoing: false, models: [])
        try JSONEncoder().encode(state).write(to: AgentState.url(in: directory))
    }

    private func claim(_ tools: AgentTools) async throws -> [String: MCP.Value] {
        let result = await tools.call(.init(name: "claim_slot", arguments: ["kind": "heavy_build", "reason": "test job"]))
        return try XCTUnwrap(result.structuredContent?.objectValue)
    }

    private func status(_ tools: AgentTools, name: String = "mac_status") async throws -> [String: MCP.Value] {
        let result = await tools.call(.init(name: name))
        return try XCTUnwrap(result.structuredContent?.objectValue)
    }
}

private final class ProbeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    private var count = 0

    var uptime: TimeInterval { lock.withLock { time } }
    var runs: Int { lock.withLock { count } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    func recordRun() { lock.withLock { count += 1 } }
}
