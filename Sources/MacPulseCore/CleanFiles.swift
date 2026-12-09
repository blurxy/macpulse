import CryptoKit
import Darwin
import Foundation

struct CleanInode: Codable, Hashable, Sendable {
    let device: Int32
    let number: UInt64
}

public struct CleanPathIdentity: Codable, Equatable, Sendable {
    let inode: CleanInode
    let uid: UInt32
    let mode: UInt16
    let flags: UInt32
    let links: UInt16
    let bytes: Int64
    let blocks: Int64
    let modificationSeconds: Int
    let modificationNanos: Int
    let changeSeconds: Int
    let changeNanos: Int
    let birthSeconds: Int
    let birthNanos: Int

    init(_ info: stat) {
        inode = .init(device: info.st_dev, number: info.st_ino)
        uid = info.st_uid
        mode = info.st_mode
        flags = info.st_flags
        links = info.st_nlink
        bytes = info.st_size
        blocks = info.st_blocks
        modificationSeconds = info.st_mtimespec.tv_sec
        modificationNanos = info.st_mtimespec.tv_nsec
        changeSeconds = info.st_ctimespec.tv_sec
        changeNanos = info.st_ctimespec.tv_nsec
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }

    var kind: mode_t { mode & S_IFMT }
    var isDirectory: Bool { kind == S_IFDIR }
    var isFile: Bool { kind == S_IFREG }
    var isLink: Bool { kind == S_IFLNK }
    var isDataless: Bool { flags & 0x4000_0000 != 0 }
    var isImmutable: Bool { flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED) != 0 }
    var modified: Date { Date(timeIntervalSince1970: Double(modificationSeconds) + Double(modificationNanos) / 1e9) }
    var size: CleanSize {
        let allocated = max(0, min(.max / 512, blocks)) * 512
        return .init(allocated: allocated, logical: isDirectory ? 0 : max(0, bytes),
                     exclusive: isFile && links > 1 ? 0 : allocated)
    }

    func sameObject(as other: Self) -> Bool {
        inode == other.inode && uid == other.uid && kind == other.kind &&
            birthSeconds == other.birthSeconds && birthNanos == other.birthNanos
    }

    func sameContentsAfterRename(as other: Self) -> Bool {
        sameObject(as: other) && mode == other.mode && flags == other.flags && links == other.links &&
            bytes == other.bytes && blocks == other.blocks &&
            modificationSeconds == other.modificationSeconds && modificationNanos == other.modificationNanos
    }
}

final class CleanDirectory: Sendable {
    let fd: Int32
    private let searchOnly: Bool

    private init(fd: Int32, searchOnly: Bool) throws {
        guard fd >= 0 else { throw CleanFailure.io(errno) }
        self.fd = fd
        self.searchOnly = searchOnly
    }

    deinit { close(fd) }

