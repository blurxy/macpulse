import Darwin
import Foundation

/// Only aggregate observations enter the private publication file or the MCP response.
public struct CleanPhase2Summary: Codable, Equatable, Sendable {
    public enum Area: String, CaseIterable, Codable, Sendable { case security, memory, browsers, diagnostics, updates }
    public enum Coverage: String, Codable, Sendable { case complete, partial }
    public enum Status: String, Sendable { case fresh, stale, partial, noReview = "no_review", unavailable }
    public struct Observation: Codable, Equatable, Sendable {
        public let area: Area
        public let observedAt: Date
        public let coverage: Coverage
        public let reviewedCount: Int
        public let flaggedCount: Int?
        public let pressureLevel: Int?

        public init(area: Area, observedAt: Date = .now, coverage: Coverage, reviewedCount: Int,
                    flaggedCount: Int? = nil, pressureLevel: Int? = nil) {
            self.area = area
            self.observedAt = observedAt
            self.coverage = coverage
            self.reviewedCount = reviewedCount
            self.flaggedCount = flaggedCount
            self.pressureLevel = pressureLevel
        }
    }
    public struct Read: Sendable {
        public let status: Status
        public let ageSeconds: Int?
        public let observation: Observation?
    }

    public static let schemaVersion = 1
    private let schemaVersion: Int
    private let observations: [Observation]
    private static let filename = "phase2-review-summary.json"

    public init(observations: [Observation]) {
        schemaVersion = Self.schemaVersion
        self.observations = observations
    }

    public static func read(_ area: Area, in directory: URL, maxAge: Int = 1_800, now: Date = .now) -> Read {
        let url = directory.appendingPathComponent("Clean").appendingPathComponent(filename)
        do {
            let (contents, _) = try CleanPhase2Files.read(url, limit: 16_384, privateOwner: getuid())
            let payload = try JSONDecoder().decode(Self.self, from: contents)
            try payload.validate()
            guard let observation = payload.observations.first(where: { $0.area == area }) else {
                return .init(status: .noReview, ageSeconds: nil, observation: nil)
            }
            let age = now.timeIntervalSince(observation.observedAt)
            guard age.isFinite, age > -5, age < Double(Int32.max), (30...86_400).contains(maxAge) else {
                throw CleanPhase2Error.unavailable
            }
            let elapsed = max(0, Int(age))
            let status: Status = elapsed > maxAge ? .stale : (observation.coverage == .partial ? .partial : .fresh)
            return .init(status: status, ageSeconds: elapsed, observation: observation)
        } catch CocoaError.fileReadNoSuchFile {
            return .init(status: .noReview, ageSeconds: nil, observation: nil)
        } catch {
            return .init(status: .unavailable, ageSeconds: nil, observation: nil)
        }
    }

    /// The selected data directory and Clean child must already be private and
    /// initialized by the app host. The MCP server calls only read.
    public func publish(in directory: URL) throws {
        try validate()
        let target = directory.appendingPathComponent("Clean")
        let fd = try CleanPhase2Files.openExisting(target, flags: O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw CleanPhase2Error.unavailable
        }
        let scratch = ".phase2-" + UUID().uuidString
        let output = openat(fd, scratch, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw CleanPhase2Error.unavailable }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlinkat(fd, scratch, 0)
        }
        try handle.write(contentsOf: JSONEncoder().encode(self))
        guard fsync(output) == 0, renameat(fd, scratch, fd, Self.filename) == 0 else {
            throw CleanPhase2Error.unavailable
        }
    }

    private func validate() throws {
        guard schemaVersion == Self.schemaVersion, observations.count <= Area.allCases.count,
              Set(observations.map(\.area)).count == observations.count,
              observations.allSatisfy({ observation in
                  (0...100_000).contains(observation.reviewedCount)
                    && (observation.flaggedCount.map { (0...observation.reviewedCount).contains($0) } ?? true)
                    && (observation.pressureLevel.map { (0...4).contains($0) } ?? true)
              }) else { throw CleanPhase2Error.unavailable }
    }
}
