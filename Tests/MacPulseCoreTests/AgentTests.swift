import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class AgentTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testClaimBusyReleaseAndIndependentKinds() throws {
        let directory = try scratch()
        let first = SlotStore(directory: directory)
        let second = SlotStore(directory: directory)
        guard case .held(let hold) = try first.claim(kind: .gpuModel, reason: "inference", agent: "A"),
              case .busy(let busy) = try second.claim(kind: .gpuModel, reason: "evaluation", agent: "B"),
              case .held = try second.claim(kind: .heavyBuild, reason: "compiler", agent: "B") else {
            return XCTFail("Expected one holder per kind")
        }
        XCTAssertTrue(hold.id.hasPrefix("hold:"))
        XCTAssertEqual(hold.expiresAt.timeIntervalSince(hold.claimedAt), 3_600)
        XCTAssertEqual(busy.reason, "inference")
        XCTAssertEqual(busy.secondsRemaining(at: busy.claimedAt), 3_600)
        XCTAssertEqual(try first.status().count, 2)
        XCTAssertFalse(try second.release("hold:unknown"))
        XCTAssertTrue(try first.release(hold.id))
        guard case .held = try second.claim(kind: .gpuModel, reason: "evaluation", agent: "B") else {
            return XCTFail("Release should free the slot")
        }
        XCTAssertFalse(try first.release(hold.id))
    }

    func testCapAndExpiryBoundary() throws {
        let directory = try scratch()
        let time = base
        let first = SlotStore(directory: directory, now: { time }, processStart: { _ in nil })
        guard case .held(let hold) = try first.claim(kind: .gpuModel, reason: "inference", agent: "A", minutes: .max, cap: 3) else {
            return XCTFail("Expected capped hold")
        }
        XCTAssertEqual(hold.expiresAt, time + 180)
        for (offset, expected) in [(179.99, 1), (180.0, 0)] {
            let second = SlotStore(directory: directory, now: { time + offset }, processStart: { _ in nil })
            XCTAssertEqual(try second.status().count, expected)
        }
    }

    func testExitedOrReusedPIDDoesNotRetainHold() throws {
        let directory = try scratch()
        let time = base
        let identity = ProcessStart(seconds: 2, microseconds: 18)
        let first = SlotStore(directory: directory, now: { time }, processStart: { $0 == 123 ? identity : nil })
        XCTAssertThrowsError(try first.claim(kind: .gpuModel, reason: "inference", agent: "A", pid: 124))
        _ = try first.claim(kind: .gpuModel, reason: "inference", agent: "A", pid: 123)
        XCTAssertEqual(try first.status().count, 1)
        for replacement in [nil, ProcessStart(seconds: 2, microseconds: 19)] {
            let second = SlotStore(directory: directory, now: { time }, processStart: { _ in replacement })
            XCTAssertTrue(try second.status().isEmpty)
        }
    }

    func testNearestTimeMatchesIntervalAndPrefersLatestOnTie() throws {
        func event(start: Date, end: Date) throws -> HeatEvent {
            var tracker = HeatTracker(config: Configuration())
            let values = HeatValues(cpuC: 95, gpuC: 60, powerW: 45, thermal: .fair)
            guard case .started(var event) = tracker.observe(values, at: start) else {
                throw CocoaError(.coderInvalidValue)
            }
            event.end = end
            return event
        }
        let early = try event(start: base, end: base + 60)
        let later = try event(start: base + 80, end: base + 90)
        let events = [early, later]
        XCTAssertEqual(HeatEventLookup.nearest(in: events, to: nil)?.id, later.id)
        XCTAssertEqual(HeatEventLookup.nearest(in: events, to: base + 59)?.id, early.id)
        XCTAssertEqual(HeatEventLookup.nearest(in: events, to: base + 69)?.id, early.id)
        XCTAssertEqual(HeatEventLookup.nearest(in: events, to: base + 70)?.id, later.id)
        XCTAssertNil(HeatEventLookup.nearest(in: [], to: base))

        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let date = try XCTUnwrap(HeatEventLookup.parse("2026-12-06T21:15:00-05:00"))
        XCTAssertEqual(HeatEventLookup.parse("2026-12-06 21:15", timeZone: zone), date)
        XCTAssertEqual(HeatEventLookup.parse("21:15", now: date, timeZone: zone), date)
        XCTAssertNil(HeatEventLookup.parse("2026-02-30 21:15", timeZone: zone))
    }

    func testStateFreshnessAndWriteCadence() throws {
        let url = AgentState.url(in: try scratch())
        func state(at time: Date, hot: Bool) -> AgentState {
            AgentState(publishedAt: time, sample: SystemSample(time: time, reading: nil, thermal: .nominal),
                       intervalSeconds: 4, heatEventOngoing: hot, models: [])
        }
        func saved() throws -> AgentState { try JSONDecoder().decode(AgentState.self, from: Data(contentsOf: url)) }
        var writer = AgentStateWriter()
        try writer.publish(state(at: base, hot: false), to: url, uptime: 100)
        try writer.publish(state(at: base + 1, hot: false), to: url, uptime: 101)
        XCTAssertEqual(try saved().publishedAt, base)
        try writer.publish(state(at: base + 2, hot: true), to: url, uptime: 102)
        XCTAssertTrue(try saved().heatEventOngoing)
        try writer.publish(state(at: base + 6, hot: true), to: url, uptime: 106)
        let latest = try saved()
        XCTAssertEqual(latest.publishedAt, base + 6)
        XCTAssertTrue(latest.isFresh(at: base + 15))
        XCTAssertFalse(latest.isFresh(at: base + 16))
        XCTAssertFalse(latest.isFresh(at: base + 5))
        let oldSample = AgentState(publishedAt: base, sample: SystemSample(time: base - 10, reading: nil, thermal: .fair),
                                   intervalSeconds: 4, heatEventOngoing: false, models: [])
        XCTAssertFalse(oldSample.isFresh(at: base))
    }

    func testTwoServerProcessesCompeteForOneSlot() throws {
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("macpulse-mcp")
        let directory = try scratch()
        let a = try TestServer(executable: executable, directory: directory, name: "Agent A")
        let b = try TestServer(executable: executable, directory: directory, name: "Agent B")
        try a.sendClaim()
        try b.sendClaim()
        let results = try [a.result(), b.result()]
        XCTAssertEqual(Set(results.compactMap { $0["status"] as? String }), ["held", "busy"])
        let busy = try XCTUnwrap(results.first { $0["status"] as? String == "busy" }?["holder"] as? [String: Any])
        XCTAssertEqual(busy["reason"] as? String, "test workload")
        XCTAssertGreaterThan(try XCTUnwrap(busy["seconds_remaining"] as? Int), 0)
        XCTAssertEqual(try SlotStore(directory: directory).status().count, 1)
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacPulse-agent-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}

