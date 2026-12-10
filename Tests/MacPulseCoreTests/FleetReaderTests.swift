import Darwin
import Foundation
import MCP
import os
import OSLog
import XCTest
@testable import MacPulseCore
@testable import macpulse_mcp

final class FleetReaderTests: XCTestCase {
    private let nodeID = "nExampleDesktop"
    private let address = "100.64.0.2:47735"
    private let token = String(repeating: "ab", count: 32)

    func testHTTPResponseParsingAndExactSizeCap() throws {
        let body = try summaryBody()
        for version in ["HTTP/1.0", "HTTP/1.1"] {
            let summary = try XCTUnwrap(FleetResponse.parse(response(body, status: "\(version) 200 OK")))
            XCTAssertNil(summary.load1m)
            XCTAssertEqual(summary.cpuBusy, 12)
            XCTAssertEqual(summary.categories.gpuModel, 1)
            XCTAssertEqual(summary.categories.heavyBuild, 1)
        }
        let padded = response(body, headers: ["X-Pad: "])
        let pad = String(repeating: "a", count: FleetResponse.cap - padded.count)
        let exact = response(body, headers: ["X-Pad: " + pad])
        XCTAssertEqual(exact.count, FleetResponse.cap)
        XCTAssertNotNil(FleetResponse.parse(exact))
        XCTAssertNil(FleetResponse.parse(response(body, headers: ["X-Pad: " + pad + "a"])))

        for invalid in [
            response(body, status: "HTTP/1.1 401 Unauthorized"),
            response(body, status: "HTTP/1.1 302 Found", headers: ["Location: http://example.invalid"]),
            response(body, status: "HTTP/2 200 OK"),
            response(body, headers: ["Transfer-Encoding: chunked"]),
            response(body, headers: ["Content-Encoding: gzip"]),
            response(body, headers: ["content-length: \(body.count)"]),
            response(body, headers: ["invalid header"]),
            response(body).dropLast(),
            response(body) + Data("x".utf8),
            response(Data("{".utf8))
        ] {
            XCTAssertNil(FleetResponse.parse(invalid))
        }
    }

    func testMetricRangesAndSlotCounts() throws {
        let bounds: [String: ClosedRange<Double>] = [
            "cpu_temp_c": -40...150, "gpu_temp_c": -40...150, "load_1m": 0...100_000,
            "cpu_busy_pct": 0...100, "free_ram_gb": 0...1_000_000,
            "free_vram_gb": 0...10_000, "disk_pct": 0...100
        ]
        for (key, range) in bounds {
            for valid: Any in [range.lowerBound, range.upperBound, NSNull()] {
                XCTAssertNotNil(FleetResponse.parse(response(try summaryBody([key: valid]))), key)
            }
            for invalid: Any in [range.lowerBound - 0.1, range.upperBound + 0.1, true, "12"] {
                XCTAssertNil(FleetResponse.parse(response(try summaryBody([key: invalid]))), key)
            }
        }
        let limit = ["slot_count": 100_000, "slot_categories": ["gpu_model": 0, "heavy_build": 100_000]] as [String: Any]
        XCTAssertEqual(FleetResponse.parse(response(try summaryBody(limit)))?.slotCount, 100_000)
        for invalid: [String: Any] in [
            ["slot_count": -1], ["slot_count": 2.5], ["slot_count": 0],
            ["slot_count": 100_001, "slot_categories": ["gpu_model": 100_001, "heavy_build": 0]],
            ["slot_categories": ["gpu_model": 3, "heavy_build": -1]],
            ["slot_categories": ["gpu_model": Int.max, "heavy_build": Int.max]],
            ["slot_categories": ["gpu_model": 1]],
            ["slot_categories": ["gpu_model": 1, "heavy_build": 1, "private": "ignored"]],
            ["outbound_token": token]
        ] {
            XCTAssertNil(FleetResponse.parse(response(try summaryBody(invalid))))
        }
    }

