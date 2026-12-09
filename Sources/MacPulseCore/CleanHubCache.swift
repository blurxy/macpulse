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

    struct Accounting {
        var allocation = CleanSize()
        var shared = [CleanInode: CleanSize]()
        var exclusiveShared: Int64 = 0
        var validReferences = true
        var sharedBytes: Int64 { shared.values.reduce(0) { CleanSize.add($0, $1.allocated) } }
    }

    static func accounting(for location: CleanLocation, device: Int32, deadline: TimeInterval) throws -> Accounting {
        let hub = try CleanDirectory.open(location.url.deletingLastPathComponent())
        let repo = try hub.directory(location.name)
        let snapshots = try repo.directory("snapshots")
        let blobs = try repo.directory("blobs")
        let shared = try? hub.directory("blobs")
        let marker = try? shared?.smallFile(".huggingface-shared-blobs", limit: 16)
        let supportedSharedStore = marker.map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1" } == true
        var names = Set<String>()
        var revisions = Set<String>()
        var references = Set<String>()
        var localInodes = Set<CleanInode>()
        var manifests = [CleanInode: Set<String>]()
        var visited = 0
        var result = Accounting()

        func walk(_ directory: CleanDirectory, path: [String], onEntry: (CleanDirectory, String, [String], CleanPathIdentity) throws -> Void) throws {
            guard path.count <= 32, try directory.identity().inode.device == device else { throw CleanFailure.incomplete }
            let entries = try directory.entries()
            while let name = try entries.next() {
                try Task.checkCancellation()
                visited += 1
                guard visited < 60_000, ProcessInfo.processInfo.systemUptime < deadline else { throw CleanFailure.incomplete }
                let identity = try directory.identity(name)
                guard identity.inode.device == device, !identity.isDataless else { throw CleanFailure.forbidden }
                try onEntry(directory, name, path, identity)
                if identity.isDirectory {
                    try walk(directory.directory(name), path: path + [name], onEntry: onEntry)
                }
            }
        }

        if let refs = try? repo.directory("refs") {
            try walk(refs, path: []) { dir, name, _, info in
                guard info.isFile else { return }
                let value = String(decoding: try dir.smallFile(name, limit: 64), as: UTF8.self)
                references.insert(value.trimmingCharacters(in: .newlines))
            }
        }
        try walk(snapshots, path: []) { dir, name, parents, info in
            if parents.isEmpty, info.isDirectory { revisions.insert(name) }
            if info.isLink, !parents.isEmpty {
                if let blob = try? blobName(dir.link(name), from: ["snapshots"] + parents + [name]) { names.insert(blob) }
                else { result.validReferences = false }
            } else if info.isFile, localInodes.insert(info.inode).inserted {
                result.allocation.add(info.size)
            }
        }
        if !references.isSubset(of: revisions) { result.validReferences = false }

        for name in names {
            guard let info = try? blobs.identity(name) else { result.validReferences = false; continue }
            if info.isFile, info.inode.device == device, !info.isDataless {
                if localInodes.insert(info.inode).inserted { result.allocation.add(info.size) }
                continue
            }
            guard info.isLink, supportedSharedStore, let shared,
                  let target = try? blobs.link(name), target.hasPrefix("../../blobs/"),
                  let sharedPath = sharedTarget(String(target.dropFirst("../../blobs/".count))),
                  let folder = try? shared.directory(sharedPath.prefix),
                  let weight = try? folder.identity(sharedPath.hash),
                  weight.isFile, !weight.isDataless, weight.inode.device == device
            else { result.validReferences = false; continue }
            result.shared[weight.inode] = weight.size
            guard let manifest = try? folder.smallFile(sharedPath.hash + ".refs", limit: 256_000),
                  let refs = manifestReferences(manifest, hub: hub, target: target),
                  refs.contains(location.name + "/blobs/" + name) else { result.validReferences = false; continue }
            manifests[weight.inode] = refs
        }
        for (inode, bytes) in result.shared {
            if let refs = manifests[inode], refs.allSatisfy({ $0.hasPrefix(location.name + "/") }) {
                result.exclusiveShared = CleanSize.add(result.exclusiveShared, bytes.exclusive)
            }
        }
        return result
    }

    private static func sharedTarget(_ path: String) -> (prefix: String, hash: String)? {
        let parts = path.components(separatedBy: "/")
        guard parts.count == 2, CleanRuleID.hex(parts[1], length: 64),
              parts[0] == String(parts[1].prefix(2)) else { return nil }
        return (parts[0], parts[1])
    }

    private static func manifestReferences(_ data: Data, hub: CleanDirectory, target: String) -> Set<String>? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var active = Set<String>()
        let lines = text.split(separator: "\n")
        guard lines.count <= 2048 else { return nil }
        for line in lines {
            let parts = line.components(separatedBy: "/")
            guard parts.count == 3, CleanRuleID.hubName(parts[0]), parts[1] == "blobs",
                  CleanPolicy.validHubHash(parts[2]) else { return nil }
            do {
                let blobs = try hub.directory(parts[0]).directory("blobs")
                guard try blobs.link(parts[2]) == target else { return nil }
                active.insert(String(line))
            } catch CleanFailure.io(ENOENT) { continue }
            catch { return nil }
        }
        return active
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

