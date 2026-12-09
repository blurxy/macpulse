import Darwin
import Foundation

enum CleanHubCache {
    struct Tree: Decodable {
        struct Entry: Decodable {
            let size: Int64
            let blob_id: String
            let lfs_sha256: String?
            let lfs_size: Int64?
            let xet_hash: String?
        }

        let format_version: Int
        let files: [String: Entry]
    }

    static func blobName(_ target: String, from source: [String]) throws -> String {
        let prefix = String(repeating: "../", count: source.count - 1) + "blobs/"
        guard target.hasPrefix(prefix) else { throw CleanFailure.forbidden }
        let name = String(target.dropFirst(prefix.count))
        guard CleanPolicy.validHubHash(name) else { throw CleanFailure.forbidden }
        return name
    }

    /// Layout validation runs inside the descriptor-based tree walk, including
    /// on the staged and trashed object. It does not read model contents.
    struct Layout {
        var links: [String: [String: String]] = [:]
        var blobs: [String: Int64] = [:]
        var revisions: [String] = []
        var refs: [String] = []
        var trees: [String: Tree] = [:]

        func validate() throws {
            let referencedBlobs = Set(links.values.flatMap { $0.values })
            guard !blobs.isEmpty, !revisions.isEmpty, referencedBlobs == Set(blobs.keys),
                  revisions.allSatisfy({ links[$0]?.isEmpty == false }),
                  refs.allSatisfy({ links[$0]?.isEmpty == false }) else { throw CleanFailure.forbidden }
            for (revision, listing) in trees {
                guard listing.format_version == 1, let files = links[revision],
                      Set(files.keys) == Set(listing.files.keys) else { throw CleanFailure.forbidden }
                for (file, entry) in listing.files {
                    guard CleanRuleID.hex(entry.blob_id, length: 40), entry.size >= 0,
                          let blob = files[file], let count = blobs[blob], count == (entry.lfs_size ?? entry.size),
                          [entry.blob_id, entry.lfs_sha256, entry.xet_hash].contains(blob)
                    else { throw CleanFailure.forbidden }
                }
            }
        }
    }

    /// Hub download locks live beside the repository. Read-only previews probe
    /// existing locks. A move also locks the known blob names before rechecking.
    static func withLocks<T>(for location: CleanLocation, create: Bool, action: () throws -> T) throws -> T {
        let hub = try CleanDirectory.open(location.url.deletingLastPathComponent())
        let lockRoot: CleanDirectory
        let repositoryLocks: CleanDirectory
        if create {
            lockRoot = try writableDirectory(".locks", in: hub)
            repositoryLocks = try writableDirectory(location.name, in: lockRoot)
        } else {
            guard try hub.has(".locks") else { return try action() }
            lockRoot = try hub.directory(".locks")
            guard try lockRoot.has(location.name) else { return try action() }
            repositoryLocks = try lockRoot.directory(location.name)
        }
        let device = try hub.identity().inode.device
        for directory in [lockRoot, repositoryLocks] {
            let identity = try directory.identity()
            guard identity.uid == getuid(), identity.inode.device == device, identity.mode & 0o022 == 0,
                  !identity.isDataless, !identity.isImmutable else { throw CleanFailure.forbidden }
        }
        let existing = try repositoryLocks.names(limit: 512)
        guard existing.allSatisfy({
            $0.hasSuffix(".lock") && CleanPolicy.validHubHash(String($0.dropLast(5)))
        }) else { throw CleanFailure.locked }
        let expected = create ? try hub.directory(location.name).directory("blobs").names(limit: 512).map { $0 + ".lock" } : []
        var descriptors: [Int32] = []
        defer { for descriptor in descriptors { close(descriptor) } }
        for name in Set(existing + expected).sorted() {
            try Task.checkCancellation()
            let flags = create ? O_RDWR | O_CREAT : O_RDONLY
            let descriptor = try repositoryLocks.file(name, flags: flags)
            descriptors.append(descriptor)
            let info = try CleanDirectory.identity(descriptor)
            guard info.uid == getuid(), info.inode.device == device, info.links == 1, info.bytes == 0,
                  info.mode & 0o022 == 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0,
                  try repositoryLocks.identity(name).sameObject(as: info)
            else { throw CleanFailure.locked }
        }
        if create, Set(try repositoryLocks.names(limit: 512)) != Set(existing + expected) {
            throw CleanFailure.locked
        }
        return try action()
    }

    private static func writableDirectory(_ name: String, in parent: CleanDirectory) throws -> CleanDirectory {
        if try parent.has(name) { return try parent.directory(name) }
        return try parent.makeDirectory(name)
    }
}
