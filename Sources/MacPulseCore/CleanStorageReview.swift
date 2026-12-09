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

/// Read-only inventory. A single descriptor walk measures both folders and
/// files without following symlinks, opening file contents or crossing mounts.
final class CleanStorageReview {
    struct Item {
        let url: URL
        let identity: CleanPathIdentity
        let size: CleanSize
        let complete: Bool
    }

    private struct Frame {
        let url: URL
        let directory: CleanDirectory
        let entries: CleanDirectoryEntries
        let identity: CleanPathIdentity
        var size: CleanSize
        var complete = true
    }

    let root: URL
    private let device: Int32
    private let omitted: Set<String>
    private let collectLarge: Bool
    private let largeThreshold: Int64
    private var stack: [Frame] = []
    private var hardlinks = Set<CleanInode>()
    private(set) var children: [Item] = []
    private(set) var large: [Item] = []
    private(set) var entries = 0
    private(set) var incomplete = false
    var done: Bool { stack.isEmpty }

    init(root: URL, device: Int32, omitted: Set<String> = [], collectLarge: Bool = false, largeThreshold: Int64 = 500_000_000) throws {
        self.root = root
        self.device = device
        self.omitted = omitted
        self.collectLarge = collectLarge
        self.largeThreshold = largeThreshold
        let directory = try CleanDirectory.open(root)
        let info = try directory.identity()
        guard info.inode.device == device else { throw CleanFailure.wrongVolume }
        stack = [.init(url: root, directory: directory, entries: try directory.entries(), identity: info, size: info.size)]
    }

    func advance(until deadline: TimeInterval, limit: Int = 4096) throws {
        for _ in 0..<limit {
            guard let frame = stack.last, ProcessInfo.processInfo.systemUptime < deadline else { return }
            if entries % 128 == 0 { try Task.checkCancellation() }
            if entries >= 4_000_000 { incomplete = true; stack.removeAll(); return }
            let name: String
            do {
                guard let next = try frame.entries.next() else { finish(); continue }
                name = next
            } catch {
                incomplete = true
                stack[stack.count - 1].complete = false
                finish()
                continue
            }
            let url = frame.url.appendingPathComponent(name)
            guard !omitted.contains(url.path) else { continue }
            entries += 1
            do {
                let info = try frame.directory.identity(name)
                guard info.inode.device == device, !info.isDataless, info.isFile || info.isDirectory else { continue }
                if info.isDirectory {
                    guard stack.count < 64 else { throw CleanFailure.incomplete }
                    let child = try frame.directory.directory(name)
                    guard try child.identity().sameObject(as: info) else { throw CleanFailure.changed }
                    stack.append(.init(url: url, directory: child, entries: try child.entries(),
                                       identity: info, size: info.size))
                } else {
                    guard info.links == 1 || hardlinks.insert(info.inode).inserted else { continue }
                    accept(.init(url: url, identity: info, size: info.size, complete: true))
                }
            } catch {
                incomplete = true
                stack[stack.count - 1].complete = false
            }
        }
    }

    private func finish() {
        guard let frame = stack.popLast(), !stack.isEmpty else { return }
        accept(.init(url: frame.url, identity: frame.identity, size: frame.size, complete: frame.complete))
    }

    private func accept(_ item: Item) {
        let parent = stack.count - 1
        stack[parent].size.add(item.size)
        stack[parent].complete = stack[parent].complete && item.complete
        if stack.count == 1 { children.append(item) }
        guard collectLarge, item.size.allocated > largeThreshold else { return }
        // Standard home folders remain navigable so the review shows their contents.
        let containers = ["downloads", "movies", "documents", "desktop", "library", "applications", "music", "pictures"]
        if stack.count == 1, containers.contains(CleanBoundary.key(item.url.lastPathComponent)) { return }
        large.append(item)
        large.sort { $0.size.allocated > $1.size.allocated }
        if large.count > 120 { large.removeLast() }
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
