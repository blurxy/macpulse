import Foundation
import XCTest
@testable import MacPulseCore

final class CleanExecutorTests: XCTestCase {
    private let log = "Library/Logs/com.example.app/output.log.1"

    func testJournalUsesReturnedTrashNameAndRestoresAfterReopen() async throws {
        let fixture = try CleanFixture()
        let original = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        let result = try await fixture.executor().move(reviewed)
        XCTAssertEqual(result.moved, 1, result.messages.joined(separator: "\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let returned = fixture.trash.appendingPathComponent("returned-output.log.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: returned.path))
        let rows = try CleanRecords(directory: fixture.support).activity()
        XCTAssertEqual(rows.filter(\.canRestore).count, 1)

        let restore = try await fixture.executor().restore(transaction: result.id)
        XCTAssertEqual(restore.restored, 1)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: returned.path))
    }

    func testRestoreNeverOverwritesNewFile() async throws {
        let fixture = try CleanFixture()
        let original = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        let executor = fixture.executor()
        let result = try await executor.move(reviewed)
        try Data("new".utf8).write(to: original)
        let restore = try await executor.restore(transaction: result.id)
        XCTAssertEqual(restore.refused, 1)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.trash.appendingPathComponent("returned-output.log.1").path))
    }

    func testChangedPreviewIsNotMoved() async throws {
        let fixture = try CleanFixture()
        let url = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        try Data("replacement".utf8).write(to: url, options: .atomic)
        let result = try await fixture.executor().move(reviewed)
        XCTAssertEqual(result.moved, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "replacement")
    }

    func testRestoreFailureBeforeTrashKeepsOriginal() async throws {
        let fixture = try CleanFixture()
        let url = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        let executor = fixture.executor { _, _ in throw CleanFailure.unavailable }
        let result = try await executor.move(reviewed)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "fixture")
    }

    func testRecoveryLeavesUnrecordedTrashResultForPutBack() async throws {
        let fixture = try CleanFixture()
        let url = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        let firstRun = fixture.executor { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            throw CleanFailure.unavailable
        }
        let result = try await firstRun.move(reviewed)
        XCTAssertEqual(result.failed, 1)
        let nextRun = fixture.executor()
        try await nextRun.recoverIfNeeded()
        let activity = try XCTUnwrap(CleanRecords(directory: fixture.support).activity()
            .first { $0.transaction == result.id })
        XCTAssertFalse(activity.canRestore)
        XCTAssertEqual(activity.detail, "Find it in Trash (Put Back).")
        let restore = try await nextRun.restore(transaction: result.id)
        XCTAssertEqual(restore.refused, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // Simulate Finder's Put Back and verify the same source identity clears recovery.
        let target = fixture.trash.appendingPathComponent("returned-output.log.1")
        try FileManager.default.moveItem(at: target, to: url)
        try await nextRun.recoverIfNeeded()
        XCTAssertFalse(try CleanRecords(directory: fixture.support).activity().contains { $0.id == activity.id })
    }

    func testGroupRollsBackCompletedObjectWhenLaterMoveFails() async throws {
        let fixture = try CleanFixture()
        let first = try fixture.file(log)
        let secondPath = "Library/Logs/com.example.app/output.log.2"
        let second = try fixture.file(secondPath)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log), fixture.object(secondPath)])])
        let executor = fixture.executor { source, target in
            if source.lastPathComponent == "output.log.2" { throw CleanFailure.unavailable }
            try FileManager.default.moveItem(at: source, to: target)
            return target
        }
        let result = try await executor.move(reviewed)
        XCTAssertEqual(result.moved, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testExistingInvalidJournalStopsBeforeAnyMove() async throws {
        let fixture = try CleanFixture()
        let original = try fixture.file(log)
        let reviewed = try fixture.reviewed([fixture.row([fixture.object(log)])])
        _ = try fixture.file("Support/Clean/journal.jsonl", "interrupted")
        do {
            _ = try await fixture.executor().move(reviewed)
            XCTFail("Invalid journal accepted")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    }
}