extension CleanHubCache {
    static let rootPath = [".cache", "huggingface", "hub"]
    static let orphanSidecars = [".lock", ".refs"]
    private static let repositoryKinds = ["models", "datasets", "spaces"]

    /// The only permitted payloads are regular hash files in the private or sharded store.
    /// A same-directory sidecar uses the same shape and is reviewed with its payload.
    static func orphanBlob(at location: CleanLocation) -> CleanLocation? {
        let path = location.components
        guard path.count == 6, path.starts(with: rootPath) else { return nil }
        let suffix = orphanSidecars.first { location.name.hasSuffix($0) }
        let hash = String(location.name.dropLast(suffix?.count ?? 0))
        let repo = path[3].components(separatedBy: "--")
        let privateBlob = (2...3).contains(repo.count) && repositoryKinds.contains(repo[0]) &&
            repo.dropFirst().allSatisfy { CleanRuleID.validID($0) && !$0.hasPrefix(".") } &&
            path[4] == "blobs" && CleanPolicy.validHubHash(hash)
        let sharedBlob = path[3] == "blobs" && sharedTarget(path[4] + "/" + hash) != nil
        guard privateBlob || sharedBlob else { return nil }
        return .init(root: location.root, Array(path.dropLast()) + [hash])
    }

    struct OrphanInventory {
        var referenced = Set<CleanInode>()
        var files: [String: CleanPathIdentity] = [:]
        var blobs: [CleanLocation] = []

        func group(for blob: CleanLocation) -> [CleanLocation] {
            let parent = CleanLocation(root: blob.root, Array(blob.components.dropLast()))
            let sidecars = CleanHubCache.orphanSidecars.map { parent.child(blob.name + $0) }
                .filter { files[$0.url.path] != nil }
            return sidecars + [blob]
        }

        func hasIncompleteDownload(for blob: CleanLocation) -> Bool {
            files[blob.url.path + ".incomplete"] != nil
        }
    }

    static func orphanInventory(root: CleanLocation, device: Int32, deadline: TimeInterval) throws -> OrphanInventory {
        let parent = try root.parent(device: device, exact: true)
        let hub = try parent.directory(root.name)
        var inventory = OrphanInventory()
        var visited = 0

        func walk(_ directory: CleanDirectory, _ location: CleanLocation, inSnapshots: Bool) throws {
            let start = try directory.identity()
            guard start.inode.device == device, !start.isDataless,
                  location.components.count <= rootPath.count + 48 else { throw CleanFailure.incomplete }
            let entries = try directory.entries()
            while let name = try entries.next() {
                try Task.checkCancellation()
                visited += 1
                guard visited <= 60_000, ProcessInfo.processInfo.systemUptime < deadline else { throw CleanFailure.incomplete }
                let child = location.child(name)
                let info = try directory.identity(name)
                guard info.inode.device == device, !info.isDataless else { throw CleanFailure.incomplete }
                let isRepository = location.components.count == rootPath.count &&
                    repositoryKinds.contains { name.hasPrefix($0 + "--") }
                let isSnapshotRoot = location.components.count == rootPath.count + 1 && name == "snapshots"
                if isRepository || isSnapshotRoot {
                    guard info.isDirectory else { throw CleanFailure.incomplete }
                }
                if info.isDirectory {
                    let folder = try directory.directory(name)
                    guard try folder.identity() == info else { throw CleanFailure.changed }
                    try walk(folder, child, inSnapshots: inSnapshots || isSnapshotRoot)
                    guard try directory.identity(name) == info else { throw CleanFailure.changed }
                } else if inSnapshots && info.isLink {
                    // Match the final inode even through repo blob symlinks, across
                    // repositories, or via a different spelling of the same path.
                    let target = try directory.identity(name, followingLink: true)
                    guard target.isFile, !target.isDataless, try directory.identity(name) == info
                    else { throw CleanFailure.incomplete }
                    inventory.referenced.insert(target.inode)
                } else if let blob = orphanBlob(at: child) {
                    inventory.files[child.url.path] = info
                    if child == blob && info.isFile { inventory.blobs.append(blob) }
                } else if name.hasSuffix(".incomplete"), let blob = orphanBlob(at: location.child(String(name.dropLast(11)))),
                          blob.name + ".incomplete" == name {
                    inventory.files[child.url.path] = info
                }
            }
            guard try directory.identity() == start else { throw CleanFailure.changed }
        }

        try walk(hub, root, inSnapshots: false)
        return inventory
    }
}