    func testRankUsesBusyThenLoadAndNeutralDefaults() throws {
        func peer(_ name: String, _ overrides: [String: Any]) throws -> FleetPeerStatus {
            let summary = try JSONDecoder().decode(FleetSummary.self, from: summaryBody(overrides))
            return FleetPeerStatus(name: name, summary: summary)
        }
        let now = Date()
        let idle = try peer("Windows", ["load_1m": NSNull(), "cpu_busy_pct": 12, "cpu_temp_c": NSNull()])
        let loaded = try peer("Hot", ["load_1m": 0, "cpu_busy_pct": 50, "cpu_temp_c": 75])
        let loadOnly = try peer("Load only", ["load_1m": 3, "cpu_busy_pct": NSNull(), "cpu_temp_c": 66])
        let unknown = try peer("Unknown", ["load_1m": NSNull(), "cpu_busy_pct": NSNull(), "cpu_temp_c": NSNull()])
        XCTAssertEqual(try XCTUnwrap(idle.summary).rank, 10.04, accuracy: 0.001)
        XCTAssertEqual(loaded.summary?.rank, 2)
        XCTAssertEqual(loadOnly.summary?.rank, 8)
        XCTAssertEqual(unknown.summary?.rank, 7)

        let statuses = [FleetPeerStatus(name: "Offline"), loaded, unknown, idle, loadOnly]
        let snapshot = FleetSnapshot(peers: statuses, checkedAt: now)
        XCTAssertEqual(snapshot.statuses(at: now), statuses)
        XCTAssertEqual(snapshot.ranked(at: now), [idle, loadOnly, unknown, loaded, statuses[0]])
        XCTAssertEqual(snapshot.statuses(at: now.addingTimeInterval(33)),
                       statuses.map { FleetPeerStatus(name: $0.name) })
    }

    func testStableIDMismatchAndMissingAddressNeverConnect() async throws {
        let config = try configuration([["name": "Placeholder"], configuredPeer()])
        let reader = FleetReader(configuration: config, whois: { ip, _ in
            XCTAssertEqual(ip, "100.64.0.2")
            return Self.identity("nOtherNode")
        }, transport: { _, _ in
            XCTFail("Transport must never receive a token for an unverified endpoint")
            return nil
        })
        let expected = [FleetPeerStatus(name: "Placeholder"), FleetPeerStatus(name: "Desktop")]
        XCTAssertEqual(reader.unavailable.statuses(), expected)
        let snapshot = await reader.poll()
        XCTAssertEqual(snapshot.statuses(), expected)

        let placeholders = try configuration([["name": "Placeholder", "node_id": "nExampleLaptop"]])
        let idle = FleetReader(configuration: placeholders, whois: { _, _ in
            XCTFail("WhoIs must only run for configured endpoints")
            return nil
        }, transport: { _, _ in
            XCTFail("Transport must only run for configured endpoints")
            return nil
        })
        XCTAssertFalse(idle.hasPollablePeers)
        let idleSnapshot = await idle.poll()
        XCTAssertEqual(idleSnapshot.statuses(), [expected[0]])
    }

    func testOversizeSocketReadIsRejectedIncludingAfterAValidSummary() throws {
        let body = try summaryBody()
        let base = response(body, headers: ["X-Pad: "])
        let exact = response(body, headers: ["X-Pad: " + String(repeating: "a", count: FleetResponse.cap - base.count)])
        for (payload, expected) in [(exact, exact as Data?), (exact + Data("x".utf8), nil)] {
            try Self.withReply(payload, closeWrite: true) { fd in
                XCTAssertEqual(FleetTransport.readResponse(on: fd, deadline: .now() + .seconds(2)), expected)
            }
        }
    }