    static func open(_ url: URL, searchOnly: Bool = false) throws -> CleanDirectory {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw CleanFailure.forbidden }
        let flags = (searchOnly ? O_SEARCH : O_RDONLY) | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var directory = try CleanDirectory(fd: Darwin.open("/", flags), searchOnly: searchOnly)
        for name in url.path.split(separator: "/") {
            directory = try directory.directory(String(name))
        }
        return directory
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    func identity() throws -> CleanPathIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw CleanFailure.io(errno) }
        return .init(info)
    }

    func identity(_ name: String) throws -> CleanPathIdentity {
        guard Self.validName(name) else { throw CleanFailure.forbidden }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CleanFailure.io(errno) }
        return .init(info)
    }

    func directory(_ name: String) throws -> CleanDirectory {
        guard Self.validName(name) else { throw CleanFailure.forbidden }
        let flags = (searchOnly ? O_SEARCH : O_RDONLY) | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        return try CleanDirectory(fd: openat(fd, name, flags), searchOnly: searchOnly)
    }

    func makeDirectory(_ name: String, allowExisting: Bool = false) throws -> CleanDirectory {
        guard Self.validName(name) else { throw CleanFailure.forbidden }
        guard mkdirat(fd, name, 0o700) == 0 || (allowExisting && errno == EEXIST) else {
            throw CleanFailure.io(errno)
        }
        let child = try directory(name)
        try child.requirePrivate()
        return child
    }

    func requirePrivate() throws {
        let item = try identity()
        guard item.uid == getuid(), item.mode & 0o077 == 0 else { throw CleanFailure.notOwned }
    }

    func has(_ name: String) throws -> Bool {
        do { _ = try identity(name); return true }
        catch CleanFailure.io(ENOENT) { return false }
    }

    func file(_ name: String, flags: Int32 = O_RDONLY, mode: mode_t = 0o600) throws -> Int32 {
        guard Self.validName(name) else { throw CleanFailure.forbidden }
        let file = openat(fd, name, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode)
        guard file >= 0 else { throw CleanFailure.io(errno) }
        do {
            let identity = try Self.identity(file)
            guard identity.isFile, !identity.isDataless else { throw CleanFailure.forbidden }
            return file
        } catch {
            close(file)
            throw error
        }
    }

    static func identity(_ file: Int32) throws -> CleanPathIdentity {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw CleanFailure.io(errno) }
        return .init(info)
    }

    func smallFile(_ name: String, limit: Int, privateFile: Bool = false) throws -> Data {
        let file = try file(name)
        defer { close(file) }
        let info = try Self.identity(file)
        guard info.bytes <= limit, !privateFile || (info.uid == getuid() && info.mode & 0o077 == 0 && info.links == 1)
        else { throw CleanFailure.incomplete }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let readCount = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            if readCount == 0 { break }
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else { throw CleanFailure.io(errno) }
            guard data.count + readCount <= limit else { throw CleanFailure.incomplete }
            data.append(contentsOf: buffer.prefix(readCount))
        }
        guard try Self.identity(file) == info else { throw CleanFailure.changed }
        return data
    }

    func link(_ name: String) throws -> String {
        guard Self.validName(name) else { throw CleanFailure.forbidden }
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = buffer.withUnsafeMutableBytes {
            readlinkat(fd, name, $0.baseAddress?.assumingMemoryBound(to: CChar.self), $0.count)
        }
        guard count > 0, count < buffer.count, let path = String(bytes: buffer.prefix(count), encoding: .utf8)
        else { throw CleanFailure.forbidden }
        return path
    }

    // The stream has its own directory offset and owns the descriptor.
    func entries() throws -> CleanDirectoryEntries {
        guard !searchOnly else { throw CleanFailure.forbidden }
        let streamFD = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard streamFD >= 0 else { throw CleanFailure.io(errno) }
        guard let stream = fdopendir(streamFD) else {
            let code = errno
            close(streamFD)
            throw CleanFailure.io(code)
        }
        return CleanDirectoryEntries(stream)
    }

    func names(limit: Int) throws -> [String] {
        let entries = try entries()
        var names: [String] = []
        while let name = try entries.next() {
            guard names.count < limit else { throw CleanFailure.incomplete }
            names.append(name)
        }
        return names
    }

    func requireExactName(_ name: String) throws {
        // APFS can resolve a differently cased or normalized name. Compare the
        // directory entry's original UTF-8 bytes, not Swift's canonical equality.
        let entries = try entries()
        while let entry = try entries.next() {
            if entry.utf8.elementsEqual(name.utf8) { return }
        }
        throw CleanFailure.forbidden
    }

    func renameExclusive(_ source: String, to target: CleanDirectory, name: String) throws {
        guard Self.validName(source), Self.validName(name) else { throw CleanFailure.forbidden }
        guard renameatx_np(fd, source, target.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CleanFailure.occupied }
            if errno == EXDEV { throw CleanFailure.wrongVolume }
            throw CleanFailure.io(errno)
        }
    }

    func sync() throws {
        guard fsync(fd) == 0 else { throw CleanFailure.io(errno) }
    }

    static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw CleanFailure.io(errno) }
                offset += count
            }
        }
    }
}

final class CleanDirectoryEntries {
    private let pointer: UnsafeMutablePointer<DIR>

    init(_ pointer: UnsafeMutablePointer<DIR>) { self.pointer = pointer }
    deinit { closedir(pointer) }

    func next() throws -> String? {
        while true {
            errno = 0
            guard let entry = readdir(pointer) else {
                if errno != 0 { throw CleanFailure.io(errno) }
                return nil
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name else { throw CleanFailure.incomplete }
            if name != "." && name != ".." { return name }
        }
    }
}

struct CleanLocation: Codable, Equatable, Sendable {
    let root: URL
    let components: [String]
    var url: URL { components.reduce(root) { $0.appendingPathComponent($1) } }
    var name: String { components.last ?? "" }

