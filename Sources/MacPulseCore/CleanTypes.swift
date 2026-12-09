import Foundation

public enum CleanCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case aiModels = "ai_models"
    case developer
    case appLeftovers = "app_leftovers"
    case systemData = "system_data"

    public var id: Self { self }
    public var title: String {
        switch self {
        case .aiModels: return "AI models"
        case .developer: return "Developer"
        case .appLeftovers: return "App leftovers"
        case .systemData: return "System data"
        }
    }

    public var scope: String {
        switch self {
        case .aiModels: return "Local weights and download caches"
        case .developer: return "Build output and package caches"
        case .appLeftovers: return "Applications and their data"
        case .systemData: return "Caches, logs and shared storage"
        }
    }
}

public enum CleanRisk: String, Codable, Sendable {
    case safe, inspect, keep

    public var label: String { rawValue.capitalized }
}

public enum CleanCoverageReason: String, CaseIterable, Codable, Hashable, Sendable {
    case permissionDenied = "permission_denied"
    case protectedLocation = "protected_location"
    case inaccessible
    case changed
    case timeBudget = "time_budget"
    case scanLimit = "scan_limit"
    case metadataUnavailable = "metadata_unavailable"
}

public struct CleanCoverage: Equatable, Codable, Sendable {
    public var rootsScanned = 0
    public var rootsMissing = 0
    public var rootsBlocked = 0
    public var entriesVisited = 0
    public var reasons: Set<CleanCoverageReason> = []
    public var partial: Bool {
        reasons.contains { $0 != .protectedLocation }
    }

    public init() {}
}

public struct CleanSize: Equatable, Codable, Sendable {
    public var allocated: Int64
    public var logical: Int64
    public var exclusive: Int64

    public init(allocated: Int64 = 0, logical: Int64 = 0, exclusive: Int64 = 0) {
        self.allocated = allocated
        self.logical = logical
        self.exclusive = exclusive
    }

    mutating func add(_ other: Self) {
        allocated = Self.add(allocated, other.allocated)
        logical = Self.add(logical, other.logical)
        exclusive = Self.add(exclusive, other.exclusive)
    }

    static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }
}

public struct VolumeAccounting: Equatable, Codable, Sendable {
    public var disk: DiskSpace?
    public var mountPoint: String?
    public var volumeUUID: String?
    public var containerBytes: Int64?
    public var potentiallyAvailableBytes: Int64?
    public var snapshotCount: Int?
    public var timeMachineSnapshotCount: Int?
    public var mappedBytes: Int64

    public init(disk: DiskSpace?, mountPoint: String? = nil, volumeUUID: String? = nil, containerBytes: Int64? = nil,
                potentiallyAvailableBytes: Int64? = nil, snapshotCount: Int? = nil, timeMachineSnapshotCount: Int? = nil,
                mappedBytes: Int64 = 0) {
        self.disk = disk
        self.mountPoint = mountPoint
        self.volumeUUID = volumeUUID
        self.containerBytes = containerBytes
        self.potentiallyAvailableBytes = potentiallyAvailableBytes
        self.snapshotCount = snapshotCount
        self.timeMachineSnapshotCount = timeMachineSnapshotCount
        self.mappedBytes = mappedBytes
    }

    public var unattributedBytes: Int64? {
        disk.map { max(0, $0.totalBytes - $0.freeBytes - mappedBytes) }
    }
}

public struct CleanCandidate: Identifiable, Sendable {
    public let id: UUID
    public let category: CleanCategory
    public let title: String
    public let owner: String
    public let url: URL
    public let size: CleanSize
    public let modified: Date?
    public let lastOpened: Date?
    public let native: CleanNativeAction?
    public let sharedBytes: Int64
    public let risk: CleanRisk
    public let evidence: String
    public let effect: String
    public let handoff: CleanHandoff?
    let objects: [CleanReviewedObject]

    public var selectable: Bool { risk != .keep && (!objects.isEmpty || native != nil) }
    public var qualifiesForLiveMove: Bool {
        selectable && (native != nil || !objects.isEmpty && objects.allSatisfy { CleanRelease.qualifiedTrashRules.contains($0.rule) })
    }

    public var originalPaths: [URL] { objects.isEmpty ? [url] : objects.map(\.location.url) }

    public static func kept(category: CleanCategory, title: String, owner: String, url: URL,
                            size: CleanSize, evidence: String) -> Self {
        .init(category: category, title: title, owner: owner, url: url, size: size,
              risk: .keep, evidence: evidence, effect: "Kept in place.")
    }

    init(id: UUID = UUID(), category: CleanCategory, title: String, owner: String, url: URL, size: CleanSize,
         modified: Date? = nil, lastOpened: Date? = nil, sharedBytes: Int64 = 0,
         native: CleanNativeAction? = nil, risk: CleanRisk, evidence: String, effect: String, handoff: CleanHandoff? = nil,
         objects: [CleanReviewedObject] = []) {
        self.id = id
        self.category = category
        self.title = title
        self.owner = owner
        self.url = url
        self.size = size
        self.modified = modified
        self.lastOpened = lastOpened
        self.sharedBytes = sharedBytes
        self.native = native
        self.risk = risk
        self.evidence = evidence
        self.effect = effect
        self.handoff = handoff
        self.objects = objects
    }
}

public enum CleanHandoff: String, Sendable {
    case docker, simulators, xcode, ollama, huggingFace, lmStudio, pnpm, homebrew, uv, vendor, loginItems, spotlight

