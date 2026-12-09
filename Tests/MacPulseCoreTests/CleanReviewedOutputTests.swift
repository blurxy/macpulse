import Darwin
import Foundation
import XCTest
@testable import MacPulseCore
@testable import macpulse_mcp

final class CleanReviewedOutputTests: XCTestCase {
    private let hub = ".cache/huggingface/hub"
    private let blobHash = String(repeating: "a", count: 64)
    private let worktree = ".t3/worktrees/example/checkout"
    private let old = Date(timeIntervalSinceNow: -2 * 86_400)

    func testSharedAndPrivateOrphansWithCompanionsAndMCP() async throws {
        let fixture = try CleanFixture()
        let shared = try blob(fixture, entry: "blobs/aa/" + blobHash)
        let lock = try blob(fixture, entry: "blobs/aa/" + blobHash + ".lock")
        let refs = try blob(fixture, entry: "blobs/aa/" + blobHash + ".refs")
        let orphanSidecar = try blob(fixture, entry: "blobs/aa/" + String(repeating: "a", count: 63) + "b.lock")
        let privateBlob = try blob(fixture, entry: "models--example--private/blobs/" + blobHash)
        let privateDatasetBlob = try blob(fixture, entry: "datasets--example/blobs/" + blobHash)
        _ = try fixture.file(hub + "/models--example--private/refs/main", String(repeating: "b", count: 40))
        let build = try makeWorktree(fixture)

        let scan = try await scan(fixture)
        let sharedRow = try row(at: shared, in: scan)
        XCTAssertEqual(sharedRow.category, .aiModels)
        XCTAssertTrue(sharedRow.qualifiesForLiveMove)
        XCTAssertEqual(sharedRow.originalPaths, [lock, refs, shared])
        XCTAssertTrue(try row(at: privateBlob, in: scan).qualifiesForLiveMove)
        XCTAssertTrue(try row(at: privateDatasetBlob, in: scan).qualifiesForLiveMove)
        XCTAssertFalse(scan.candidates.contains { $0.url == orphanSidecar })
        XCTAssertTrue(try row(at: build, in: scan).qualifiesForLiveMove)
        try CleanSummary(snapshot: scan).publish(in: fixture.support)
        let tools = AgentTools(directory: fixture.support)
        let estimate = await tools.call(.init(name: "reclaimable_space", arguments: ["category": "ai_models"]))
        let review = await tools.call(.init(name: "clean_review", arguments: ["area": "storage"]))
        for (result, expected) in [(estimate, [CleanRuleID.hubOrphan]), (review, [.hubOrphan, .worktreeBuild])] {
            XCTAssertNotEqual(result.isError, true)
            let categories = try XCTUnwrap(result.structuredContent?.objectValue?["categories"]?.arrayValue)
            for rule in expected {
                let category = try XCTUnwrap(categories.first { $0.objectValue?["category"]?.stringValue == rule.category.rawValue })
                let bytes = category.objectValue?["reclaimable_by_rule"]?.objectValue?[rule.rawValue]?.intValue
                XCTAssertEqual(bytes, scan.reclaimableByRule[rule.rawValue].map(Int.init))
                XCTAssertGreaterThan(bytes ?? 0, 0)
            }
            XCTAssertFalse(String(describing: result.structuredContent).contains(fixture.root.path))
        }

        let selected = try fixture.reviewed([sharedRow, row(at: build, in: scan)])
        let catalog = try self.catalog(fixture)
        for object in selected.rows.flatMap(\.objects) { XCTAssertNoThrow(try catalog.recheck(object)) }
        let executor = fixture.executor()
        let outcome = try await executor.move(selected)
        XCTAssertEqual(outcome.moved, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(worktree + "/source.txt").path))
        let restored = try await executor.restore(transaction: outcome.id)
        XCTAssertEqual(restored.restored, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.path))
    }

    func testHubKeepsCrossRepoReferencesRecentFilesOpenFilesAndDownloads() async throws {
        let fixture = try CleanFixture()
        let referenced = try blob(fixture, entry: "blobs/aa/" + blobHash)
        let recent = try blob(fixture, entry: "blobs/bb/" + String(repeating: "b", count: 64), old: false)
        let open = try blob(fixture, entry: "models--example--private/blobs/" + blobHash)
        let openCompanion = try blob(fixture, entry: "models--example--private/blobs/" + blobHash + ".lock")
        let downloading = try blob(fixture, entry: "blobs/cc/" + String(repeating: "c", count: 64))
        let incomplete = try blob(fixture, entry: "blobs/cc/" + downloading.lastPathComponent + ".incomplete")
        let alias = fixture.root.appendingPathComponent(hub + "/models--example--shared/blobs/" + blobHash)
        try fixture.mkdir(alias.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "../../blobs/aa/" + blobHash)
        try link(fixture, path: "datasets--example--reference/snapshots/revision/nested/weights",
                 target: "../../../../models--example--shared/blobs/" + blobHash)

        let scan = try await scan(fixture, open: [openCompanion.path])
        for (file, reason) in [(referenced, "snapshot uses"), (recent, "last 24 hours"),
                               (open, "companion file open"), (downloading, "incomplete download")] {
            let item = try row(at: file, in: scan)
            XCTAssertFalse(item.selectable)
            XCTAssertTrue(item.evidence.contains(reason), item.evidence)
        }
        XCTAssertFalse(scan.candidates.contains { $0.url == incomplete })

        let openedPayload = try await self.scan(fixture, open: [open.path])
        XCTAssertTrue(try row(at: open, in: openedPayload).evidence.contains("open"))
    }

    func testHubKeepsEverythingWhenSnapshotDirectoryCannotBeRead() async throws {
        let fixture = try CleanFixture()
        let shared = try blob(fixture, entry: "blobs/aa/" + blobHash)
        let inaccessible = fixture.root.appendingPathComponent(hub + "/models--example--unreadable/snapshots")
        try fixture.mkdir(inaccessible)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: inaccessible.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inaccessible.path) }

        let scan = try await scan(fixture)
        XCTAssertNil(scan.reclaimableByRule[CleanRuleID.hubOrphan.rawValue])
        XCTAssertFalse(scan.candidates.contains { $0.url == shared && $0.selectable })
        XCTAssertTrue(scan.candidates.contains { !$0.selectable && $0.evidence.contains("could not check every model snapshot") })
    }

    func testHubKeepsOrphanDuringGPUSlotAndRevalidatesNewSnapshotLinks() async throws {
        let fixture = try CleanFixture()
        let shared = try blob(fixture, entry: "blobs/aa/" + blobHash)
        let slot = SlotStore(directory: fixture.support)
        guard case .held(let hold) = try slot.claim(kind: .gpuModel, reason: "Fixture", agent: "Tests", minutes: 1)
        else { return XCTFail("Could not reserve fixture slot") }
        let held = try await scan(fixture)
        XCTAssertTrue(try row(at: shared, in: held).evidence.contains("model slot"))
        _ = try slot.release(hold.id)
        let reviewed = try await scan(fixture)
        let object = try XCTUnwrap(row(at: shared, in: reviewed).objects.first)
        try link(fixture, path: "models--example--later/snapshots/revision/weights", target: "../../../blobs/aa/" + blobHash)
        let catalog = try self.catalog(fixture)
        XCTAssertThrowsError(try catalog.recheck(object))
    }

    func testWorktreeKeepsRecentActiveOpenDirtyAndTrackedBuilds() async throws {
        let fixture = try CleanFixture()
        let build = try makeWorktree(fixture)
        let recent = try fixture.file(worktree + "/build/output").deletingLastPathComponent()
        let work = build.deletingLastPathComponent()
        let cwd = URL(fileURLWithPath: "/System/Volumes/Data" + work.appendingPathComponent("source").path)
        var checked = try await scan(fixture)
        XCTAssertTrue(try row(at: recent, in: checked).evidence.contains("last 24 hours"))
        XCTAssertTrue(try row(at: build, in: checked).selectable)

        checked = try await scan(fixture, cwd: cwd.path)
        XCTAssertTrue(try row(at: build, in: checked).evidence.contains("build process is active"))
        checked = try await scan(fixture, cwd: work.path + "-different")
        XCTAssertTrue(try row(at: build, in: checked).selectable)
        checked = try await scan(fixture, open: [build.path])
        XCTAssertTrue(try row(at: build, in: checked).evidence.contains("files open"))

        let selected = try await scan(fixture)
        let object = try XCTUnwrap(row(at: build, in: selected).objects.first)
        _ = try fixture.file(worktree + "/source.txt", "edited")
        checked = try await scan(fixture)
        XCTAssertTrue(try row(at: build, in: checked).evidence.contains("uncommitted changes"))
        XCTAssertFalse(try row(at: recent, in: checked).selectable)
        XCTAssertThrowsError(try catalog(fixture).recheck(object))

        try git(fixture, ["-C", work.path, "checkout", "--", "source.txt"])
        try git(fixture, ["-C", work.path, "add", "-f", ".build/output"])
        try git(fixture, ["-C", work.path, "commit", "-m", "Track a file under build"])
        checked = try await scan(fixture)
        XCTAssertTrue(try row(at: build, in: checked).evidence.contains("Git tracks files"))
    }

    func testWorktreeKeepsNestedRepositoriesButAllowsBuildSymlinks() async throws {
        let fixture = try CleanFixture()
        let build = try makeWorktree(fixture)
        try FileManager.default.createSymbolicLink(atPath: build.appendingPathComponent("latest").path, withDestinationPath: "output")
        try age(build)
        let scanWithLink = try await scan(fixture)
        XCTAssertTrue(try row(at: build, in: scanWithLink).selectable)

        let nested = build.appendingPathComponent("nested")
        try fixture.mkdir(nested)
        try git(fixture, ["init", nested.path])
        try age(build)
        let scanWithRepo = try await scan(fixture)
        XCTAssertFalse(try row(at: build, in: scanWithRepo).selectable)
        XCTAssertTrue(try row(at: build, in: scanWithRepo).evidence.contains("could not verify"))
    }

    private func age(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }

    private func blob(_ fixture: CleanFixture, entry: String, old: Bool = true) throws -> URL {
        let file = try fixture.file(hub + "/" + entry)
        if old { try age(file) }
        return file
    }

    private func link(_ fixture: CleanFixture, path: String, target: String) throws {
        let link = fixture.root.appendingPathComponent(hub + "/" + path)
        try fixture.mkdir(link.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
    }

    private func makeWorktree(_ fixture: CleanFixture) throws -> URL {
        let source = fixture.root.appendingPathComponent("repository")
        _ = try fixture.file("repository/.gitignore", "/.build/\n/build/\n")
        _ = try fixture.file("repository/source.txt")
        try git(fixture, ["init", source.path])
        try git(fixture, ["-C", source.path, "add", "--", ".gitignore", "source.txt"])
        try git(fixture, ["-C", source.path, "commit", "-m", "Fixture sources"])
        let work = fixture.root.appendingPathComponent(worktree)
        try git(fixture, ["-C", source.path, "worktree", "add", "--detach", work.path])
        let build = try fixture.file(worktree + "/.build/output").deletingLastPathComponent()
        try age(build)
        return build
    }

    private func git(_ fixture: CleanFixture, _ arguments: [String]) throws {
        let result = CleanCommandRunner.system("/usr/bin/git",
            ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments,
            home: fixture.root, timeout: 5)
        XCTAssertTrue(result.succeeded, result.text)
        if !result.succeeded { throw CleanFailure.unavailable }
    }

    private func row(at url: URL, in snapshot: ScanSnapshot) throws -> CleanCandidate {
        try XCTUnwrap(snapshot.candidates.first { $0.url.path == url.path }, "Missing \(url.lastPathComponent) review row")
    }

    private func catalog(_ fixture: CleanFixture) throws -> CleanCatalog {
        try .init(policy: CleanPolicy(home: fixture.root), directory: fixture.support, commands: commands(fixture), environment: [:])
    }

    private func scan(_ fixture: CleanFixture, open: Set<String> = [], cwd: String? = nil) async throws -> ScanSnapshot {
        try await CleanScanner(home: fixture.root, directory: fixture.support,
                               commands: commands(fixture, open: open, cwd: cwd), environment: [:]).scan()
    }

    private func commands(_ fixture: CleanFixture, open: Set<String> = [], cwd: String? = nil) -> CleanCommandRunner {
        let baseline = fixture.commands()
        return CleanCommandRunner { program, args, environment, timeout, limit in
            if program == "/usr/bin/git" {
                return CleanCommandRunner.system(program, args, home: fixture.root, environment: environment,
                                                 timeout: timeout, limit: limit)
            }
            if program == "/usr/sbin/lsof" {
                if args.contains("cwd"), let cwd {
                    return .init(status: 0, output: Data("p123\0\nfcwd\0n\(cwd)\0\n".utf8))
                }
                if let path = args.last, open.contains(path), args.contains("--") || args.contains("+D") {
                    return .init(status: 0, output: Data("p123\nn\(path)\n".utf8))
                }
                return .init(status: 1)
            }
            return baseline(program, args, home: fixture.root, environment: environment, timeout: timeout, limit: limit)
        }
    }
}
