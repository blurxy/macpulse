import CryptoKit
import Darwin
import Foundation
import ImageIO
import Vision

public struct DuplicateSet: Identifiable, Sendable {
    public var id: URL { retained.id }
    public let retained: CleanStorageEntry
    public let copies: [CleanStorageEntry]
}

public struct SimilarImageGroup: Identifiable, Sendable {
    public var id: URL { representative.id }
    public let representative: CleanStorageEntry
    public let similar: [CleanStorageEntry]
}

public enum CleanDuplicateSearch {
    public static func exact(in preview: CleanStoragePreview, byteBudget: Int64 = 512 * 1024 * 1024)
        throws -> [DuplicateSet] {
        let sized = Dictionary(grouping: preview.entries.filter { $0.logicalBytes > 0 }, by: \.logicalBytes)
        var matches: [DuplicateSet] = []
        var budget = byteBudget
        for size in sized.keys.sorted() {
            guard let group = sized[size], group.count > 1 else { continue }
            let entries = group.sorted { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }
            var hashed: [SHA256.Digest: [CleanStorageEntry]] = [:]
            var seen: [Int32: Set<UInt64>] = [:]
            for file in entries where seen[file.identity.device, default: []].insert(file.identity.inode).inserted {
                try Task.checkCancellation()
                guard size <= budget else { throw CleanPhase2Error.unavailable }
                budget -= size
                guard let digest = try? hash(file) else { continue }
                hashed[digest, default: []].append(file)
            }
            for matchesInHash in hashed.values {
                guard let first = matchesInHash.first, matchesInHash.count > 1 else { continue }
                var confirmed: [CleanStorageEntry] = []
                for file in matchesInHash.dropFirst() {
                    guard size <= budget / 2 else { throw CleanPhase2Error.unavailable }
                    budget -= size * 2
                    if (try? equal(first, file)) == true { confirmed.append(file) }
                }
                if !confirmed.isEmpty { matches.append(.init(retained: first, copies: confirmed)) }
            }
        }
        return matches.sorted { $0.retained.url.path < $1.retained.url.path }
    }

    public static func similarImages(in preview: CleanStoragePreview, limit: Int = 48) throws -> [SimilarImageGroup] {
        var prints: [(CleanStorageEntry, VNFeaturePrintObservation)] = []
        let extensions = ["jpg", "jpeg", "heic", "png", "webp", "tif", "tiff"]
        for entry in preview.entries.filter({
            extensions.contains($0.url.pathExtension.lowercased()) && (1...12_000_000).contains($0.logicalBytes)
        }).prefix(min(64, max(0, limit))) {
            try Task.checkCancellation()
            guard let (contents, _) = try? CleanPhase2Files.read(entry.url, limit: 12_000_000),
                  let source = CGImageSourceCreateWithData(contents as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                  ] as CFDictionary) else { continue }
            let request = VNGenerateImageFeaturePrintRequest()
            try VNImageRequestHandler(cgImage: image).perform([request])
            if let observation = request.results?.first { prints.append((entry, observation)) }
        }
        var assigned: Set<URL> = []
        var groups: [SimilarImageGroup] = []
        for (index, candidate) in prints.enumerated() where !assigned.contains(candidate.0.id) {
            var close: [CleanStorageEntry] = []
            for other in prints.dropFirst(index + 1) where !assigned.contains(other.0.id) {
                var distance: Float = 0
                if (try? candidate.1.computeDistance(&distance, to: other.1)) != nil, distance < 0.18 {
                    assigned.insert(other.0.id)
                    close.append(other.0)
                }
            }
            if !close.isEmpty { groups.append(.init(representative: candidate.0, similar: close)) }
        }
        return groups
    }

    private static func open(_ file: CleanStorageEntry) throws -> FileHandle {
        let fd = try CleanPhase2Files.openExisting(file.url)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try validate(handle, file: file)
        return handle
    }

    private static func validate(_ handle: FileHandle, file: CleanStorageEntry) throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, CleanPhase2FileIdentity(info) == file.identity,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw CleanPhase2Error.changed }
    }

    private static func hash(_ file: CleanStorageEntry) throws -> SHA256.Digest {
        let handle = try open(file)
        defer { try? handle.close() }
        var hash = SHA256()
        var length = file.logicalBytes
        while length > 0 {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: Int(min(length, 128 * 1024))),
                  !chunk.isEmpty else { throw CleanPhase2Error.changed }
            hash.update(data: chunk)
            length -= Int64(chunk.count)
        }
        try validate(handle, file: file)
        return hash.finalize()
    }

    private static func equal(_ left: CleanStorageEntry, _ right: CleanStorageEntry) throws -> Bool {
        let first = try open(left)
        defer { try? first.close() }
        let second = try open(right)
        defer { try? second.close() }
        var length = left.logicalBytes
        while length > 0 {
            try Task.checkCancellation()
            let count = Int(min(length, 128 * 1024))
            guard let a = try first.read(upToCount: count), let b = try second.read(upToCount: count),
                  a.count == count, b.count == count, a == b else { return false }
            length -= Int64(count)
        }
        try validate(first, file: left)
        try validate(second, file: right)
        return true
    }
}
