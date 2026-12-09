import AppKit
import Darwin
import Foundation

public struct CleanProcessID: Codable, Equatable, Hashable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

public enum CleanProcessControl: String, Codable, Sendable {
    case quit, pause, resume

    public var confirmation: String {
        switch self {
        case .quit: return "Quit this app normally. Unsaved work may be lost, and quit cannot be undone."
        case .pause: return "Pause this registered job. It keeps its memory and may stop responding until resumed."
        case .resume: return "Resume this exact paused job."
        }
    }
}

public struct CleanProcessRecord: Identifiable, Equatable, Sendable {
    public enum MemoryKind: String, Sendable { case physicalFootprint = "Physical footprint", resident = "Resident memory" }

    public let id: CleanProcessID
    public let owner: UInt32
    public let name: String
    public let bytes: UInt64
    public let memoryKind: MemoryKind
    public let isUserApplication: Bool
    public let isRegisteredIndependentLeaf: Bool
    public let isExcluded: Bool
    public let isStopped: Bool

    public init(id: CleanProcessID, owner: UInt32, name: String, bytes: UInt64,
                memoryKind: MemoryKind, isUserApplication: Bool, isRegisteredIndependentLeaf: Bool,
                isExcluded: Bool, isStopped: Bool) {
        self.id = id
        self.owner = owner
        self.name = name
        self.bytes = bytes
        self.memoryKind = memoryKind
        self.isUserApplication = isUserApplication
        self.isRegisteredIndependentLeaf = isRegisteredIndependentLeaf
        self.isExcluded = isExcluded
        self.isStopped = isStopped
    }
}

public struct CleanMemoryReview: Sendable {
    public let pressure: Int?
    public let swapBytes: UInt64?
    public let publishedAt: Date?
    public let processes: [CleanProcessRecord]
    public let hasActiveSlot: Bool?

    public init(pressure: Int?, swapBytes: UInt64?, publishedAt: Date?,
                processes: [CleanProcessRecord], hasActiveSlot: Bool?) {
        self.pressure = pressure
        self.swapBytes = swapBytes
        self.publishedAt = publishedAt
        self.processes = processes
        self.hasActiveSlot = hasActiveSlot
    }
}

public protocol CleanProcessBackend: Sendable {
    func lookup(_ pid: Int32) -> CleanProcessRecord?
    func perform(_ control: CleanProcessControl, on target: CleanProcessID) throws
}

public struct CleanProcessActions: Sendable {
    private let backend: any CleanProcessBackend
    private let executor: any CleanPhase2Executor
    private let user: UInt32
    private let activeSlots: @Sendable () throws -> Bool

    public init(backend: any CleanProcessBackend, executor: any CleanPhase2Executor,
                user: UInt32 = getuid(), activeSlots: @escaping @Sendable () throws -> Bool) {
        self.backend = backend
        self.executor = executor
        self.user = user
        self.activeSlots = activeSlots
    }

    public func perform(
        _ control: CleanProcessControl, confirmedTarget target: CleanProcessID,
        resumeRecord: CleanPhase2Undo? = nil
    ) async throws -> CleanPhase2ActionResult {
        if control == .resume, resumeRecord != .resume(target) { throw CleanPhase2Error.consentRequired }
        try Task.checkCancellation()
        return try await executor.execute { journal in
            try validate(target, control: control)
            let recovery: CleanPhase2Undo?
            switch control {
            case .pause, .resume: recovery = .resume(target)
            case .quit: recovery = nil
            }
            return try journal.perform(.process(target, control), recovery: recovery) {
                try validate(target, control: control)
                try backend.perform(control, on: target)
                let deadline = DispatchTime.now().uptimeNanoseconds + 4_000_000_000
                repeat {
                    let current = backend.lookup(target.pid)
                    if control == .quit, current?.id != target {
                        return CleanPhase2ActionResult(changedCount: 1)
                    }
                    if let current, current.id == target, control != .quit,
                       current.isStopped == (control == .pause) {
                        return CleanPhase2ActionResult(changedCount: 1, undo: control == .pause ? recovery : nil)
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                } while DispatchTime.now().uptimeNanoseconds < deadline
                throw CleanPhase2Error.pending
            }
        }
    }

    private func validate(_ target: CleanProcessID, control: CleanProcessControl) throws {
        guard let row = backend.lookup(target.pid), row.id == target else { throw CleanPhase2Error.changed }
        guard user >= 501, row.owner == user, target.pid > 1, !row.isExcluded else {
            throw CleanPhase2Error.ineligible
        }
        switch control {
        case .quit: guard row.isUserApplication, !row.isStopped else { throw CleanPhase2Error.ineligible }
        case .pause: guard row.isRegisteredIndependentLeaf, !row.isStopped else { throw CleanPhase2Error.ineligible }
        case .resume: guard row.isRegisteredIndependentLeaf, row.isStopped else { throw CleanPhase2Error.ineligible }
        }
        if control != .resume, try activeSlots() { throw CleanPhase2Error.busy }
    }
}

public struct CleanLocalProcesses: CleanProcessBackend {
    public init() {}

