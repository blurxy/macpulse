import Foundation

public struct CleanCategorySummary: Codable, Equatable, Sendable {
    public let category: CleanCategory
    public let mappedBytes: Int64?
    public let allocatedCandidateBytesUpperBound: Int64
    public let reviewCount: Int
    public let blockedCount: Int
    public let reclaimableByRule: [String: Int64]?

    private enum CodingKeys: String, CodingKey {
        case category
        case mappedBytes = "mapped_bytes"
        case allocatedCandidateBytesUpperBound = "allocated_candidate_bytes_upper_bound"
        case reviewCount = "review_count"
        case blockedCount = "blocked_count"
        case reclaimableByRule = "reclaimable_by_rule"
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(category, forKey: .category)
        try fields.encode(mappedBytes, forKey: .mappedBytes)
        try fields.encode(allocatedCandidateBytesUpperBound, forKey: .allocatedCandidateBytesUpperBound)
        try fields.encode(reviewCount, forKey: .reviewCount)
        try fields.encode(blockedCount, forKey: .blockedCount)
        try fields.encodeIfPresent(reclaimableByRule, forKey: .reclaimableByRule)
    }
}

public struct CleanSummaryCoverage: Codable, Equatable, Sendable {
    public let partial: Bool
    public let rootsScanned: Int
    public let rootsMissing: Int
    public let rootsBlocked: Int
    public let entriesVisited: Int
    public let reasons: [CleanCoverageReason]

    init(_ coverage: CleanCoverage) {
        partial = coverage.partial
        rootsScanned = coverage.rootsScanned
        rootsMissing = coverage.rootsMissing
        rootsBlocked = coverage.rootsBlocked
        entriesVisited = coverage.entriesVisited
        reasons = coverage.reasons.sorted { $0.rawValue < $1.rawValue }
    }

    private enum CodingKeys: String, CodingKey {
        case partial, reasons
        case rootsScanned = "roots_scanned"
        case rootsMissing = "roots_missing"
        case rootsBlocked = "roots_blocked"
        case entriesVisited = "entries_visited"
    }
}

public struct CleanSummary: Codable, Equatable, Sendable {
    public static let version = 1
    public static let defaultAge = 1800
    public static let ageRange = 30...86_400
    private static let sizeLimit = 16_384
    private static let filename = "scan-summary.json"

    public let schemaVersion: Int
    public let scannedAt: Date
    public let coverage: CleanSummaryCoverage
    public let freeBytes: Int64?
    public let allocatedCandidateBytesUpperBound: Int64
    public let categories: [CleanCategorySummary]

    public init(snapshot: ScanSnapshot) {
        schemaVersion = Self.version
        scannedAt = snapshot.scannedAt
        coverage = .init(snapshot.coverage)
        freeBytes = snapshot.volume.disk?.freeBytes
        allocatedCandidateBytesUpperBound = snapshot.candidateBytes
        categories = CleanCategory.allCases.map { category in
            let rows = (snapshot.candidates + snapshot.largeFiles).filter { $0.category == category }
            return .init(category: category, mappedBytes: snapshot.detailedMappedBytes(in: category),
                allocatedCandidateBytesUpperBound: snapshot.candidateBytes(in: category),
                reviewCount: rows.filter(\.selectable).count, blockedCount: rows.filter { !$0.selectable }.count,
                reclaimableByRule: ScanSnapshot.reclaimableByRule(rows))
        }
    }

    public func publish(in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        try CleanStore(base: directory).locked { root in
            try CleanStore.atomic(data, name: Self.filename, in: root, limit: Self.sizeLimit)
        }
    }

    public enum Status: String, Codable, Sendable { case fresh, stale, partial, noScan = "no_scan", unavailable }

    public struct Result: Sendable {
        public let status: Status
        public let snapshot: CleanSummary?
        public let age: Int?
    }

    public static func read(in directory: URL, now: Date = .now, maxAge: Int = Self.defaultAge) -> Result {
        do {
            let root = try CleanStore(base: directory).open(create: false)
            let data = try root.smallFile(filename, limit: sizeLimit, privateFile: true)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(Self.self, from: data)
            guard snapshot.schemaVersion == version, snapshot.valid else { return .init(status: .unavailable, snapshot: nil, age: nil) }
            let difference = now.timeIntervalSince(snapshot.scannedAt)
            guard difference.isFinite, difference >= -5, difference < Double(Int.max) else {
                return .init(status: .unavailable, snapshot: nil, age: nil)
            }
            let age = max(0, Int(difference))
            return .init(status: age > maxAge ? .stale : snapshot.coverage.partial ? .partial : .fresh,
                         snapshot: snapshot, age: age)
        } catch CleanFailure.io(ENOENT) {
            return .init(status: .noScan, snapshot: nil, age: nil)
        } catch {
            return .init(status: .unavailable, snapshot: nil, age: nil)
        }
    }

    private var valid: Bool {
        guard Set(categories.map(\.category)) == Set(CleanCategory.allCases), categories.count == CleanCategory.allCases.count,
              allocatedCandidateBytesUpperBound >= 0, (freeBytes ?? 0) >= 0,
              coverage.rootsScanned >= 0, coverage.rootsMissing >= 0, coverage.rootsBlocked >= 0, coverage.entriesVisited >= 0
        else { return false }
        return categories.allSatisfy { $0.allocatedCandidateBytesUpperBound >= 0 && ($0.mappedBytes ?? 0) >= 0 &&
            $0.reviewCount >= 0 && $0.blockedCount >= 0 &&
            ($0.reclaimableByRule?.values.allSatisfy { $0 >= 0 } ?? true) }
    }
}
