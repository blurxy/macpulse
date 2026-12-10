import Darwin
import Foundation

public enum MacPulseData {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacPulse")
    }

    public static var macmon: URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        return directories.filter { $0.hasPrefix("/") }.map { $0 + "/macmon" }
            .first(where: FileManager.default.isExecutableFile).map { URL(fileURLWithPath: $0) }
    }
}

public struct AgentModel: Codable, Equatable, Sendable {
    public let name: String
    public let runtime: ModelRuntime
    public let memoryBytes: UInt64
    public let gpuSharePercent: Double?

    public init(name: String, runtime: ModelRuntime, memoryBytes: UInt64, gpuSharePercent: Double?) {
        self.name = name
        self.runtime = runtime
        self.memoryBytes = memoryBytes
        self.gpuSharePercent = gpuSharePercent
    }
}

public struct AgentState: Codable, Sendable {
    public let publishedAt: Date
    public let sample: SystemSample
    public let intervalSeconds: Double
    public let heatEventOngoing: Bool
    public let models: [AgentModel]
    public let fleet: FleetSnapshot?

    public init(publishedAt: Date = .now, sample: SystemSample, intervalSeconds: Double, heatEventOngoing: Bool,
                models: [AgentModel], fleet: FleetSnapshot? = nil) {
        self.publishedAt = publishedAt
        self.sample = sample
        self.intervalSeconds = intervalSeconds
        self.heatEventOngoing = heatEventOngoing
        self.models = models
        self.fleet = fleet
    }

    public func isFresh(at now: Date) -> Bool {
        let threshold = max(4, intervalSeconds) * 2 + 1
        return (0...threshold).contains(now.timeIntervalSince(publishedAt)) &&
            (0...threshold).contains(now.timeIntervalSince(sample.time))
    }

    public static func url(in directory: URL) -> URL { directory.appendingPathComponent("agent-state.json") }

    public static func monitorIsRunning(in directory: URL) throws -> Bool {
        let fd = open(directory.appendingPathComponent(".lock").path, O_RDONLY | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return false }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        if errno == EWOULDBLOCK { return true }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

public struct AgentStateWriter {
    private var last: AgentState?
    private var lastUptime: TimeInterval?

    public init() {}

    public mutating func publish(_ state: AgentState, to url: URL, uptime: TimeInterval) throws {
        let changed = last.map {
            $0.fleet != state.fleet || $0.heatEventOngoing != state.heatEventOngoing ||
                $0.sample.thermal != state.sample.thermal ||
                ($0.sample.reading == nil) != (state.sample.reading == nil)
        } ?? true
        guard changed || uptime - (lastUptime ?? uptime) >= 3.9 else { return }
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        last = state
        lastUptime = uptime
    }
}

public struct ObservedHold: Codable, Identifiable, Sendable {
    public let hold: SlotHold
    public let observedAt: Date
    public var id: String { hold.id }

    public init(hold: SlotHold, observedAt: Date) {
        self.hold = hold
        self.observedAt = observedAt
    }
}
