import Foundation
import XCTest
@testable import MacPulseCore

final class CleanFixture: @unchecked Sendable {
    let root: URL
    let support: URL
    let trash: URL

    init() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        root = package.appendingPathComponent(".build/clean-fixtures", isDirectory: true)
            .appendingPathComponent("clean-test-" + UUID().uuidString, isDirectory: true)
        support = root.appendingPathComponent("Support", isDirectory: true)
        trash = root.appendingPathComponent("Fixture Trash", isDirectory: true)
        try mkdir(support)
        try mkdir(trash)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func mkdir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func file(_ path: String, _ text: String = "fixture") throws -> URL {
        let url = root.appendingPathComponent(path)
        try mkdir(url.deletingLastPathComponent())
        try Data(text.utf8).write(to: url)
        return url
    }

    func object(_ path: String, rule: CleanRuleID = .appLog) throws -> CleanReviewedObject {
        try CleanPolicy(home: root).inspect(.init(root: root, path.split(separator: "/").map(String.init)),
                                            rule: rule, owner: "Fixture")
    }

    func row(_ objects: [CleanReviewedObject]) throws -> CleanCandidate {
        let first = try XCTUnwrap(objects.first)
        return .init(category: first.rule.category, title: first.location.name, owner: "Fixture", url: first.location.url,
                     size: objects.reduce(into: CleanSize()) { $0.add($1.stamp.size) },
                     risk: .safe, evidence: "Fixture evidence", effect: "Fixture mutation", objects: objects)
    }

    func reviewed(_ rows: [CleanCandidate]) throws -> ReviewedSelection {
        let snapshot = ScanSnapshot(coverage: .init(), volume: .init(disk: nil), candidates: rows)
        return try .init(snapshot: snapshot, selected: Set(rows.map(\.id)))
    }

    func executor(move: (@Sendable (URL, URL) throws -> URL)? = nil) -> CleanExecutor {
        let fakeRoot = trash
        return CleanExecutor(directory: support, home: root, trash: .init(root: trash) { source in
            let target = fakeRoot.appendingPathComponent("returned-" + source.lastPathComponent)
            if let move { return try move(source, target) }
            try FileManager.default.moveItem(at: source, to: target)
            return target
        }, validation: { _ in })
    }

    func commands(active: String? = nil) -> CleanCommandRunner {
        CleanCommandRunner { program, _, _, _, _ in
            guard program == "/bin/ps" else { return .init(status: nil) }
            return .init(status: 0, output: Data(active.map { "\(getuid()) \($0)\n" }.map { $0.utf8 } ??
                "\(getuid()) /usr/bin/true\n".utf8))
        }
    }
}
