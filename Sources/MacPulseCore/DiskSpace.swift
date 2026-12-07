import Foundation

/// Free space on the volume that holds the home folder, as `df` reports it (purgeable space is not counted).
public struct DiskSpace: Codable, Equatable, Sendable {
    public let freeBytes: Int64
    public let totalBytes: Int64

    public init(freeBytes: Int64, totalBytes: Int64) {
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
    }

    public var freeGB: Double { Double(freeBytes) / 1_000_000_000 }
    public var totalGB: Double { Double(totalBytes) / 1_000_000_000 }

    public func isLow(thresholdGB: Double) -> Bool { thresholdGB > 0 && freeGB < thresholdGB }

    public static func read(at url: URL = FileManager.default.homeDirectoryForCurrentUser) -> DiskSpace? {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
              let free = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity else { return nil }
        return DiskSpace(freeBytes: Int64(free), totalBytes: Int64(total))
    }
}

/// Decides when to warn about low disk: once per drop below the threshold, re-armed only after free space
/// recovers past the threshold plus a margin, and never more often than the cooldown (which also covers app restarts).
public struct DiskWatch: Equatable, Sendable {
    public static let rearmMarginGB = 1.0
    public static let cooldown: TimeInterval = 3_600

    public private(set) var armed = true
    public private(set) var lastAlert: Date?

    public init(lastAlert: Date? = nil) { self.lastAlert = lastAlert }

    /// Returns true when a warning should be shown now.
    public mutating func update(_ disk: DiskSpace, thresholdGB: Double, at now: Date) -> Bool {
        guard thresholdGB > 0 else { armed = true; return false }
        if disk.freeGB >= thresholdGB + Self.rearmMarginGB { armed = true }
        guard armed, disk.isLow(thresholdGB: thresholdGB) else { return false }
        if let lastAlert, now.timeIntervalSince(lastAlert) < Self.cooldown, now >= lastAlert { return false }
        armed = false
        lastAlert = now
        return true
    }
}