    func testSlowPeersTimeOutConcurrentlyWhileTheThirdPeerStaysLive() async throws {
        var peers = [configuredPeer()]
        peers.append(["name": "Slow one", "node_id": "nExampleSlowOne", "address": "100.64.0.3:47735",
                      "outbound_token": String(repeating: "cd", count: 32)])
        peers.append(["name": "Slow two", "node_id": "nExampleSlowTwo", "address": "100.64.0.4:47735",
                      "outbound_token": String(repeating: "ef", count: 32)])
        let ids = ["100.64.0.2": nodeID, "100.64.0.3": "nExampleSlowOne", "100.64.0.4": "nExampleSlowTwo"]
        let reply = response(try summaryBody())
        let reader = FleetReader(configuration: try configuration(peers), whois: { ip, _ in
            ids[ip].map { Self.identity($0) }
        }, transport: { target, deadline in
            // A complete-looking response on an open stream must still finish before the shared deadline.
            try? Self.withReply(reply, closeWrite: target.nodeID == ids["100.64.0.2"]) {
                FleetTransport.readResponse(on: $0, deadline: deadline)
            }
        })
        let start = ProcessInfo.processInfo.systemUptime
        let snapshot = await reader.poll()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertGreaterThanOrEqual(elapsed, 1.95)
        XCTAssertLessThan(elapsed, 3.5)
        XCTAssertEqual(snapshot.statuses().map(\.name), ["Desktop", "Slow one", "Slow two"])
        XCTAssertEqual(snapshot.statuses().map(\.reachable), [true, false, false])
    }

    func testPollReplacesAFormerlyLivePeerWhenRepliesFail() async throws {
        let valid = response(try summaryBody())
        let reply = OSAllocatedUnfairLock(initialState: valid)
        let reader = FleetReader(configuration: try configuration([configuredPeer()]), whois: { [nodeID] _, _ in
            Self.identity(nodeID)
        }, transport: { _, _ in reply.withLock { $0 } })

        let live = await reader.poll()
        XCTAssertEqual(live.statuses().first?.reachable, true)
        for failure in [response(Data(), status: "HTTP/1.1 401 Unauthorized"),
                        response(Data("{".utf8)), response(try summaryBody(["cpu_busy_pct": 101]))] {
            reply.withLock { $0 = failure }
            let failed = await reader.poll()
            XCTAssertEqual(failed.statuses(), [FleetPeerStatus(name: "Desktop")])
        }
    }