    init(root: URL, _ components: [String]) {
        self.root = root
        self.components = components
    }

    func child(_ name: String) -> Self { .init(root: root, components + [name]) }

    func parent(device: Int32, exact: Bool = false,
                visit: (CleanDirectory) throws -> Void = { _ in }) throws -> CleanDirectory {
        guard !components.isEmpty, components.allSatisfy(CleanDirectory.validName) else { throw CleanFailure.forbidden }
        let anchor: URL
        if root.path == "/", components.first == "Applications" {
            // Resolve just the startup volume's fixed Applications firmlink.
            // The public and Data-volume views must identify the same directory.
            anchor = URL(fileURLWithPath: "/System/Volumes/Data")
            let publicApps = try CleanDirectory.open(URL(fileURLWithPath: "/Applications")).identity()
            let dataApps = try CleanDirectory.open(anchor).directory("Applications").identity()
            guard publicApps.sameObject(as: dataApps) else { throw CleanFailure.wrongVolume }
        } else { anchor = root }
        var current = try CleanDirectory.open(anchor)
        guard try current.identity().inode.device == device else { throw CleanFailure.wrongVolume }
        try visit(current)
        for name in components.dropLast() {
            if exact { try current.requireExactName(name) }
            current = try current.directory(name)
            guard try current.identity().inode.device == device else { throw CleanFailure.wrongVolume }
            try visit(current)
        }
        if exact { try current.requireExactName(name) }
        return current
    }
}

enum CleanBoundary {
    private static let privateNames: Set<String> = [
        ".git", ".gitmodules", ".gitconfig", ".git-credentials", ".ssh", ".gnupg", ".aws", ".kube",
        ".npmrc", ".pypirc", ".netrc", ".env", ".trash", ".trashes", ".spotlight-v100", ".fileprovider",
        "keychains", "mobile documents", "cloudstorage", "mail downloads", "backups.backupdb"
    ]
    private static let privateHomePaths = [
        "documents", "desktop", "library/mail", "library/photos", "library/messages", "library/accounts",
        "library/application support/macpulse", "library/application support/fileprovider",
        "library/application support/clouddocs", "library/application support/mobilesync",
        "library/launchagents/app.macpulse.monitor.plist"
    ]

    static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func contains(_ url: URL, inside root: URL) -> Bool {
        let candidate = url.pathComponents.map(key)
        let base = root.pathComponents.map(key)
        return candidate.starts(with: base)
    }

    static func protected(_ url: URL, home: URL) -> Bool {
        let parts = url.pathComponents.map(key)
        if parts.contains(where: protectedName) { return true }
        let base = home.pathComponents.map(key)
        guard parts.starts(with: base) else { return false }
        let relative = parts.dropFirst(base.count)
        let path = relative.joined(separator: "/")
        return privateHomePaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) ||
            relative.first == "library" && relative.dropFirst(2).first?.hasPrefix("com.apple.") == true
    }

    private static func protectedName(_ key: String) -> Bool {
        privateNames.contains(key) || key.hasPrefix(".env.") ||
            key.hasSuffix(".photoslibrary") || key.hasSuffix(".backupbundle") || key.hasSuffix(".sparsebundle") ||
            key.hasPrefix("com.apple.photos") || key.hasPrefix("com.apple.mail")
    }

    static func protectedChild(_ name: String, in parent: URL, home: URL) -> Bool {
        let component = key(name)
        if protectedName(component) { return true }
        // The cursor already verified the ancestry. Only a named child can
        // enter a new protected subtree from this parent.
        let path = parent.path
        guard path.hasPrefix(home.path + "/Library/") else { return false }
        if component.hasPrefix("com.apple."), parent.deletingLastPathComponent().path == home.path + "/Library" {
            return true
        }
        if path == home.path + "/Library/Application Support" {
            return ["macpulse", "fileprovider", "clouddocs", "mobilesync", "thunderbird", "outlook",
                    "dropbox", "onedrive", "googledrive", "cloudstorage", "icloud"].contains { component.contains($0) }
        }
        return false
    }

    static func gitMetadata(in directory: CleanDirectory) throws -> Bool {
        if try directory.has(".git") { return true }
        return try directory.has("HEAD") && directory.has("objects") && directory.has("refs")
    }
}