    public func review(directory: URL, limit: Int = 20) -> CleanMemoryReview {
        let snapshot = (try? CleanPhase2Files.read(AgentState.url(in: directory), limit: 256_000))
            .flatMap { try? JSONDecoder().decode(AgentState.self, from: $0.0) }
            .flatMap { $0.isFresh(at: .now) ? $0 : nil }
        let memory = snapshot?.sample.reading?.memory
        let pids = listPIDs()
        let rows = pids.compactMap { lookup($0) }
            .sorted { ($0.bytes, $0.id.pid) > ($1.bytes, $1.id.pid) }
        var level: Int32 = 0
        var length = MemoryLayout<Int32>.size
        let pressure: Int?
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &length, nil, 0) == 0 {
            pressure = [1: 0, 2: 1, 4: 2][level]
        } else {
            pressure = nil
        }
        return CleanMemoryReview(pressure: memory?.pressureLevel ?? pressure, swapBytes: memory?.swapUsage,
                                 publishedAt: snapshot?.publishedAt, processes: Array(rows.prefix(max(0, limit))),
                                 hasActiveSlot: try? !SlotStore(directory: directory).status().isEmpty)
    }

    public func lookup(_ pid: Int32) -> CleanProcessRecord? {
        guard let info = Self.bsd(pid), info.pbi_status != UInt32(SZOMB) else { return nil }
        let id = CleanProcessID(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        let own = info.pbi_uid == getuid() && info.pbi_ruid == getuid()
        let app: NSRunningApplication? = own ? NSRunningApplication(processIdentifier: pid) : nil
        let path = app?.bundleURL?.standardizedFileURL.path
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/"
        let plausible = path.map { $0.hasPrefix("/Applications/") || $0.hasPrefix(homeApps) } ?? false
        let bundleID = app?.bundleIdentifier
        let isApp = plausible && bundleID.map { !$0.hasPrefix("com.apple.") } == true
            && app?.activationPolicy == .regular
        var usage = rusage_info_v2()
        let hasFootprint = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) == 0
            }
        }
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let hasResident = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size
        var nameBytes = info.pbi_comm
        let processName = withUnsafeBytes(of: &nameBytes) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        let appName: String? = app.flatMap { $0.localizedName }
        let name = appName ?? processName
        let footprint = hasFootprint ? usage.ri_phys_footprint : 0
        return CleanProcessRecord(id: id, owner: info.pbi_uid, name: name,
            bytes: footprint > 0 ? footprint : (hasResident ? task.pti_resident_size : 0),
            memoryKind: footprint > 0 ? .physicalFootprint : .resident,
            isUserApplication: isApp, isRegisteredIndependentLeaf: false,
            isExcluded: !own || !isApp || isAncestor(pid) || bundleID?.lowercased().hasSuffix(".macpulse") == true,
            isStopped: info.pbi_status == UInt32(SSTOP))
    }

    public func perform(_ control: CleanProcessControl, on target: CleanProcessID) throws {
        guard control == .quit, let current = lookup(target.pid), current.id == target,
              current.owner == getuid(), current.isUserApplication, !current.isExcluded,
              let application = NSRunningApplication(processIdentifier: target.pid) else {
            throw CleanPhase2Error.ineligible
        }
        guard application.terminate() else { throw CleanPhase2Error.verificationFailed }
    }

    private static func bsd(_ pid: Int32) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private func isAncestor(_ pid: Int32) -> Bool {
        var current = getpid()
        for _ in 0..<64 {
            if current == pid { return true }
            if current <= 1 { return false }
            guard let parent = Self.bsd(current)?.pbi_ppid, parent != current else { return true }
            current = Int32(parent)
        }
        return true
    }

    private func listPIDs() -> [Int32] {
        var pids = [Int32](repeating: 0, count: 16_384)
        let bytes = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count)) }
        return Array(pids.prefix(max(0, Int(bytes)) / MemoryLayout<Int32>.size).filter { $0 > 0 })
    }
}