    func testAgentStateAndBothMCPToolsOnlyPublishSanitizedFleetResults() async throws {
        let logs = try OSLogStore(scope: .currentProcessIdentifier)
        let logStart = logs.position(date: .now)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return XCTFail("Expected a monitor lock file") }
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)

        let reflected = response(try summaryBody(["outbound_token": token]))
        let valid = response(try summaryBody(), headers: ["X-Private: \(token)"])
        let reader = FleetReader(configuration: try configuration([
            ["name": "Laptop"], configuredPeer(),
            ["name": "Echo", "address": "100.64.0.3:47735", "node_id": "nExampleEcho",
             "outbound_token": String(repeating: "cd", count: 32)]
        ]), whois: { [nodeID] ip, _ in
            Self.identity(ip == "100.64.0.2" ? nodeID : "nExampleEcho")
        }, transport: { [nodeID] target, _ in
            target.nodeID == nodeID ? valid : reflected
        })
        let sample = SystemSample(reading: nil, thermal: .nominal)
        let path = AgentState.url(in: directory)
        var writer = AgentStateWriter()
        try writer.publish(.init(sample: sample, intervalSeconds: 4, heatEventOngoing: false, models: []),
                           to: path, uptime: 100)
        let legacy = try JSONDecoder().decode(AgentState.self, from: Data(contentsOf: path))
        XCTAssertNil(legacy.fleet)
        let fleet = await reader.poll()
        try writer.publish(.init(sample: sample, intervalSeconds: 4, heatEventOngoing: false, models: [], fleet: fleet),
                           to: path, uptime: 101)
        let stateData = try Data(contentsOf: path)
        XCTAssertFalse(String(decoding: stateData, as: UTF8.self).contains(token))
        let state = try JSONDecoder().decode(AgentState.self, from: stateData)
        XCTAssertEqual(state.fleet?.statuses().map(\.name), ["Laptop", "Desktop", "Echo"])

        let tools = AgentTools(directory: directory)
        for tool in ["mac_status", "check_offload"] {
            let result = await tools.call(.init(name: tool, arguments: [:]))
            let values = try XCTUnwrap(result.structuredContent?.objectValue)
            let statuses = try XCTUnwrap(values["fleet"]?.arrayValue)
            XCTAssertEqual(statuses.compactMap { $0.objectValue?["name"]?.stringValue }, ["Desktop", "Laptop", "Echo"])
            XCTAssertEqual(statuses.compactMap { $0.objectValue?["reachable"]?.boolValue }, [true, false, false])
            XCTAssertEqual(statuses.first?.objectValue?["summary"]?.objectValue?["load_1m"], .null)
            XCTAssertEqual(statuses.last?.objectValue?["summary"], .null)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(token))
        }

        let stale = FleetSnapshot(peers: fleet.statuses(), checkedAt: .now.addingTimeInterval(-33))
        try writer.publish(.init(sample: sample, intervalSeconds: 4, heatEventOngoing: false, models: [], fleet: stale),
                           to: path, uptime: 102)
        let result = await tools.call(.init(name: "check_offload", arguments: [:]))
        let statuses = try XCTUnwrap(result.structuredContent?.objectValue?["fleet"]?.arrayValue)
        XCTAssertTrue(statuses.allSatisfy { $0.objectValue?["summary"] == .null })

        let entries = try logs.getEntries(at: logStart, matching: NSPredicate(format: "subsystem == %@", "app.macpulse.monitor"))
        XCTAssertFalse(entries.contains { ($0 as? OSLogEntryLog)?.composedMessage.contains(token) == true })
    }

    private func configuredPeer() -> [String: String] {
        ["name": "Desktop", "address": address, "node_id": nodeID, "outbound_token": token]
    }

    private func configuration(_ peers: [[String: String]]) throws -> FleetConfiguration {
        try FleetConfiguration.decode(JSONSerialization.data(withJSONObject: ["peers": peers]))
    }

    private func summaryBody(_ overrides: [String: Any] = [:]) throws -> Data {
        let fields: [String: Any] = [
            "cpu_temp_c": 66, "gpu_temp_c": 58, "load_1m": NSNull(), "cpu_busy_pct": 12,
            "free_ram_gb": 11, "free_vram_gb": 4, "disk_pct": 50, "slot_count": 2,
            "slot_categories": ["gpu_model": 1, "heavy_build": 1]
        ]
        return try JSONSerialization.data(withJSONObject: fields.merging(overrides) { _, new in new })
    }

    private func response(_ body: Data, status: String = "HTTP/1.1 200 OK", headers: [String] = []) -> Data {
        let lines = [status, "Content-Length: \(body.count)"] + headers + ["", ""]
        return Data(lines.joined(separator: "\r\n").utf8) + body
    }

    private static func identity(_ nodeID: String) -> Data {
        Data(#"{"Node":{"StableID":"\#(nodeID)"}}"#.utf8)
    }

    private static func withReply<T>(_ reply: Data, closeWrite: Bool, _ read: (Int32) -> T) throws -> T {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        defer { pair.forEach { close($0) } }
        guard FleetSocket.prepareConnection(pair[0]), FleetSocket.prepareConnection(pair[1]),
              FleetSocket.send(reply, to: pair[1], deadline: .now() + .seconds(2)),
              !closeWrite || shutdown(pair[1], SHUT_WR) == 0 else { throw POSIXError(.EIO) }
        return read(pair[0])
    }
}
