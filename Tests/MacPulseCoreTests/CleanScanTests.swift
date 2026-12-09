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
            XCTAssertEqual(models.count, 3)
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