private final class TestServer {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    init(executable: URL, directory: URL, name: String) throws {
        process.executableURL = executable
        process.arguments = ["--data-directory", directory.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        do {
            try send(["id": 1, "method": "initialize", "params": [
                "protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": name, "version": "1"]
            ]])
            XCTAssertEqual(try response()["id"] as? Int, 1)
            try send(["method": "notifications/initialized"])
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    private func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private func send(_ message: [String: Any]) throws {
        var request = message
        request["jsonrpc"] = "2.0"
        var bytes = try JSONSerialization.data(withJSONObject: request)
        bytes.append(10)
        try input.fileHandleForWriting.write(contentsOf: bytes)
    }

    func sendClaim() throws {
        try send(["id": 2, "method": "tools/call", "params": [
            "name": "claim_slot", "arguments": ["kind": "heavy_build", "reason": "test workload"]
        ]])
    }

    func result() throws -> [String: Any] {
        let object = try response()
        let result = try XCTUnwrap(object["result"] as? [String: Any])
        return try XCTUnwrap(result["structuredContent"] as? [String: Any])
    }

    private func response() throws -> [String: Any] {
        let handle = output.fileHandleForReading
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while buffer.firstIndex(of: 10) == nil {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw POSIXError(.ETIMEDOUT) }
            var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(remaining * 1000)) > 0 else { throw POSIXError(.ETIMEDOUT) }
            let data = handle.availableData
            guard !data.isEmpty else { throw POSIXError(.EPIPE) }
            buffer.append(data)
        }
        let newline = try XCTUnwrap(buffer.firstIndex(of: 10))
        let line = buffer.prefix(upTo: newline)
        buffer.removeSubrange(...newline)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }
}
