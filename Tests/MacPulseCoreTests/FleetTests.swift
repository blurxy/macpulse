import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class FleetTests: XCTestCase {
    private let token = String(repeating: "a", count: 64)
    private let otherToken = String(repeating: "b", count: 64)
    private let node = "nFakePeer01"
    private let remote = "100.64.0.2:55555"

    private func request(_ start: String = "GET /v1/fleet/summary HTTP/1.0", headers: [String] = []) -> Data {
        Data(([start] + headers + ["", ""]).joined(separator: "\r\n").utf8)
    }

    private func config(bind: String? = nil, peers: [[String: String]] = []) throws -> FleetConfiguration {
        var object: [String: Any] = ["peers": peers]
        if let bind { object["bind"] = bind }
        return try FleetConfiguration.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func identity(_ node: String) -> Data {
        Data(#"{"Node":{"StableID":"\#(node)","Name":"fixture.private"},"UserProfile":{"DisplayName":"fixture"}}"#.utf8)
    }

    private func status(_ request: FleetRequest, equals expected: FleetStatus, file: StaticString = #filePath, line: UInt = #line) {
        guard case .reject(let status) = request else { return XCTFail("Expected rejection", file: file, line: line) }
        XCTAssertEqual(status, expected, file: file, line: line)
    }

    func testRequestCapIncludesAllHeadersAndUsesExactBoundary() {
        let headers = ["Authorization: Bearer \(token)", "X-Padding: "]
        let base = request(headers: headers)
        let pad = String(repeating: "a", count: FleetRequest.cap - base.count)
        let exact = request(headers: [headers[0], headers[1] + pad])
        XCTAssertEqual(exact.count, 4096)
        guard case .summary = FleetRequest.parse(exact) else { return XCTFail("4096-byte request should fit") }
        status(FleetRequest.parse(request(headers: [headers[0], headers[1] + pad + "a"])), equals: .badRequest)
        status(FleetRequest.parse(base.dropLast()), equals: .badRequest)
    }

    func testHTTPVersionsMethodsAndExactRoute() {
        for version in ["HTTP/1.0", "HTTP/1.1"] {
            let data = request("GET /v1/fleet/summary \(version)", headers: ["aUtHoRiZaTiOn: Bearer \(token)"])
            guard case .summary(let bytes) = FleetRequest.parse(data) else { return XCTFail("Expected valid request") }
            XCTAssertEqual(bytes, Array(token.utf8))
        }
        status(FleetRequest.parse(request("GET /v1/fleet/summary HTTP/2")), equals: .badRequest)
        status(FleetRequest.parse(request("HEAD /v1/fleet/summary HTTP/1.1")), equals: .methodNotAllowed)
        for route in ["/", "/v1/fleet/summary?x=1", "/v1/fleet/summary/", "http://host/v1/fleet/summary"] {
            status(FleetRequest.parse(request("GET \(route) HTTP/1.1")), equals: .notFound)
        }
    }

    func testMalformedHeadersBodiesAndPipeliningAreRejected() {
        let auth = "Authorization: Bearer \(token)"
        for extra in ["Content-Length: 1", "Transfer-Encoding: chunked", " Authorization: Bearer \(token)", "Content-Length : 0", "X-Test: a\rb"] {
            status(FleetRequest.parse(request(headers: [auth, extra])), equals: .badRequest)
        }
        status(FleetRequest.parse(request(headers: [auth, "Content-Length: 0", "Content-Length: 0"])), equals: .badRequest)
        let valid = request(headers: [auth, "Content-Length: 0"])
        guard case .summary = FleetRequest.parse(valid) else { return XCTFail("Expected empty body to be accepted") }
        status(FleetRequest.parse(valid + Data("a".utf8)), equals: .badRequest)
        status(FleetRequest.parse(valid + valid), equals: .badRequest)
    }

    func testMissingMalformedAndAmbiguousBearerTokens() {
        let auth = "Authorization: Bearer \(token)"
        for headers in [[], [auth, auth], ["Authorization: Basic \(token)"],
                        ["Authorization: Bearer \(token.dropLast())"],
                        ["Authorization: Bearer " + String(repeating: "g", count: 64)]] {
            status(FleetRequest.parse(request(headers: headers)), equals: .unauthorized)
        }
    }

    func testFixedLengthConstantTimeTokenComparison() {
        let expected = Array(token.utf8)
        XCTAssertTrue(FleetResponder.tokenMatches(expected, expected))
        XCTAssertFalse(FleetResponder.tokenMatches(expected, Array(expected.dropLast())))
        var supplied = expected
        for offset in supplied.indices {
            supplied[offset] = 98
            XCTAssertFalse(FleetResponder.tokenMatches(expected, supplied))
            supplied[offset] = expected[offset]
        }
        XCTAssertFalse(FleetResponder.tokenMatches(expected, Array(token.uppercased().utf8)))
    }

    func testConfigRequiresUserOwnedRegularFileWithExactMode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("fleet.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertNil(try FleetConfiguration.load(in: directory))
        let target = directory.appendingPathComponent("fixture.json")
        try Data(#"{"bind":null,"peers":[{"name":"placeholder"}]}"#.utf8).write(to: target)
        XCTAssertEqual(chmod(target.path, 0o600), 0)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try FleetConfiguration.load(in: directory))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: target, to: url)
        XCTAssertNil(try XCTUnwrap(FleetConfiguration.load(in: directory)).bind)
        for mode: mode_t in [0o644, 0o400, 0o1600] {
            XCTAssertEqual(chmod(url.path, mode), 0)
            XCTAssertThrowsError(try FleetConfiguration.load(in: directory))
        }
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        XCTAssertThrowsError(try FleetConfiguration.load(in: directory))
        XCTAssertTrue(FleetConfiguration.secureFile(mode: S_IFREG | 0o600, owner: 501, user: 501))
        XCTAssertFalse(FleetConfiguration.secureFile(mode: S_IFREG | 0o600, owner: 502, user: 501))
    }

    func testConfigAllowsOnlyNumericTailnetEndpoints() throws {
        XCTAssertNil(try config().bind)
        for bind in ["100.64.0.0:1", "100.127.255.255:65535", "[fd7a:115c:a1e0::5]:8080"] {
            let endpoint = try XCTUnwrap(config(bind: bind).bind)
            var address = endpoint.address
            XCTAssertEqual(FleetEndpoint.numericPeer(&address), bind)
        }
        for bind in ["0.0.0.0:5", "[::]:5", "100.63.255.255:5", "100.128.0.0:5", "[fd7a:115c:a1e1::1]:5",
                     "[::ffff:100.64.0.1]:5", "localhost:5", "100.64.0.1:0", "100.64.0.1:65536",
                     "fd7a:115c:a1e0::5:80", "100.64.0.1\0:5"] {
            XCTAssertThrowsError(try config(bind: bind))
        }
    }

    func testConfigChecksCredentialsAcrossBothDirectionsAndPeers() throws {
        let inbound = ["name": "client", "node_id": node, "inbound_token": token]
        let outbound = ["name": "receiver", "node_id": "nReceiver", "address": "100.64.0.12:9126", "outbound_token": otherToken]
        XCTAssertEqual(try config(peers: [inbound, outbound]).credentials.map(\.nodeID), [node])
        for invalid in [String(token.dropLast()), String(repeating: "z", count: 64), token.uppercased()] {
            var duplicate = outbound
            duplicate["outbound_token"] = invalid
            XCTAssertThrowsError(try config(peers: [inbound, duplicate]))
        }
        var samePeer = inbound
        samePeer["address"] = outbound["address"]
        samePeer["outbound_token"] = token
        XCTAssertThrowsError(try config(peers: [samePeer]))
        XCTAssertThrowsError(try config(peers: [["name": "missing-id", "inbound_token": token]]))
        XCTAssertThrowsError(try config(peers: [["name": "public", "node_id": node, "address": "127.0.0.1:80", "outbound_token": token]]))
    }

    func testConfigRejectsUnknownKeysAndUnpairedOutboundFields() throws {
        for json in [#"{"bind":null,"extra":true}"#, #"{"peers":[{"name":"peer","nodeID":"unsupported"}]}"#,
                     #"{"peers":null}"#] {
            XCTAssertThrowsError(try FleetConfiguration.decode(Data(json.utf8)))
        }
        XCTAssertThrowsError(try config(peers: [["name": "peer", "node_id": node, "address": remote]]))
        XCTAssertThrowsError(try config(peers: [["name": "peer", "node_id": node, "outbound_token": token]]))
    }

    func testConfigFileSizeLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("fleet.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = "{}" + String(repeating: " ", count: 16_384 - 2)
        try Data(config.utf8).write(to: url)
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        XCTAssertNotNil(try FleetConfiguration.load(in: directory))
        try Data((config + " ").utf8).write(to: url)
        XCTAssertThrowsError(try FleetConfiguration.load(in: directory))
    }

    func testWhoIsRequiresExactNodeStableID() {
        XCTAssertTrue(FleetWhoIs.matches(identity(node), nodeID: node))
        XCTAssertFalse(FleetWhoIs.matches(identity(node.lowercased()), nodeID: node))
        for payload in [#"{"StableID":"nFakePeer01"}"#, #"{"Node":{"ID":"nFakePeer01"}}"#,
                        #"{"Node":{"StableID":42}}"#, #"{"Node":null}"#, "invalid"] {
            XCTAssertFalse(FleetWhoIs.matches(Data(payload.utf8), nodeID: node))
        }
    }

    func testSummaryEncodingIncludesOnlyV1FieldsWithNullsAndCounts() throws {
        let summary = FleetSummary(reading: nil, disk: .init(freeBytes: 200, totalBytes: 100),
                                   slotKinds: [.gpuModel, .heavyBuild, .heavyBuild], loadAverage: nil)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
        let metrics = ["cpu_temp_c", "gpu_temp_c", "load_1m", "cpu_busy_pct", "free_ram_gb", "free_vram_gb", "disk_pct"]
        XCTAssertEqual(Set(json.keys), Set(metrics + ["slot_count", "slot_categories"]))
        for key in metrics { XCTAssertTrue(json[key] is NSNull, key) }
        XCTAssertEqual(json["slot_count"] as? Int, 3)
        XCTAssertEqual(json["slot_categories"] as? [String: Int], ["gpu_model": 1, "heavy_build": 2])
    }

    func testSummaryMapsExistingReadingAndDisk() throws {
        let reading = MacmonReading(temp: .init(cpuTempAvg: 47.5, gpuTempAvg: 38),
                                    fans: [.init(name: "fixture", rpm: 0, maxRpm: 0)],
                                    cpuPower: nil, gpuPower: nil, anePower: nil, sysPower: nil, allPower: nil,
                                    cpuUsagePct: 0.1, cpuActiveRatio: 0.21, gpuUsage: [],
                                    memory: .init(ramTotal: 16 << 30, ramUsage: 10 << 30, swapTotal: 0,
                                                  swapUsage: 0, pressureLevel: nil, pressurePercent: nil))
        let summary = FleetSummary(reading: reading, disk: .init(freeBytes: 20, totalBytes: 100), slotKinds: [],
                                   loadAverage: 2.456)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
        XCTAssertEqual(json["cpu_temp_c"] as? Double, 47.5)
        XCTAssertEqual(json["gpu_temp_c"] as? Double, 38)
        XCTAssertEqual(json["cpu_busy_pct"] as? Double, 21)
        XCTAssertEqual(json["free_ram_gb"] as? Double, 6)
        XCTAssertEqual(json["disk_pct"] as? Double, 80)
        XCTAssertEqual(json["load_1m"] as? Double, 2.46)
        XCTAssertTrue(json["free_vram_gb"] is NSNull)
        XCTAssertEqual(json["slot_count"] as? Int, 0)
    }

    func testResponderSmokeUsesTransportPeerAndReturnsV1Statuses() throws {
        let credentials = try config(peers: [["name": "client", "node_id": node, "inbound_token": token]]).credentials
        let server = FleetResponder(credentials: credentials)
        let authHeaders = ["Host: 100.64.0.3:9126", "Authorization: Bearer \(token)", "Connection: close",
                           "X-Forwarded-For: 100.64.0.8", "Forwarded: for=100.64.0.8"]
        let valid = request(headers: authHeaders)
        let upper = request(headers: ["Authorization: Bearer \(token.uppercased())"])
        let sample = FleetSummary(reading: nil, disk: nil, slotKinds: [.gpuModel])
        let checks: [(Data, String?, Data?, FleetSummary?, Int, Int)] = [
            (valid, remote, identity(node), sample, 200, 1),
            (upper, remote, identity(node), sample, 200, 1),
            (valid, remote, identity(node), nil, 503, 1),
            (valid, remote, identity("nSpoofed"), sample, 401, 1),
            (valid, remote, nil, sample, 401, 1),
            (valid, nil, identity(node), sample, 401, 0),
            (request(headers: ["Authorization: Bearer \(otherToken)"]), remote, identity(node), sample, 401, 0),
            (request("GET /v1/fleet/slots HTTP/1.1"), remote, nil, sample, 404, 0),
            (request("POST /v1/fleet/summary HTTP/1.1"), remote, nil, sample, 405, 0)
        ]
        for (request, source, whoIsResult, currentSample, code, expectedLookups) in checks {
            var lookedUp: [String] = []
            let response = server.respond(to: FleetRequest.parse(request), peer: source, whois: {
                lookedUp.append($0)
                return whoIsResult
            }, summary: {
                XCTAssertTrue(code == 200 || code == 503, "Authentication must precede sample lookup")
                return currentSample
            })
            XCTAssertEqual(lookedUp, Array(repeating: remote, count: expectedLookups))
            let split = try XCTUnwrap(response.range(of: FleetRequest.terminator))
            let header = try XCTUnwrap(String(data: response[..<split.lowerBound], encoding: .ascii))
            let body = response[split.upperBound...]
            XCTAssertTrue(header.hasPrefix("HTTP/1.1 \(code) "))
            XCTAssertTrue(header.contains("\r\nContent-Length: \(body.count)\r\n"))
            XCTAssertTrue(header.contains("\r\nContent-Type: application/json\r\n"))
            XCTAssertTrue(header.contains("\r\nCache-Control: no-store\r\n"))
            XCTAssertTrue(header.components(separatedBy: "\r\n").contains("Connection: close"))
            XCTAssertFalse(header.lowercased().contains("transfer-encoding"))
            XCTAssertFalse(header.lowercased().contains("access-control"))
            XCTAssertLessThanOrEqual(response.count, 4096)
            if code == 200 {
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(json["slot_count"] as? Int, 1)
            } else {
                XCTAssertTrue(body.isEmpty)
            }
        }
    }
}
