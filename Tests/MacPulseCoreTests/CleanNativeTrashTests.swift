import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class CleanNativeTrashTests: XCTestCase {
    func testNativeTrashAndRecovery() async throws {
        guard ProcessInfo.processInfo.environment["MACPULSE_QUALIFY_TRASH"] == "1" else {
            throw XCTSkip("Set MACPULSE_QUALIFY_TRASH=1 to qualify the native adapter on generated files.")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let native = CleanTrash.system(home: home)
        // Never send a fixture to Trash unless the same process can verify and
        // recover it by descriptor. This preflight requests no permissions.
        let trash = try CleanDirectory.open(native.root, searchOnly: true)
        try trash.requirePrivate()
        let cache = try CleanDirectory.open(home.appendingPathComponent("Library/Caches"))
            .makeDirectory("MacPulseCleanQualification", allowExisting: true)
        try cache.requirePrivate()
        let cacheURL = home.appendingPathComponent("Library/Caches/MacPulseCleanQualification")
        for base: URL? in [nil, cacheURL] {
            let fixture = try CleanFixture(under: base)
            let identity = try CleanDirectory.open(fixture.root).identity()
            let trashIdentity = try trash.identity()
            XCTAssertEqual(trashIdentity.inode.device, identity.inode.device)
            guard trashIdentity.inode.device == identity.inode.device else { throw CleanFailure.wrongVolume }
            try await roundTrip(fixture, native: native)
            try await interrupted(fixture, native: native)
            try await lostReceipt(fixture, native: native)
            try await competing(fixture, native: native)
        }
    }

    private func roundTrip(_ fixture: CleanFixture, native: CleanTrash) async throws {
        let name = UUID().uuidString
        let log = "Library/Logs/com.example.qualification/\(name).log.1"
        let logURL = try fixture.file(log)
        let repo = ".cache/huggingface/hub/models--qualification--\(name)"
        let blob = String(repeating: "b", count: 64)
        let weight = try fixture.hubRepository(repo)
        let samples = [(try fixture.object(log), logURL, ""),
                       (try fixture.object(repo, rule: .huggingFace), weight, "blobs/" + blob)]
        let receipts = NativeTrashReceipts()
        let executor = executor(fixture, native: native, receipts: receipts)
        defer { receipts.removeGenerated(in: native.root) }
        for (object, payload, suffix) in samples {
            let hash = try checksum(payload)
            let selection = try fixture.reviewed([fixture.row([object])])
            let result = try await executor.move(selection)
            XCTAssertEqual(result.moved, 1, result.messages.joined(separator: "\n"))
            let moved = try XCTUnwrap(receipts.latest)
            let movedPayload = suffix.isEmpty ? moved.url : moved.url.appendingPathComponent(suffix)
            XCTAssertEqual(try checksum(movedPayload), hash)
            XCTAssertEqual(try identity(moved.url).inode, object.stamp.identity.inode)

            if object.rule == .appLog {
                try Data("replacement".utf8).write(to: logURL, options: .withoutOverwriting)
                let conflict = try await executor.restore(transaction: result.id)
                XCTAssertEqual(conflict.refused, 1)
                XCTAssertEqual(try Data(contentsOf: logURL), Data("replacement".utf8))
                try FileManager.default.removeItem(at: logURL)

                let parent = logURL.deletingLastPathComponent()
                let renamedParent = parent.deletingLastPathComponent().appendingPathComponent(name)
                try FileManager.default.moveItem(at: parent, to: renamedParent)
                try fixture.mkdir(parent)
                let replaced = try await executor.restore(transaction: result.id)
                XCTAssertEqual(replaced.refused, 1)
                try FileManager.default.removeItem(at: parent)
                try FileManager.default.moveItem(at: renamedParent, to: parent)
            }

            let restored = try await executor.restore(transaction: result.id)
            XCTAssertEqual(restored.restored, 1, restored.messages.joined(separator: "\n"))
            XCTAssertEqual(try identity(object.location.url).inode, object.stamp.identity.inode)
            XCTAssertEqual(try checksum(payload), hash)
            XCTAssertFalse(FileManager.default.fileExists(atPath: moved.url.path))
        }

        let absent = try fixture.object(log)
        let result = try await executor.move(fixture.reviewed([fixture.row([absent])]))
        XCTAssertEqual(result.moved, 1, result.messages.joined(separator: "\n"))
        let exact = try XCTUnwrap(receipts.latest)
        try exact.remove(in: native.root)
        let missing = try await executor.restore(transaction: result.id)
        XCTAssertEqual(missing.refused, 1)
    }

    private func interrupted(_ fixture: CleanFixture, native: CleanTrash) async throws {
        for point: CleanExecutor.Checkpoint in [.intent, .staged, .trashed, .restored] {
            let path = "Library/Logs/com.example.interrupt/\(UUID().uuidString).log.1"
            let original = try fixture.file(path)
            let object = try fixture.object(path)
            let selection = try fixture.reviewed([fixture.row([object])])
            let receipts = NativeTrashReceipts()
            defer { receipts.removeGenerated(in: native.root) }
            let before = try checksum(original)
            let crash = executor(fixture, native: native, receipts: receipts) {
                if $0 == point { throw CleanExecutor.Interrupted() }
            }
            do {
                let result = try await crash.move(selection)
                if point == .restored { _ = try await crash.restore(transaction: result.id) }
                XCTFail("The interruption was not reached.")
            } catch is CleanExecutor.Interrupted {}
            let restarted = executor(fixture, native: native, receipts: receipts)
            try await restarted.recoverIfNeeded()
            if point == .trashed {
                let activity = try XCTUnwrap(CleanRecords(directory: fixture.support).activity()
                    .first { $0.canRestore && $0.name == object.location.name })
                let result = try await restarted.restore(item: activity.id)
                XCTAssertEqual(result.restored, 1)
            }
            XCTAssertEqual(try checksum(original), before)
            XCTAssertEqual(try identity(original).inode, object.stamp.identity.inode)
        }
    }

    private func lostReceipt(_ fixture: CleanFixture, native: CleanTrash) async throws {
        let path = "Library/Logs/com.example.interrupt/\(UUID().uuidString).log.1"
        let original = try fixture.file(path)
        let object = try fixture.object(path)
        let selection = try fixture.reviewed([fixture.row([object])])
        let receipts = NativeTrashReceipts()
        defer { receipts.removeGenerated(in: native.root) }
        let crash = executor(fixture, native: native, receipts: receipts, loseReceipt: true)
        do {
            _ = try await crash.move(selection)
            XCTFail("The interruption before the receipt was not reached.")
        } catch is CleanExecutor.Interrupted {}

        let restarted = executor(fixture, native: native, receipts: receipts)
        try await restarted.recoverIfNeeded()
        let activity = try XCTUnwrap(CleanRecords(directory: fixture.support).activity()
            .first { $0.name == object.location.name })
        XCTAssertFalse(activity.canRestore)
        XCTAssertEqual(activity.detail, "Find it in Trash (Put Back).")
        let restore = try await restarted.restore(item: activity.id)
        XCTAssertEqual(restore.refused, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        let receipt = try XCTUnwrap(receipts.latest)
        XCTAssertEqual(try identity(receipt.url).inode, object.stamp.identity.inode)
        try FileManager.default.moveItem(at: receipt.url, to: original)
        try await restarted.recoverIfNeeded()
        XCTAssertFalse(try CleanRecords(directory: fixture.support).activity().contains { $0.id == activity.id })
    }

    private func competing(_ fixture: CleanFixture, native: CleanTrash) async throws {
        let path = "Library/Logs/com.example.concurrent/\(UUID().uuidString).log.1"
        let original = try fixture.file(path)
        let object = try fixture.object(path)
        let selection = try fixture.reviewed([fixture.row([object])])
        let receipts = NativeTrashReceipts()
        defer { receipts.removeGenerated(in: native.root) }
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let first = executor(fixture, native: native, receipts: receipts) {
            if $0 == .intent {
                entered.signal()
                guard proceed.wait(timeout: .now() + 5) == .success else { throw CleanFailure.unavailable }
            }
        }
        let contender = executor(fixture, native: native, receipts: receipts)
        let run = Task { try await first.move(selection) }
        defer { proceed.signal() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        do {
            _ = try await contender.move(selection)
            XCTFail("The competing executor acquired the mutation lock.")
        } catch CleanFailure.locked {}
        proceed.signal()
        let result = try await run.value
        XCTAssertEqual(result.moved, 1, result.messages.joined(separator: "\n"))
        let restore = try await contender.restore(transaction: result.id)
        XCTAssertEqual(restore.restored, 1)
        XCTAssertEqual(try identity(original).inode, object.stamp.identity.inode)
    }

    private func executor(_ fixture: CleanFixture, native: CleanTrash, receipts: NativeTrashReceipts,
                          loseReceipt: Bool = false,
                          checkpoint: (@Sendable (CleanExecutor.Checkpoint) throws -> Void)? = nil) -> CleanExecutor {
        CleanExecutor(directory: fixture.support, home: fixture.root, trash: .init(root: native.root) { source in
            let original = try identity(source)
            let returned = try native.move(source)
            receipts.record(.init(url: returned, inode: original.inode))
            if loseReceipt { throw CleanExecutor.Interrupted() }
            return returned
        }, checkpoint: checkpoint, validation: { _ in })
    }
}

private func identity(_ url: URL) throws -> CleanPathIdentity {
    try CleanDirectory.open(url.deletingLastPathComponent(), searchOnly: true).identity(url.lastPathComponent)
}

private func checksum(_ url: URL) throws -> SHA256.Digest {
    SHA256.hash(data: try Data(contentsOf: url))
}

private final class NativeTrashReceipts: @unchecked Sendable {
    struct Receipt {
        let url: URL
        let inode: CleanInode

        func remove(in root: URL) throws {
            guard url.deletingLastPathComponent().path == root.path else { throw CleanFailure.forbidden }
            let parent = try CleanDirectory.open(root, searchOnly: true)
            guard try parent.has(url.lastPathComponent) else { return }
            guard try parent.identity(url.lastPathComponent).inode == inode else { throw CleanFailure.changed }
            try FileManager.default.removeItem(at: url)
        }
    }

    private let lock = NSLock()
    private var receipts: [Receipt] = []
    var latest: Receipt? { lock.withLock { receipts.last } }

    func record(_ receipt: Receipt) { lock.withLock { receipts.append(receipt) } }

    func removeGenerated(in root: URL) {
        for receipt in lock.withLock({ receipts }) {
            do { try receipt.remove(in: root) }
            catch { XCTFail("A returned qualification item could not be safely removed.") }
        }
    }
}
