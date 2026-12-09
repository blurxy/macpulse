import Foundation
import XCTest
@testable import MacPulseCore

final class CleanV2Tests: XCTestCase {
    func testSharedHubBlobIsCountedOncePerRepoAndIsNotExclusiveAcrossRepos() throws {
        let fixture = try CleanFixture()
        let hub = ".cache/huggingface/hub/"
        let repoNames = ["models--example--first", "models--example--second"]
        let hash = String(repeating: "c", count: 64)
        let etag = String(repeating: "b", count: 64)
        let weight = try fixture.file(hub + "blobs/cc/" + hash, "Shared weights")
        _ = try fixture.file(hub + "blobs/.huggingface-shared-blobs", "1")
        let refs = try fixture.file(hub + "blobs/cc/" + hash + ".refs", repoNames.map { $0 + "/blobs/" + etag }.joined(separator: "\n"))
        for repo in repoNames {
            let old = try fixture.hubRepository(hub + repo)
            try FileManager.default.removeItem(at: old)
            try FileManager.default.createSymbolicLink(atPath: old.path, withDestinationPath: "../../blobs/cc/" + hash)
            let duplicate = old.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("snapshots/" + String(repeating: "a", count: 40) + "/copy")
            try FileManager.default.createSymbolicLink(atPath: duplicate.path, withDestinationPath: "../../blobs/" + etag)
        }
        let policy = try CleanPolicy(home: fixture.root)
        let location = CleanLocation(root: fixture.root, [".cache", "huggingface", "hub", repoNames[0]])
        let allocated = try XCTUnwrap(weight.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize)
        let both = try CleanHubCache.accounting(for: location, device: policy.device, deadline: .infinity)
        XCTAssertEqual(both.sharedBytes, Int64(allocated))
        XCTAssertEqual(both.exclusiveShared, 0)
        XCTAssertTrue(both.validReferences)
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent(hub + repoNames[1]))
        let remaining = try CleanHubCache.accounting(for: location, device: policy.device, deadline: .infinity)
        XCTAssertEqual(remaining.exclusiveShared, Int64(allocated))
        try FileManager.default.removeItem(at: refs)
        let unknown = try CleanHubCache.accounting(for: location, device: policy.device, deadline: .infinity)
        XCTAssertEqual(unknown.sharedBytes, Int64(allocated))
        XCTAssertEqual(unknown.exclusiveShared, 0)
        XCTAssertFalse(unknown.validReferences)
    }

    func testLargeReviewKeepsProtectedPathsViewOnlyAndMovesOnlyExplicitSelection() throws {
        let fixture = try CleanFixture()
        _ = try fixture.file("Movies/Example.mov")
        _ = try fixture.file("Downloads/Example.zip")
        _ = try fixture.file("Documents/Important.mov")
        _ = try fixture.file("Desktop/Important.zip")
        let policy = try CleanPolicy(home: fixture.root)
        let scanner = try CleanStorageReview(root: fixture.root, device: policy.device, collectLarge: true, largeThreshold: 0)
        while !scanner.done { try scanner.advance(until: .infinity) }
        let catalog = CleanCatalog(policy: policy, directory: fixture.support, commands: fixture.commands(), environment: [:], openPaths: [])
        let rows = scanner.review(catalog: catalog, deadline: .infinity)
        XCTAssertEqual(rows.filter(\.selectable).map(\.title).sorted(), ["Example.mov", "Example.zip"])
        XCTAssertEqual(rows.filter { !$0.selectable }.map(\.title).sorted(), ["Important.mov", "Important.zip"])
        let snapshot = ScanSnapshot(coverage: .init(), volume: .init(disk: nil), largeFiles: rows)
        XCTAssertThrowsError(try ReviewedSelection(snapshot: snapshot, selected: []))
        XCTAssertThrowsError(try ReviewedSelection(snapshot: snapshot, selected: Set(rows.map(\.id))))
    }

    func testTrashPurgeUnlinksSymlinkWithoutFollowingItsTarget() throws {
        let fixture = try CleanFixture()
        let kept = try fixture.file("Outside/keep")
        let child = try fixture.file("Fixture Trash/example/nested")
        try FileManager.default.createSymbolicLink(at: child.deletingLastPathComponent().appendingPathComponent("link"),
                                                   withDestinationURL: kept)
        let trash = try CleanDirectory.open(fixture.trash)
        let identity = try trash.identity("example")
        try CleanExecutor.purgeTrashItem("example", from: trash, device: identity.inode.device, depth: 0, expected: identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: child.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testPackageCleanupUsesOnlyTheSelectedToolAfterCheckingItsCache() throws {
        let fixture = try CleanFixture()
        let cases: [(CleanNativeAction.Tool, String, [String], [String])] = [
            (.brew, "Library/Caches/Homebrew", ["--cache"], ["cleanup", "-s"]),
            (.uv, ".cache/uv", ["cache", "dir"], ["cache", "prune"]),
            (.npm, ".npm/_cacache", ["config", "get", "cache"], ["cache", "clean", "--force"]),
            (.pnpm, "Library/pnpm/store", ["store", "path"], ["store", "prune"]),
            (.pip, "Library/Caches/pip", ["cache", "dir"], ["cache", "purge"])
        ]
        let policy = try CleanPolicy(home: fixture.root)
        for (tool, path, configArgs, cleanupArgs) in cases {
            _ = try fixture.file(path + "/sample")
            let root = CleanLocation(root: fixture.root, path.split(separator: "/").map(String.init))
            let reportedPath: URL
            switch tool {
            case .npm: reportedPath = root.url.deletingLastPathComponent()
            case .pnpm: reportedPath = root.url.appendingPathComponent("v10")
            default: reportedPath = root.url
            }
            let expectedCommand = expectation(description: tool.rawValue)
            let commands = CleanCommandRunner { program, arguments, _, _, _ in
                if program == "/bin/ps" { return .init(status: 0, output: Data("\(getuid()) /usr/bin/true\n".utf8)) }
                if program == "/usr/sbin/lsof" { return .init(status: 1) }
                if program == "/fixture/tool", arguments == configArgs {
                    return .init(status: 0, output: Data(reportedPath.path.utf8))
                }
                if program == "/fixture/tool", arguments == cleanupArgs {
                    expectedCommand.fulfill()
                    return .init(status: 0)
                }
                XCTFail("Unexpected command")
                return .init(status: 2)
            }
            let catalog = CleanCatalog(policy: policy, directory: fixture.support, commands: commands, environment: [:], openPaths: [])
            let cleaner = CleanNativeCleanup(catalog: catalog, executableOverride: { _ in "/fixture/tool" })
            let row = CleanMapRow(url: root.url, title: tool.rawValue, category: .developer,
                                  size: .init(allocated: 4096, logical: 4096, exclusive: 4096), entries: 2, partial: false)
            let candidate = try XCTUnwrap(cleaner.package(root, map: row, state: catalog.context()))
            let action = try XCTUnwrap(candidate.native)
            XCTAssertEqual(action.tool, tool)
            XCTAssertThrowsError(try cleaner.execute(action, confirmedAt: .now - 301))
            try cleaner.execute(action, confirmedAt: .now)
            wait(for: [expectedCommand], timeout: 0.1)
        }
    }

    func testSimulatorUsesInjectedCommandAndRefusesBootedDevice() throws {
        let fixture = try CleanFixture()
        let udid = UUID()
        let base = "Library/Developer/CoreSimulator/Devices"
        _ = try fixture.file(base + "/" + udid.uuidString + "/device.plist")
        let policy = try CleanPolicy(home: fixture.root)
        let root = CleanLocation(root: fixture.root, base.split(separator: "/").map(String.init))
        let device = try CleanDirectory.open(root.url).identity(udid.uuidString)
        let action = CleanNativeAction(tool: .simulator, devices: [udid], location: root, identities: [udid.uuidString: device])
        for busy in [true, false] {
            let deletion = expectation(description: "Exactly one selected simulator command")
            deletion.isInverted = busy
            let output = """
                {"devices":{"test":[{"name":"Example","udid":"\(udid.uuidString)","state":"\(busy ? "Booted" : "Shutdown")","isAvailable":true}]},"runtimes":[]}
                """
            let commands = CleanCommandRunner { program, arguments, _, _, _ in
                if program == "/bin/ps" { return .init(status: 0, output: Data("\(getuid()) /usr/bin/true\n".utf8)) }
                if program == "/usr/sbin/lsof" { return .init(status: 1) }
                if arguments == ["simctl", "list", "-j"] { return .init(status: 0, output: Data(output.utf8)) }
                if arguments == ["simctl", "delete", udid.uuidString] { deletion.fulfill(); return .init(status: 0) }
                return .init(status: 2)
            }
            let cleanup = CleanNativeCleanup(catalog: .init(policy: policy, directory: fixture.support, commands: commands, environment: [:]))
            if busy { XCTAssertThrowsError(try cleanup.execute(action, confirmedAt: .now)) }
            else { XCTAssertNoThrow(try cleanup.execute(action, confirmedAt: .now)) }
            wait(for: [deletion], timeout: 0.05)
        }
    }
}
