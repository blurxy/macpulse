import CoreServices
import Darwin
import Foundation

public enum CleanDiskAccess {
    public static func canListTrash(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        do {
            let directory = try CleanDirectory.open(home.appendingPathComponent(".Trash"))
            try directory.requirePrivate()
            guard try directory.identity().inode.device == CleanDirectory.open(home).identity().inode.device
            else { return false }
            _ = try directory.entries().next()
            return true
        } catch { return false }
    }
}

/// Read-only inventory with directory offsets and open descriptors retained on pause.
final class CleanStorageReview {
    struct Item {
        let url: URL
        let size: CleanSize
        let complete: Bool
        var identity: CleanPathIdentity? = nil
    }

    enum Scope { case inventory, catalog, worktreeBuilds, simulators, trash }

    final class Hardlinks {
        private var seen = Set<CleanInode>()

        func count(_ inode: CleanInode, links: UInt32) -> Bool {
            links <= 1 || seen.insert(inode).inserted
        }
    }

    private struct Frame {
        let url: URL
        let path: String
        let directory: CleanDirectory
        let stream: CleanBulkDirectory
        let identity: CleanPathIdentity
        var size: CleanSize
        var complete = true
    }

    let root: URL
    private let home: URL
    private let homeLibrary: String
    private let device: Int32
    private let omitted: Set<String>
    private let excludingInode: CleanInode?
    private let scope: Scope
    private let collectLarge: Bool
    private let largeThreshold: Int64
    private let hardlinks: Hardlinks
    private var stack: [Frame] = []
    private(set) var children: [Item] = []
    private(set) var large: [Item] = []
    private(set) var entries = 1
    private(set) var size = CleanSize()
    private(set) var incomplete = false
    var done: Bool { stack.isEmpty }
    var currentArea: URL { stack.count > 1 ? stack[1].url : root }

    init(root: URL, device: Int32, omitted: Set<String> = [], collectLarge: Bool = false,
         largeThreshold: Int64 = 500_000_000, scope: Scope = .inventory, home: URL? = nil,
         excludingInode: CleanInode? = nil, hardlinks: Hardlinks = .init()) throws {
        self.root = root
        self.home = home ?? root
        homeLibrary = self.home.path + "/Library"
        self.device = device
        self.omitted = omitted
        self.excludingInode = excludingInode
        self.scope = scope
        self.collectLarge = collectLarge
        self.largeThreshold = largeThreshold
        self.hardlinks = hardlinks
        if scope == .catalog || scope == .worktreeBuilds {
            guard !CleanBoundary.protected(root, home: self.home) else { throw CleanFailure.forbidden }
        }
        let directory = try CleanDirectory.open(root)
        let info = try directory.identity()
        guard info.inode.device == device else { throw CleanFailure.wrongVolume }
        guard !info.isDataless else { throw CleanFailure.forbidden }
        if scope == .trash { try directory.requirePrivate() }
        if scope == .catalog, try CleanBoundary.gitMetadata(in: directory) { throw CleanFailure.forbidden }
        size = info.size
        stack.append(.init(url: root, path: root.path, directory: directory, stream: .init(directory), identity: info, size: info.size))
    }

