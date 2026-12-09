import Darwin
import Foundation

public struct CleanStorageEntry: Sendable, Identifiable {
    public var id: URL { url }
    public let url: URL
    public let logicalBytes: Int64
    public let allocatedBytes: Int64
    public let modified: Date
    let identity: CleanPhase2FileIdentity
}

public struct CleanStoragePreview: Sendable {
    public let entries: [CleanStorageEntry]
    public let allocatedBytes: Int64
    public let partial: Bool
}

public enum CleanScopedStorage {
    private struct Inode: Hashable { let device: Int32; let inode: UInt64 }

    public static func scan(_ scope: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            entryLimit: Int = 5_000) throws -> CleanStoragePreview {
        let root = scope.standardizedFileURL
        let path = root.path
        let homePath = home.standardizedFileURL.path
        let local = path.hasPrefix(homePath + "/") && path != homePath + "/Library"
        let volumes = path.hasPrefix("/Volumes/") && path.split(separator: "/").count >= 2
        guard local || volumes, CleanPhase2Files.permitted(root, home: home) else { throw CleanPhase2Error.ineligible }
        return try walk(root, home: home, entryLimit: entryLimit, keepEntries: true)
    }

    static func allocatedBytes(_ scope: URL, entryLimit: Int) -> Int64? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let result = try? walk(scope, home: home, entryLimit: entryLimit, keepEntries: false),
              !result.partial else { return nil }
        return result.allocatedBytes
    }

    private static func walk(_ root: URL, home: URL, entryLimit: Int, keepEntries: Bool) throws -> CleanStoragePreview {
        let rootFD = try CleanPhase2Files.openExisting(root, flags: O_RDONLY | O_DIRECTORY)
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else { close(rootFD); throw CleanPhase2Error.unavailable }
        var remaining = min(25_000, max(0, entryLimit))
        var entries: [CleanStorageEntry] = []
        var total: Int64 = 0
        var visited: Set<Inode> = []
        var partial = false
        let deadline = ProcessInfo.processInfo.systemUptime + 4

        func scan(_ fd: Int32, url: URL, depth: Int) {
            guard let directory = fdopendir(fd) else { close(fd); partial = true; return }
            defer { closedir(directory) }
            while remaining > 0 && !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { partial = true }
                    return
                }
                remaining -= 1
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
                }
                guard let name, name != ".", name != ".." else { continue }
                let child = url.appendingPathComponent(name)
                guard CleanPhase2Files.permitted(child, home: home),
                      !["app", "bundle", "pkg", "framework", "sparsebundle", "backupbundle",
                        "library", "icloud"].contains(child.pathExtension.lowercased()) else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == rootInfo.st_dev else {
                    partial = true
                    continue
                }
                let kind = info.st_mode & S_IFMT
                if kind == S_IFDIR {
                    guard depth < 32 else { partial = true; continue }
                    let next = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
                    guard next >= 0 else { partial = true; continue }
                    var checked = stat()
                    guard fstat(next, &checked) == 0, checked.st_dev == info.st_dev, checked.st_ino == info.st_ino else {
                        close(next)
                        partial = true
                        continue
                    }
                    scan(next, url: child, depth: depth + 1)
                } else if kind == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0 {
                    let identity = CleanPhase2FileIdentity(info)
                    let allocated = max(0, Int64(info.st_blocks)) * 512
                    if visited.insert(Inode(device: info.st_dev, inode: info.st_ino)).inserted {
                        total = min(Int64.max - allocated, total) + allocated
                    }
                    if keepEntries {
                        let changed = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
                        entries.append(.init(url: child, logicalBytes: info.st_size, allocatedBytes: allocated,
                                             modified: changed, identity: identity))
                    }
                }
            }
            partial = true
        }

        scan(rootFD, url: root, depth: 0)
        return CleanStoragePreview(entries: entries, allocatedBytes: total, partial: partial)
    }
}
