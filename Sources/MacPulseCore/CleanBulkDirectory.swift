import Darwin
import Foundation

/// Reads directory entry metadata in batches. Only directory descriptors are opened.
final class CleanBulkDirectory {
    struct Entry {
        let name: String
        let inode: CleanInode
        let kind: UInt32
        let flags: UInt32
        let links: UInt32
        let size: CleanSize
        let error: Int32
        let mountPoint: Bool

        var isDirectory: Bool { kind == UInt32(VDIR.rawValue) }
        var isFile: Bool { kind == UInt32(VREG.rawValue) }
        var isLink: Bool { kind == UInt32(VLNK.rawValue) }
        var isDataless: Bool { flags & 0x4000_0000 != 0 }

        init(name: String, inode: CleanInode = .init(device: 0, number: 0), kind: UInt32 = 0,
             flags: UInt32 = 0, links: UInt32 = 0, size: CleanSize = .init(), error: Int32 = 0,
             mountPoint: Bool = false) {
            self.name = name
            self.inode = inode
            self.kind = kind
            self.flags = flags
            self.links = links
            self.size = size
            self.error = error
            self.mountPoint = mountPoint
        }
    }

    private struct Record {
        let buffer: UnsafeMutableRawBufferPointer
        let end: Int
        var offset: Int

        // Darwin aligns fields to four bytes, including the 64-bit fields.
        mutating func read<T>(_ type: T.Type) throws -> T {
            let length = MemoryLayout<T>.size
            guard offset <= end - length else { throw CleanFailure.io(EIO) }
            let value = buffer.loadUnaligned(fromByteOffset: offset, as: type)
            offset += length
            return value
        }
    }

    private static let common = UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
    private static let file = UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE)
    private let directory: CleanDirectory
    private let buffer: UnsafeMutableRawBufferPointer = .allocate(byteCount: 32_768, alignment: 8)
    private var remaining = 0
    private var offset = 0
    private var fallback: CleanDirectoryEntries?

    init(_ directory: CleanDirectory) { self.directory = directory }
    deinit { buffer.deallocate() }

    func next() throws -> Entry? {
        if let fallback { return try fallback.next().map(readEntry) }
        if remaining == 0 {
            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.commonattr = Self.common | UInt32(ATTR_CMN_ERROR) | ATTR_CMN_RETURNED_ATTRS
            request.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS | ATTR_DIR_ALLOCSIZE)
            request.fileattr = Self.file
            repeat {
                remaining = Int(getattrlistbulk(directory.fd, &request, buffer.baseAddress!, buffer.count, 0))
            } while remaining < 0 && errno == EINTR
            if remaining < 0, offset == 0, errno == ENOTSUP {
                fallback = try directory.entries()
                return try fallback?.next().map(readEntry)
            }
            guard remaining >= 0 else { throw CleanFailure.io(errno) }
            guard remaining > 0 else { return nil }
            offset = 0
        }

        let start = offset
        guard start <= buffer.count - 4 else { throw CleanFailure.io(EIO) }
        let length = Int(buffer.loadUnaligned(fromByteOffset: start, as: UInt32.self))
        guard length >= 24, length <= buffer.count - start else { throw CleanFailure.io(EIO) }
        let end = start + length
        offset = end
        remaining -= 1
        var record = Record(buffer: buffer, end: end, offset: start + 4)
        let attrs = try record.read(attribute_set_t.self)
        let error = attrs.commonattr & UInt32(ATTR_CMN_ERROR) != 0 ? try record.read(Int32.self) : 0
        guard attrs.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { throw CleanFailure.io(error == 0 ? EIO : error) }
        let nameField = record.offset
        let nameRef = try record.read(attrreference_t.self)
        let nameStart = nameField + Int(nameRef.attr_dataoffset)
        let nameCount = Int(nameRef.attr_length)
        guard nameStart >= record.offset, nameStart < end, nameCount > 1, nameCount <= end - nameStart,
              buffer[nameStart + nameCount - 1] == 0,
              let name = String(bytes: buffer[nameStart..<(nameStart + nameCount - 1)], encoding: .utf8),
              CleanDirectory.validName(name) else { throw CleanFailure.io(EIO) }
        if error != 0 { return .init(name: name, error: error) }
        guard attrs.commonattr & Self.common == Self.common else { return readEntry(name) }

        record = Record(buffer: buffer, end: nameStart, offset: record.offset)
        let device = try record.read(Int32.self)
        let kind = try record.read(UInt32.self)
        let flags = try record.read(UInt32.self)
        let inode = CleanInode(device: device, number: try record.read(UInt64.self))
        if kind == UInt32(VDIR.rawValue) {
            let mount = attrs.dirattr & UInt32(ATTR_DIR_MOUNTSTATUS) != 0 ? try record.read(UInt32.self) : 0
            let allocated = attrs.dirattr & UInt32(ATTR_DIR_ALLOCSIZE) != 0 ? max(0, try record.read(Int64.self)) : 0
            return .init(name: name, inode: inode, kind: kind, flags: flags,
                         size: .init(allocated: allocated, exclusive: allocated),
                         mountPoint: mount & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0)
        }
        guard kind == UInt32(VREG.rawValue) || kind == UInt32(VLNK.rawValue) else {
            return .init(name: name, inode: inode, kind: kind, flags: flags)
        }
        guard attrs.fileattr & Self.file == Self.file else { return readEntry(name) }
        let links = try record.read(UInt32.self)
        let logical = max(0, try record.read(Int64.self))
        let allocated = max(0, try record.read(Int64.self))
        return .init(name: name, inode: inode, kind: kind, flags: flags, links: links,
                     size: .init(allocated: allocated, logical: logical, exclusive: links > 1 ? 0 : allocated))
    }

    private func readEntry(_ name: String) -> Entry {
        do {
            let info = try directory.identity(name)
            let kind: UInt32 = info.isDirectory ? UInt32(VDIR.rawValue) : info.isFile ? UInt32(VREG.rawValue) :
                info.isLink ? UInt32(VLNK.rawValue) : 0
            return .init(name: name, inode: info.inode, kind: kind, flags: info.flags,
                         links: UInt32(info.links), size: info.size)
        } catch CleanFailure.io(let code) { return .init(name: name, error: code) }
        catch { return .init(name: name, error: EIO) }
    }
}