    func advance(until deadline: TimeInterval, limit: Int = 4096,
                 issue: (Error, URL) -> Void = { _, _ in }) throws {
        for index in 0..<limit {
            if index % 128 == 0 {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { return }
            }
            guard let frame = stack.last else { return }
            let entry: CleanBulkDirectory.Entry
            do {
                guard let next = try frame.stream.next() else { finish(); continue }
                entry = next
            } catch {
                failed(error, at: frame.url, issue: issue)
                finish()
                continue
            }
            entries += 1
            let name = entry.name
            if scope == .worktreeBuilds && stack.count <= 3 {
                guard entry.isDirectory, stack.count < 3 || CleanWorktreeBuilds.buildNames.contains(name) else { continue }
            }
            if scope == .catalog || scope == .inventory || scope == .worktreeBuilds {
                if CleanBoundary.protectedChild(name, in: frame.path, homeLibrary: homeLibrary) { continue }
            }
            if entry.mountPoint || entry.isDataless { continue }
            if entry.error != 0 {
                failed(CleanFailure.io(entry.error), at: frame.url.appendingPathComponent(name), issue: issue)
                continue
            }
            guard entry.inode.device == device, entry.inode != excludingInode else { continue }
            if entry.isDirectory {
                let url = frame.url.appendingPathComponent(name)
                guard !omitted.contains(url.path) else { continue }
                if (scope == .inventory || scope == .catalog || scope == .worktreeBuilds) && Self.package(name) {
                    add(entry.size)
                    continue
                }
                do {
                    let child = try frame.directory.directory(name)
                    let actual = try child.identity()
                    guard actual.inode.device == device else { continue }
                    guard actual.inode == entry.inode else { throw CleanFailure.changed }
                    guard !actual.isDataless else { continue }
                    if scope == .catalog, try CleanBoundary.gitMetadata(in: child) { continue }
                    size.add(actual.size)
                    stack.append(.init(url: url, path: url.path, directory: child, stream: .init(child), identity: actual, size: actual.size))
                } catch {
                    failed(error, at: url, issue: issue)
                }
            } else if entry.isFile || (scope == .trash && entry.isLink) {
                guard hardlinks.count(entry.inode, links: entry.links) else { continue }
                add(entry.size)
                if stack.count == 1 || (collectLarge && entry.size.allocated > largeThreshold) {
                    let item = Item(url: frame.url.appendingPathComponent(name), size: entry.size, complete: true)
                    record(item)
                }
            }
        }
    }

    private func failed(_ error: Error, at url: URL, issue: (Error, URL) -> Void) {
        incomplete = true
        stack[stack.count - 1].complete = false
        issue(error, url)
    }

    private func add(_ measured: CleanSize) {
        size.add(measured)
        stack[stack.count - 1].size.add(measured)
    }

    private func finish() {
        guard let frame = stack.popLast(), !stack.isEmpty else { return }
        let parent = stack.count - 1
        stack[parent].size.add(frame.size)
        stack[parent].complete = stack[parent].complete && frame.complete
        record(.init(url: frame.url, size: frame.size, complete: frame.complete, identity: frame.identity))
    }

    private func record(_ item: Item) {
        if stack.count == 1 && scope != .trash { children.append(item) }
        guard collectLarge, item.size.allocated > largeThreshold else { return }
        // Standard home folders remain navigable so the review shows their contents.
        let containers = ["downloads", "movies", "documents", "desktop", "library", "applications", "music", "pictures"]
        if stack.count == 1, containers.contains(CleanBoundary.key(item.url.lastPathComponent)) { return }
        if large.count == 120, let smallest = large.last, item.size.allocated <= smallest.size.allocated { return }
        large.append(item)
        large.sort { $0.size.allocated > $1.size.allocated }
        if large.count > 120 { large.removeLast() }
    }

    private static func package(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        return ["app", "bundle", "framework", "plugin", "xcodeproj", "xcworkspace", "simruntime", "pkg", "appex"]
            .contains(name[name.index(after: dot)...].lowercased())
    }

    func review(catalog: CleanCatalog, deadline: TimeInterval) -> [CleanCandidate] {
        var rows: [CleanCandidate] = []
        var picked: [URL] = []
        for item in large where picked.count < 20 {
            guard !picked.contains(where: { CleanBoundary.contains(item.url, inside: $0) ||
                CleanBoundary.contains($0, inside: item.url) }) else { continue }
            picked.append(item.url)
            let location = CleanLocation(root: root, Array(item.url.pathComponents.dropFirst(root.pathComponents.count)))
            let date = MDItemCreate(kCFAllocatorDefault, item.url.path as CFString)
                .flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
            var object: CleanReviewedObject?
            if ProcessInfo.processInfo.systemUptime < deadline, item.complete,
               CleanRuleID.largeFile.accepts(location, home: root),
               catalog.appearsClosed(location) {
                object = try? catalog.policy.inspect(location, rule: .largeFile, owner: "Home files", deadline: deadline)
            }
            rows.append(.init(category: .systemData, title: location.name, owner: "Home files", url: item.url,
                              size: object?.stamp.size ?? item.size, lastOpened: date,
                              risk: object == nil ? .keep : .inspect,
                              evidence: object == nil ? "View only. This location is protected, busy or could not be fully verified." : "Home file or folder selected for review.",
                              effect: object == nil ? "Kept in place." : "Moves your file or folder to Trash.",
                              objects: object.map { [$0] } ?? []))
        }
        return rows
    }
}
