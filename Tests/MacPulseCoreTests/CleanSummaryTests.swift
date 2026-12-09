import Foundation
import MCP
import XCTest
@testable import MacPulseCore
@testable import macpulse_mcp

final class CleanSummaryTests: XCTestCase {
    func testMissingFreshPartialStaleAndMalformed() throws {
        let fixture = try CleanFixture()
        XCTAssertEqual(CleanSummary.read(in: fixture.support).status, .noScan)
        let now = Date(timeIntervalSince1970: 1_000_000)
        var coverage = CleanCoverage()
        coverage.rootsScanned = 1
        let volume = VolumeAccounting(disk: .init(freeBytes: 10, totalBytes: 20))
        let fresh = CleanSummary(snapshot: .init(scannedAt: now, coverage: coverage, volume: volume))
        try fresh.publish(in: fixture.support)
        XCTAssertEqual(CleanSummary.read(in: fixture.support, now: now).status, .fresh)
        coverage.reasons.insert(.permissionDenied)
        try CleanSummary(snapshot: .init(scannedAt: now, coverage: coverage, volume: volume)).publish(in: fixture.support)
        XCTAssertEqual(CleanSummary.read(in: fixture.support, now: now).status, .partial)
        let stale = CleanSummary.read(in: fixture.support, now: now + 31, maxAge: 30)
        XCTAssertEqual(stale.status, .stale)
        XCTAssertEqual(stale.snapshot?.coverage.partial, true)
        _ = try fixture.file("Support/Clean/scan-summary.json", "unparseable")
        XCTAssertEqual(CleanSummary.read(in: fixture.support).status, .unavailable)
    }

    func testSummaryReaderRefusesSymlinkAndDoesNotCreateMissingStore() throws {
        let fixture = try CleanFixture()
        _ = CleanSummary.read(in: fixture.support)
        let clean = fixture.support.appendingPathComponent("Clean")
        XCTAssertFalse(FileManager.default.fileExists(atPath: clean.path))
        try FileManager.default.createSymbolicLink(at: clean, withDestinationURL: fixture.trash)
        XCTAssertEqual(CleanSummary.read(in: fixture.support).status, .unavailable)
    }

    func testMCPRejectsUnknownAndMalformedArguments() async throws {
        let fixture = try CleanFixture()
        let tools = AgentTools(directory: fixture.support)
        for arguments: [String: Value] in [
            ["path": "/"], ["category": "all"], ["max_age_seconds": .double(300.5)],
            ["max_age_seconds": "300"], ["max_age_seconds": 29], ["max_age_seconds": 86_401]
        ] {
            let result = await tools.call(.init(name: "reclaimable_space", arguments: arguments))
            XCTAssertEqual(result.isError, true)
        }
        let result = await tools.call(.init(name: "reclaimable_space", arguments: ["category": "developer"]))
        XCTAssertEqual(result.structuredContent?.objectValue?["status"]?.stringValue, "no_scan")
        XCTAssertEqual(AgentTools.definitions.first { $0.name == "reclaimable_space" }?.annotations.readOnlyHint, true)
    }
}
