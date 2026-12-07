import Foundation
import XCTest
@testable import MacPulseCore

final class DiskSpaceTests: XCTestCase {
    private func disk(_ gb: Double) -> DiskSpace {
        DiskSpace(freeBytes: Int64(gb * 1_000_000_000), totalBytes: 500_000_000_000)
    }

    func testWarnsOncePerDropAndRearmsAfterRecovery() {
        var watch = DiskWatch()
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(watch.update(disk(20), thresholdGB: 10, at: start))
        XCTAssertTrue(watch.update(disk(7), thresholdGB: 10, at: start + 60))
        XCTAssertFalse(watch.update(disk(6), thresholdGB: 10, at: start + 120))
        // Recovering only to just above the threshold does not re-arm (hysteresis).
        XCTAssertFalse(watch.update(disk(10.5), thresholdGB: 10, at: start + 7_200))
        XCTAssertFalse(watch.update(disk(9), thresholdGB: 10, at: start + 7_260))
        // A real recovery re-arms, and a later drop warns again once the cooldown has passed.
        XCTAssertFalse(watch.update(disk(12), thresholdGB: 10, at: start + 7_320))
        XCTAssertTrue(watch.update(disk(8), thresholdGB: 10, at: start + 7_380))
    }

    func testCooldownCoversRestartWhileStillLow() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var restarted = DiskWatch(lastAlert: start)
        XCTAssertFalse(restarted.update(disk(6), thresholdGB: 10, at: start + 600))
        XCTAssertTrue(restarted.update(disk(6), thresholdGB: 10, at: start + DiskWatch.cooldown + 1))
    }

    func testZeroThresholdTurnsWarningOff() {
        var watch = DiskWatch()
        XCTAssertFalse(watch.update(disk(1), thresholdGB: 0, at: .now))
        XCTAssertFalse(disk(1).isLow(thresholdGB: 0))
    }

    func testReadsHomeVolume() throws {
        let space = try XCTUnwrap(DiskSpace.read())
        XCTAssertGreaterThan(space.totalBytes, 0)
        XCTAssertLessThanOrEqual(space.freeBytes, space.totalBytes)
    }

    func testExistingConfigWithoutDiskKeyLoadsAndRejectsOutOfRange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try Data(#"{"powerW":55,"alert":"redOnly","offload":{"name":"Box","sshHost":"user@box","shell":"posix"}}"#.utf8).write(to: url)
        let config = try Configuration.load(from: url)
        XCTAssertEqual(config.diskFreeAlertGB, 10)
        XCTAssertEqual(config.alert, .redOnly)
        XCTAssertEqual(config.offload?.sshHost, "user@box")
        try Data(#"{"diskFreeAlertGB":-1}"#.utf8).write(to: url)
        XCTAssertThrowsError(try Configuration.load(from: url))
    }
}