    public var title: String {
        switch self {
        case .docker: return "Open Docker Desktop"
        case .simulators: return "Open Xcode device guidance"
        case .xcode: return "Open Xcode"
        case .ollama: return "Open Ollama model guidance"
        case .huggingFace: return "Open Hugging Face cache guidance"
        case .lmStudio: return "Open LM Studio"
        case .pnpm: return "Open pnpm store guidance"
        case .homebrew: return "Open Homebrew cache guidance"
        case .uv: return "Open uv cache guidance"
        case .vendor: return "Show app in Finder"
        case .loginItems: return "Open Login Items & Extensions"
        case .spotlight: return "Open Spotlight reindex guidance"
        }
    }
}

public struct CleanScanIssue: Identifiable, Sendable {
    public var id: String { "\(location):\(reason.rawValue)" }
    public let location: String
    public let reason: CleanCoverageReason
    public let detail: String
}

public struct CleanMapRow: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let title: String
    public let category: CleanCategory
    public let size: CleanSize
    public let entries: Int
    public let partial: Bool
    public let isInventorySummary: Bool

    public init(url: URL, title: String, category: CleanCategory, size: CleanSize, entries: Int, partial: Bool,
                isInventorySummary: Bool = false) {
        self.url = url
        self.title = title
        self.category = category
        self.size = size
        self.entries = entries
        self.partial = partial
        self.isInventorySummary = isInventorySummary
    }
}

public struct ScanSnapshot: Identifiable, Sendable {
    public let id: UUID
    public let scannedAt: Date
    public let coverage: CleanCoverage
    public let volume: VolumeAccounting
    public let map: [CleanMapRow]
    public let candidates: [CleanCandidate]
    public let issues: [CleanScanIssue]
    public let canContinue: Bool
    public let slotKinds: Set<SlotKind>?
    public let largeFiles: [CleanCandidate]
    public let fullDiskAccess: Bool
    public let trashBytes: Int64?

    public var reclaimableByRule: [String: Int64] {
        Self.reclaimableByRule(candidates + largeFiles)
    }

    static func reclaimableByRule(_ rows: [CleanCandidate]) -> [String: Int64] {
        rows.filter(\.qualifiesForLiveMove).reduce(into: [:]) { totals, row in
            guard let rule = row.native?.ruleLabel ?? row.objects.first?.rule.rawValue else { return }
            totals[rule] = CleanSize.add(totals[rule, default: 0], row.size.exclusive)
        }
    }

    public var candidateBytes: Int64 {
        reclaimableByRule.values.reduce(0, CleanSize.add)
    }

    public init(id: UUID = UUID(), scannedAt: Date = .now, coverage: CleanCoverage,
                volume: VolumeAccounting, map: [CleanMapRow] = [], candidates: [CleanCandidate] = [],
                issues: [CleanScanIssue] = [], canContinue: Bool = false, slotKinds: Set<SlotKind>? = nil,
                largeFiles: [CleanCandidate] = [], fullDiskAccess: Bool = false, trashBytes: Int64? = nil) {
        self.id = id
        self.scannedAt = scannedAt
        self.coverage = coverage
        self.volume = volume
        self.map = map
        self.candidates = candidates
        self.issues = issues
        self.canContinue = canContinue
        self.slotKinds = slotKinds
        self.largeFiles = largeFiles
        self.fullDiskAccess = fullDiskAccess
        self.trashBytes = trashBytes
    }

    public func detailedMappedBytes(in category: CleanCategory) -> Int64? {
        // Top-level inventory also includes detailed child locations. Keep
        // those subtotals available in the map without adding them again.
        map.lazy.filter { $0.category == category && !$0.isInventorySummary }
            .reduce(nil as Int64?) { CleanSize.add($0 ?? 0, $1.size.allocated) }
    }

    public func candidateBytes(in category: CleanCategory) -> Int64 {
        (candidates + largeFiles).lazy.filter { $0.category == category && $0.qualifiesForLiveMove }
            .reduce(0) { CleanSize.add($0, $1.size.exclusive) }
    }

    public func removing(_ ids: Set<UUID>, disk: DiskSpace?) -> Self {
        var current = volume
        current.disk = disk ?? current.disk
        return .init(scannedAt: scannedAt, coverage: coverage, volume: current, map: map,
                     candidates: candidates.filter { !ids.contains($0.id) }, issues: issues, slotKinds: slotKinds,
                     largeFiles: largeFiles.filter { !ids.contains($0.id) }, fullDiskAccess: fullDiskAccess)
    }
}

public struct CleanProgress: Sendable {
    public let category: CleanCategory
    public let entries: Int
    public let latestIssue: CleanScanIssue?
    public let mappedBytes: Int64
    public let area: String?

    public init(category: CleanCategory, entries: Int, latestIssue: CleanScanIssue? = nil,
                mappedBytes: Int64 = 0, area: String? = nil) {
        self.category = category
        self.entries = entries
        self.latestIssue = latestIssue
        self.mappedBytes = mappedBytes
        self.area = area
    }
}

public enum CleanFailure: LocalizedError, Equatable {
    case forbidden, changed, unsupported, locked, wrongVolume, notOwned, incomplete, occupied, unavailable
    case io(Int32)

    public var errorDescription: String? {
        switch self {
        case .forbidden: return "This location or its contents are protected."
        case .changed: return "This item changed since review. Scan and review it again."
        case .unsupported: return "The installed layout or ownership could not be verified."
        case .locked: return "A related process, build, download or Clean operation is active."
        case .wrongVolume: return "The item and recovery location must be on the home volume."
        case .notOwned: return "Current-user ownership and write access are required."
        case .incomplete: return "Inspection was incomplete. This item stays in place."
        case .occupied: return "The original location already has an item."
        case .unavailable: return "The item or its original parent is unavailable."
        case .io(let code): return String(cString: strerror(code))
        }
    }
}
