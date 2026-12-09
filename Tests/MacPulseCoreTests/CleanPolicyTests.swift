import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class CleanPolicyTests: XCTestCase {
    private let paths: [CleanRuleID: String] = [
        .cacheLeaf: "Library/Caches/com.example.cacheleaf",
        .browserAutomation: "Library/Caches/ms-playwright-test",
        .derivedData: "Library/Developer/Xcode/DerivedData/Fixture",
        .largeFile: "Movies/Test.mov",
        .sparkle: "Library/Caches/com.example.app/org.sparkle-project.Sparkle/PersistentDownloads/older",
        .appLog: "Library/Logs/com.example.app/output.log.1",
        .ollamaManifest: ".ollama/models/manifests/registry.ollama.ai/library/example/latest",
        .ollamaBlob: ".ollama/models/blobs/sha256-" + String(repeating: "a", count: 64),
        .huggingFace: ".cache/huggingface/hub/models--example--fixture",
        .hubOrphan: ".cache/huggingface/hub/blobs/aa/" + String(repeating: "a", count: 64),
        .lmStudio: ".lmstudio/models/example/fixture/weights.gguf",
        .xcodeBuild: "Library/Developer/Xcode/DerivedData/Fixture-abcdefghiabcdefghijklmnopq/Build/Products",
        .worktreeBuild: ".t3/worktrees/example/checkout/.build",
        .simLog: "Library/Logs/CoreSimulator/CE89FBE9-7243-4D3F-8A8C-EF4000E76D79/system.log.1",
        .npm: ".npm/_cacache/content-v2",
        .pnpm: "Library/pnpm/store/v10/fixture",
        .yarnClassic: "Library/Caches/Yarn/v6/npm-fixture-1",
        .yarnBerry: ".yarn/berry/cache/example.zip",
        .homebrew: "Library/Caches/Homebrew/downloads/" + String(repeating: "d", count: 64) + "--example.tar.gz",
        .pip: "Library/Caches/pip/http-v2/a",
        .uv: ".cache/uv/simple-v18/fixture",
        .application: "Applications/Fixture.app",
        .appData: "Library/Preferences/com.example.app.plist",
        .appCache: "Library/Caches/com.example.cache",
        .appContainer: "Library/Containers/com.example.app",
        .launchAgent: "Library/LaunchAgents/com.example.app.plist"
    ]

    func testEveryRuleDeniesProtectedLocations() throws {
        let fixture = try CleanFixture()
        XCTAssertEqual(Set(paths.keys), Set(CleanRuleID.allCases))
        for (rule, path) in paths {
            XCTAssertNoThrow(try fixture.objectWithFile(path, rule: rule), rule.rawValue)
            for forbidden in ["Documents", "DeSkToP", "Pictures/Test.photoslibrary", "Library/Mail",
                              "Library/Containers/COM.APPLE.Mail", "Library/Mobile Documents", "Library/CloudStorage",
                              "Library/Keychains", "Library/Application Support/MacPulse"] {
                XCTAssertThrowsError(try fixture.object(forbidden + "/" + path, rule: rule), "\(rule): \(forbidden)")
            }
        }
    }

    func testEveryRuleDeniesSymlinkAncestorAndChangedSincePreview() throws {
        for (rule, path) in paths {
            let fixture = try CleanFixture()
            let reviewed = try fixture.objectWithFile(path, rule: rule)
            let policy = try CleanPolicy(home: fixture.root)
            let file = reviewed.location.url
            let payload: URL
            switch rule {
            case .huggingFace: payload = file.appendingPathComponent("refs/main")
            case .worktreeBuild: payload = file.appendingPathComponent("artifact")
            default: payload = file
            }
            try Data("changed size".utf8).write(to: payload)
            XCTAssertThrowsError(try policy.revalidate(reviewed), rule.rawValue)
            let parent = file.deletingLastPathComponent()
            let moved = fixture.root.appendingPathComponent("elsewhere")
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
            XCTAssertThrowsError(try fixture.object(path, rule: rule), rule.rawValue)
        }
    }

    func testEveryRuleDeniesGitMetadataAndTrackedFiles() throws {
        let fixture = try CleanFixture()
        for (rule, path) in paths { _ = try fixture.objectWithFile(path, rule: rule) }
        try git(["init", "-q"], in: fixture.root)
        for path in paths.values { try git(["add", "--", path], in: fixture.root) }
        for (rule, path) in paths {
            XCTAssertThrowsError(try fixture.object(path, rule: rule), rule.rawValue)
        }
    }

    func testNestedRepositoryDisqualifiesContainingCache() throws {
        let fixture = try CleanFixture()
        let root = fixture.root.appendingPathComponent("Library/Caches/com.example.app")
        let inner = root.appendingPathComponent("nested")
        try fixture.mkdir(inner)
        try git(["init", "-q"], in: inner)
        XCTAssertThrowsError(try fixture.object("Library/Caches/com.example.app", rule: .appCache))
    }

    func testHubLinksMayOnlyResolveToPrivateRepoBlobs() throws {
        let fixture = try CleanFixture()
        let repository = ".cache/huggingface/hub/models--example--fixture"
        let digest = String(repeating: "c", count: 64)
        let revision = String(repeating: "a", count: 40)
        _ = try fixture.file(repository + "/blobs/" + digest)
        let pointer = fixture.root.appendingPathComponent(repository + "/snapshots/" + revision + "/weights.safetensors")
        try fixture.mkdir(pointer.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(atPath: pointer.path, withDestinationPath: "../../blobs/" + digest)
        XCTAssertNoThrow(try fixture.object(repository, rule: .huggingFace))
        try FileManager.default.removeItem(at: pointer)
        try FileManager.default.createSymbolicLink(atPath: pointer.path, withDestinationPath: "../../../outside")
        XCTAssertThrowsError(try fixture.object(repository, rule: .huggingFace))
    }

    func testCaseAliasesAndProtectedDescendantsAreDenied() throws {
        let fixture = try CleanFixture()
        _ = try fixture.file("Library/Logs/com.example.app/Output.log.1")
        XCTAssertThrowsError(try fixture.object("Library/Logs/com.example.app/output.log.1"))
        _ = try fixture.file("Library/Caches/com.example.app/Local.photoslibrary/contents")
        XCTAssertThrowsError(try fixture.object("Library/Caches/com.example.app", rule: .appCache))
    }

    private func git(_ args: [String], in root: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        child.arguments = ["-C", root.path, "-c", "core.hooksPath=/dev/null", "-c", "init.templateDir="] + args
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1"]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
    }
}

private extension CleanFixture {
    func objectWithFile(_ path: String, rule: CleanRuleID) throws -> CleanReviewedObject {
        if rule == .huggingFace {
            _ = try hubRepository(path)
        } else if rule == .worktreeBuild {
            _ = try file(path + "/artifact")
        } else {
            _ = try file(path)
        }
        return try object(path, rule: rule)
    }
}
