import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class CleanScanTests: XCTestCase {
    func testScanAccountsForSparseAndHardLinkedFilesOnce() async throws {
        let fixture = try CleanFixture()
        let url = try fixture.file("Library/Caches/fixture/file")
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 80_000_000)
        try file.close()
        let second = url.deletingLastPathComponent().appendingPathComponent("second")
        try FileManager.default.linkItem(at: url, to: second)
        _ = try fixture.file("Library/Caches/fixture/Hidden.photoslibrary/protected")
        let scan = try await CleanScanner(home: fixture.root, directory: fixture.support,
                                         commands: fixture.commands(), environment: [:]).scan()
        let row = try XCTUnwrap(scan.map.first { $0.title == "User caches" })
        XCTAssertEqual(scan.detailedMappedBytes(in: .systemData), row.size.allocated)
        XCTAssertEqual(row.size.logical, 80_000_000)
        XCTAssertLessThan(row.size.allocated, row.size.logical)
        XCTAssertLessThan(row.size.exclusive, row.size.allocated)
        XCTAssertEqual(scan.candidateBytes, 0)
    }

    func testPartialScanCanContinueWithoutSelectingUncheckedItems() async throws {
        let fixture = try CleanFixture()
        _ = try fixture.file("Library/Caches/fixture/sample")
        let scanner = CleanScanner(home: fixture.root, directory: fixture.support, commands: fixture.commands(), environment: [:])
        let first = try await scanner.scan(budget: 0)
        XCTAssertTrue(first.canContinue)
        XCTAssertTrue(first.coverage.partial)
        XCTAssertTrue(first.candidates.isEmpty)
        let second = try await scanner.scan(continuing: true)
        XCTAssertFalse(second.canContinue)
        XCTAssertTrue(second.map.contains { $0.title == "User caches" })
    }

    func testCancelledScanResumesTheExistingMap() async throws {
        let fixture = try CleanFixture()
        _ = try fixture.file("Library/Caches/fixture/first", String(repeating: "a", count: 8_192))
        let scanner = CleanScanner(home: fixture.root, directory: fixture.support, commands: fixture.commands(), environment: [:])
        do {
            _ = try await scanner.scan { progress in
                if progress.area == "Reviewing cleanup rules" { withUnsafeCurrentTask { $0?.cancel() } }
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let paused = await scanner.hasCheckpoint
        XCTAssertTrue(paused)

        _ = try fixture.file("Library/Caches/fixture/second", String(repeating: "b", count: 1_048_576))
        let resumed = try await scanner.scan(continuing: true)
        let fresh = try await scanner.scan()
        XCTAssertFalse(resumed.canContinue)
        XCTAssertGreaterThan(fresh.volume.mappedBytes, resumed.volume.mappedBytes)
        XCTAssertEqual(resumed.candidateBytes, resumed.reclaimableByRule.values.reduce(0, +))
    }

    func testBulkMapCountsHardlinksAcrossTreesAndLeavesPackagesAndSymlinksUnvisited() throws {
        let fixture = try CleanFixture()
        let original = try fixture.file("First/original", String(repeating: "x", count: 8_192))
        let other = fixture.root.appendingPathComponent("Second")
        try fixture.mkdir(other)
        for index in 0..<520 {
            try FileManager.default.linkItem(at: original, to: other.appendingPathComponent("link-\(index)"))
        }
        let kept = try fixture.file("Third/Hidden.app/contents", String(repeating: "a", count: 65_536))
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("symlink"), withDestinationURL: kept)
        let policy = try CleanPolicy(home: fixture.root)
        let walk = try CleanStorageReview(root: fixture.root, device: policy.device)
        while !walk.done { try walk.advance(until: .infinity, limit: 20) }
        let first = try XCTUnwrap(walk.children.first { $0.url.lastPathComponent == "First" })
        let second = try XCTUnwrap(walk.children.first { $0.url.lastPathComponent == "Second" })
        let third = try XCTUnwrap(walk.children.first { $0.url.lastPathComponent == "Third" })
        XCTAssertFalse(walk.incomplete)
        XCTAssertGreaterThan(walk.entries, 520)
        XCTAssertEqual(first.size.logical + second.size.logical, 8_192)
        XCTAssertEqual(third.size.logical, 0)
    }

    func testTrashMeasuresClosedPackagesAndCountsLinksBeforeHome() throws {
        let fixture = try CleanFixture()
        let url = try fixture.file("Fixture Trash/Discarded.app/contents", String(repeating: "x", count: 32_768))
        try FileManager.default.linkItem(at: url, to: fixture.root.appendingPathComponent("second-name"))
        let identity = try CleanDirectory.open(url.deletingLastPathComponent()).identity(url.lastPathComponent)
        let policy = try CleanPolicy(home: fixture.root)
        let hardlinks = CleanStorageReview.Hardlinks()
        let trash = try CleanStorageReview(root: fixture.trash, device: policy.device, scope: .trash, hardlinks: hardlinks)
        while !trash.done { try trash.advance(until: .infinity) }
        let home = try CleanStorageReview(root: fixture.root, device: policy.device, omitted: [fixture.trash.path], hardlinks: hardlinks)
        while !home.done { try home.advance(until: .infinity) }
        XCTAssertFalse(trash.incomplete)
        XCTAssertGreaterThanOrEqual(trash.size.allocated, identity.size.allocated)
        XCTAssertEqual(trash.size.logical, identity.size.logical)
        XCTAssertEqual(home.size.logical, 0)
    }

    func testUnknownAndActiveAIWeightsAreKeep() async throws {
        let fixture = try CleanFixture()
        let hf = ".cache/huggingface/hub/models--example--fixture"
        let hash = String(repeating: "a", count: 64)
        _ = try fixture.file(hf + "/blobs/" + hash, "weights")
        _ = try fixture.file(".lmstudio/models/example/fixture/local.gguf", "local import")
        _ = try fixture.file(".ollama/models/manifests/registry.ollama.ai/library/example/latest", "{\"unknown\":true}")
        let idle = try await CleanScanner(home: fixture.root, directory: fixture.support,
                                         commands: fixture.commands(), environment: [:]).scan()
        let active = try await CleanScanner(home: fixture.root, directory: fixture.support,
                                           commands: fixture.commands(active: "/bin/ollama"), environment: [:]).scan()
        for snapshot in [idle, active] {
            let models = snapshot.candidates.filter { $0.category == .aiModels }
            XCTAssertEqual(models.count, 4)
            XCTAssertTrue(models.contains { $0.url.lastPathComponent == hash && $0.evidence.contains("last 24 hours") })
            XCTAssertTrue(models.allSatisfy { $0.risk == .keep && !$0.selectable })
            XCTAssertEqual(snapshot.candidateBytes(in: .aiModels), 0)
        }
        XCTAssertTrue(active.candidates.contains { $0.owner == "Ollama" && $0.evidence.contains("active") })
    }

    func testCompleteHubDownloadRequiresClosedFilesAndNoGPUSlot() async throws {
        let fixture = try CleanFixture()
        let path = ".cache/huggingface/hub/models--example--fixture"
        let payload = try fixture.hubRepository(path)
        let scanner = CleanScanner(home: fixture.root, directory: fixture.support, environment: [:])
        let idle = try await scanner.scan()
        XCTAssertEqual(idle.candidates.filter(\.selectable).count, 1)

        let handle = try FileHandle(forReadingFrom: payload)
        let busy = try await scanner.scan()
        try handle.close()
        XCTAssertTrue(busy.candidates.contains { !$0.selectable && $0.evidence.contains("has this model open") })

        _ = try SlotStore(directory: fixture.support).claim(kind: .gpuModel, reason: "Fixture", agent: "Test")
        let held = try await scanner.scan()
        XCTAssertTrue(held.candidates.contains { !$0.selectable && $0.evidence.contains("GPU workload") })
    }

    func testCustomCacheRemainsReportOnly() async throws {
        let fixture = try CleanFixture()
        _ = try fixture.file("Alternate/models--example--fixture/local")
        let scan = try await CleanScanner(home: fixture.root, directory: fixture.support, commands: fixture.commands(),
                                          environment: ["HF_HUB_CACHE": fixture.root.appendingPathComponent("Alternate").path]).scan()
        XCTAssertTrue(scan.map.contains { $0.title == "Custom Hub cache" })
        XCTAssertTrue(scan.candidates.allSatisfy { !$0.selectable })
    }
}
