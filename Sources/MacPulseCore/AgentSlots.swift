import Darwin
import Foundation

public enum SlotKind: String, Codable, CaseIterable, Sendable {
    case gpuModel = "gpu_model"
    case heavyBuild = "heavy_build"
}

public struct ProcessStart: Codable, Equatable, Sendable {
    let seconds: UInt64
    let microseconds: UInt64

    static func live(_ pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_status != UInt32(SZOMB) else { return nil }
        return Self(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

public struct SlotHold: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: SlotKind
    public let agent: String
    public let reason: String
    public let claimedAt: Date
    public let expiresAt: Date
    public let pid: Int32?
    let processStart: ProcessStart?

    public func secondsRemaining(at time: Date) -> Int {
        Int(ceil(max(0, expiresAt.timeIntervalSince(time))))
    }
}

public struct SlotStore: Sendable {
    public enum Claim: Equatable {
        case held(SlotHold), busy(SlotHold)
    }

    public enum ClaimError: LocalizedError {
        case invalidReason, invalidAgent, invalidMinutes, deadProcess

        public var errorDescription: String? {
            switch self {
            case .invalidReason: return "Give a reason between 1 and 240 characters on one line."
            case .invalidAgent: return "Give an agent name between 1 and 80 characters on one line."
            case .invalidMinutes: return "Minutes must be a positive integer."
            case .deadProcess: return "The supplied PID does not identify a live, readable process."
            }
        }
    }

    public static let defaultMinutes = 60
    public static let defaultCapMinutes = 240
    private let directory: URL
    private let now: @Sendable () -> Date
    private let processStart: @Sendable (Int32) -> ProcessStart?
    private var url: URL { directory.appendingPathComponent("agent-slots.json") }

    public init(directory: URL) {
        self.init(directory: directory, now: { Date() }, processStart: { ProcessStart.live($0) })
    }

    init(directory: URL, now: @escaping @Sendable () -> Date,
         processStart: @escaping @Sendable (Int32) -> ProcessStart?) {
        self.directory = directory
        self.now = now
        self.processStart = processStart
    }

    /// Readers see a whole snapshot through atomic replacement. Mutations use the separate lock inode.
    public func status() throws -> [SlotHold] { try loadActive(at: now()) }

    public func claim(kind: SlotKind, reason: String, agent: String, minutes: Int = Self.defaultMinutes,
                      cap: Int = Self.defaultCapMinutes, pid: Int32? = nil) throws -> Claim {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...240).contains(reason.count), reason.rangeOfCharacter(from: .newlines) == nil else {
            throw ClaimError.invalidReason
        }
        guard (1...80).contains(agent.count), agent.rangeOfCharacter(from: .newlines) == nil else {
            throw ClaimError.invalidAgent
        }
        guard minutes > 0, (1...1440).contains(cap) else { throw ClaimError.invalidMinutes }
        return try withLock {
            let time = now()
            var holds = try loadActive(at: time)
            if let hold = holds.first(where: { $0.kind == kind }) { return .busy(hold) }
            let start = pid.flatMap(processStart)
            if pid != nil, start == nil { throw ClaimError.deadProcess }
            let hold = SlotHold(id: "hold:" + UUID().uuidString.lowercased(), kind: kind,
                                agent: agent, reason: reason, claimedAt: time,
                                expiresAt: time.addingTimeInterval(Double(min(minutes, cap)) * 60),
                                pid: pid, processStart: start)
            holds.append(hold)
            try save(holds)
            return .held(hold)
        }
    }

    @discardableResult
    public func release(_ id: String) throws -> Bool {
        try withLock {
            let holds = try loadActive(at: now())
            let remaining = holds.filter { $0.id != id }
            guard remaining.count < holds.count else { return false }
            try save(remaining)
            return true
        }
    }

    private func loadActive(at time: Date) throws -> [SlotHold] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([SlotHold].self, from: data).filter { hold in
            guard hold.expiresAt > time else { return false }
            guard let pid = hold.pid else { return true }
            guard let start = hold.processStart else { return false }
            return processStart(pid) == start
        }
    }

    private func save(_ holds: [SlotHold]) throws {
        try JSONEncoder().encode(holds).write(to: url, options: .atomic)
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(".agent-slots.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }
}
