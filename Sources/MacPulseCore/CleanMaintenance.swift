import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

public enum MaintenanceAction: String, CaseIterable, Identifiable, Sendable {
    case dns, spotlight, launchServices, periodicDaily, periodicWeekly, periodicMonthly, periodicReview

    public var id: Self { self }
    public var title: String {
        switch self {
        case .dns: return "Refresh DNS caches"
        case .spotlight: return "Reindex Spotlight"
        case .launchServices: return "Refresh Open With"
        case .periodicDaily: return "Run Apple's daily task"
        case .periodicWeekly: return "Run Apple's weekly task"
        case .periodicMonthly: return "Run Apple's monthly task"
        case .periodicReview: return "Periodic maintenance review"
        }
    }

    public var effect: String {
        switch self {
        case .dns: return "Requests a system resolver refresh. Lookups can be temporarily slower."
        case .spotlight: return "Rebuilds the startup volume index. Search results may be incomplete during indexing."
        case .launchServices: return "Collects stale user registrations and rescans the user domain. Open With choices can change."
        case .periodicDaily, .periodicWeekly, .periodicMonthly:
            return "Runs a fixed Apple job. It can rotate system logs and remove operating system temporary data."
        case .periodicReview: return "Shows current disk, load and cache review measurements."
        }
    }

    public var needsAdmin: Bool {
        switch self {
        case .dns, .spotlight, .periodicDaily, .periodicWeekly, .periodicMonthly: return true
        default: return false
        }
    }

    fileprivate var rootCommand: String? {
        switch self {
        case .dns: return "/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder"
        case .spotlight: return "/usr/bin/mdutil -E /"
        case .periodicDaily: return "/usr/sbin/periodic daily"
        case .periodicWeekly: return "/usr/sbin/periodic weekly"
        case .periodicMonthly: return "/usr/sbin/periodic monthly"
        default: return nil
        }
    }

    fileprivate var cadence: String? {
        switch self {
        case .periodicDaily: return "daily"
        case .periodicWeekly: return "weekly"
        case .periodicMonthly: return "monthly"
        default: return nil
        }
    }
}

public struct MaintenanceAvailability: Sendable {
    public let enabled: Bool
    public let reason: String?
}

public struct MaintenanceMeasurement: Sendable {
    public let sampledAt: Date
    public let sampleCount: Int
    public let freeBytes: Int64?
    public let cpuPercent: Double?
    public let pressure: String?
    public let metric: Double?
    public let count: Int?
    public let detail: String
    let fingerprint: Set<String>?
}

public struct MaintenanceResult: Sendable {
    public enum Outcome: String, Sendable { case completed, cancelled, denied, pending, failed }
    public let outcome: Outcome
    public let elapsed: TimeInterval
    public let before: MaintenanceMeasurement
    public let after: MaintenanceMeasurement
    public var observationsChanged: Bool? {
        guard let first = before.fingerprint, let second = after.fingerprint else { return nil }
        return first != second
    }
}

public actor CleanMaintenance {
    static let registration = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    private let directory: URL
    private let home: URL
    private let commands: CleanCommandRunner
    private let os: OperatingSystemVersion
    private let qualified: Bool
    private let settle: TimeInterval

    public init(directory: URL, isolated: Bool) {
        self.init(directory: directory, home: FileManager.default.homeDirectoryForCurrentUser, commands: .system,
                  os: ProcessInfo.processInfo.operatingSystemVersion,
                  qualified: !isolated && CleanRelease.serviceActionsQualified, settle: 30)
    }

    init(directory: URL, home: URL, commands: CleanCommandRunner, os: OperatingSystemVersion,
         qualified: Bool, settle: TimeInterval) {
        self.directory = directory
        self.home = home
        self.commands = commands
        self.os = os
        self.qualified = qualified
        self.settle = settle
    }

    public func availability(_ action: MaintenanceAction) -> MaintenanceAvailability {
        if action == .periodicReview { return .init(enabled: true, reason: nil) }
        guard qualified else { return .init(enabled: false, reason: CleanRelease.qualificationMessage) }
        switch action {
        case .dns:
            let result = commands("/usr/bin/dscacheutil", ["-h"], home: home, timeout: 0.6, limit: 16_384)
            return .init(enabled: result.text.contains("-flushcache"), reason: "Requires the installed resolver refresh command.")
        case .spotlight:
            let disk = DiskSpace.read(at: home)
            let slots = try? SlotStore(directory: directory).status()
            let cool = ProcessInfo.processInfo.thermalState == .nominal || ProcessInfo.processInfo.thermalState == .fair
            let status = commands("/usr/bin/mdutil", ["-s", "/"], home: home, timeout: 1)
            let enabled = disk.map { $0.freeBytes >= 10_000_000_000 } == true && slots?.isEmpty == true && cool &&
                status.succeeded && status.text.contains("Indexing enabled.")
            return .init(enabled: enabled, reason: "Requires indexing on, at least 10 GB free, a cool Mac and no held model or build slot.")
        case .launchServices:
            let help = commands(Self.registration, ["-h"], home: home, timeout: 1, limit: 65_536).text
            let tokens = Set(help.split(whereSeparator: \.isWhitespace).map(String.init))
            let enabled = [14, 15, 26, 27].contains(os.majorVersion) &&
                ["-gc", "-r", "-all", "user"].allSatisfy(tokens.contains)
            return .init(enabled: enabled, reason: "The installed macOS version must expose the scoped registration flags.")
        case .periodicDaily, .periodicWeekly, .periodicMonthly:
            let enabled = action.cadence.map(legacyJobAvailable) == true
            return .init(enabled: enabled, reason: "This macOS installation needs an original Apple periodic job without local overrides.")
        case .periodicReview: return .init(enabled: true, reason: nil)
        }
    }

    public func run(_ action: MaintenanceAction, confirmed: Bool, hostname: String? = nil,
                    cacheReviewCount: Int? = nil) async throws -> MaintenanceResult {
        guard confirmed, availability(action).enabled else { throw CleanFailure.unsupported }
        if let hostname, !Self.validHostname(hostname) { throw CleanFailure.forbidden }
        let operation = UUID()
        let records = CleanRecords(directory: directory)
        try records.log(.maintenance, operation: operation, detail: action.rawValue + " requested")
        let start = Date()
        let before = await measure(action, hostname: hostname, cacheReviewCount: cacheReviewCount)
        let output: CleanCommandResult
        if action == .periodicReview {
            output = .init(status: 0)
        } else {
            let lock = CleanStore(base: directory)
            output = try lock.locked { root in
                // Check eligibility again at the command boundary, after the
                // first measurement and while excluding other Clean mutations.
                guard availability(action).enabled else { throw CleanFailure.locked }
                try CleanJournal(root: root).append(.init(.maintenance, transaction: operation,
                    note: action.rawValue + " confirmed", authorization: "foreground_maintenance"))
                if let command = action.rootCommand {
                    let script = "do shell script \"" + command + "\" with administrator privileges"
                    return commands("/usr/bin/osascript", ["-e", script], home: home, timeout: 120, limit: 32_768)
                }
                return commands(Self.registration, ["-gc", "-r", "-all", "user"],
                                home: home, timeout: 40, limit: 32_768)
            }
        }
        let outcome: MaintenanceResult.Outcome
        if output.cancelled || output.text.contains("(-128)") { outcome = .cancelled }
        else if output.text.contains("(-60005)") || output.text.contains("not authorized") { outcome = .denied }
        else if output.timedOut { outcome = .pending }
        else if !output.succeeded { outcome = .failed }
        else if action == .spotlight { outcome = .pending }
        else { outcome = .completed }

        if outcome == .completed, action != .periodicReview, settle > 0 {
            try? await Task.sleep(for: .seconds(settle))
        }
        let after = await measure(action, hostname: hostname, cacheReviewCount: cacheReviewCount)
        try records.log(.maintenance, operation: operation, detail: action.rawValue + " " + outcome.rawValue)
        return .init(outcome: outcome, elapsed: Date().timeIntervalSince(start), before: before, after: after)
    }

    private func measure(_ action: MaintenanceAction, hostname: String?, cacheReviewCount: Int?) async -> MaintenanceMeasurement {
        let disk = DiskSpace.read(at: home)
        let state = (try? Data(contentsOf: AgentState.url(in: directory)))
            .flatMap { try? JSONDecoder().decode(AgentState.self, from: $0) }
        let fresh = state?.isFresh(at: .now) == true ? state?.sample.reading : nil
        let common = (fresh?.cpuUsagePct.map { $0 * 100 }, fresh.map { String(describing: $0.memory) })
        var metric: Double?
        var count: Int?
        var detail: String
        var fingerprint: Set<String>?
        switch action {
        case .dns:
            if let hostname {
                let series = Self.resolve(hostname)
                metric = series.median
                count = series.errors
                fingerprint = series.addresses
                detail = "Median lookup milliseconds and resolver errors over three attempts."
            } else { detail = "A hostname is required to measure DNS lookups." }
        case .spotlight:
            let status = commands("/usr/bin/mdutil", ["-s", "/"], home: home, timeout: 1)
            detail = status.text.contains("Indexing enabled.") ? "Indexing enabled. Rebuild completion has not been confirmed." :
                "Indexing state could not be confirmed."
        case .launchServices:
            let measurement = await MainActor.run { () -> (Double, [URL]) in
                let start = ProcessInfo.processInfo.systemUptime
                let handlers = NSWorkspace.shared.urlsForApplications(toOpen: UTType.plainText)
                return ((ProcessInfo.processInfo.systemUptime - start) * 1000, handlers)
            }
            metric = measurement.0
            count = measurement.1.count
            fingerprint = Set(measurement.1.enumerated().map { "\($0.offset):\($0.element.path)" })
            detail = "Plain-text handler count, order and lookup milliseconds."
        case .periodicDaily, .periodicWeekly, .periodicMonthly:
            let file = URL(fileURLWithPath: "/private/var/log/\(action.cadence ?? "").out")
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            count = values?.fileSize
            metric = values?.contentModificationDate?.timeIntervalSince1970
            detail = "Periodic log byte size and last modification time, when visible."
        case .periodicReview:
            count = cacheReviewCount
            detail = action.effect
        }
        return .init(sampledAt: .now, sampleCount: fresh == nil ? 0 : 1, freeBytes: disk?.freeBytes,
                     cpuPercent: common.0, pressure: common.1, metric: metric, count: count, detail: detail,
                     fingerprint: fingerprint)
    }

    private func legacyJobAvailable(_ cadence: String) -> Bool {
        guard os.majorVersion == 14, os.minorVersion >= 4,
              access("/usr/sbin/periodic", X_OK) == 0,
              let global = try? CleanDirectory.open(URL(fileURLWithPath: "/System/Library/LaunchDaemons")),
              let plist = try? global.smallFile("com.apple.periodic-\(cadence).plist", limit: 32_768),
              let fields = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any],
              fields["ProgramArguments"] as? [String] == ["/usr/sbin/periodic", cadence]
        else { return false }
        // Legacy periodic must not load writable overrides or local jobs.
        let overrides = ["/private/etc/periodic.conf", "/private/etc/periodic.conf.local",
                         "/usr/local/etc/periodic", "/opt/homebrew/etc/periodic"]
        return overrides.allSatisfy { access($0, F_OK) != 0 && errno == ENOENT }
    }

    static func validHostname(_ hostname: String) -> Bool {
        guard (1...253).contains(hostname.utf8.count) else { return false }
        return hostname.components(separatedBy: ".").allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    private static func resolve(_ host: String) -> (median: Double?, errors: Int, addresses: Set<String>) {
        var times: [Double] = []
        var addresses = Set<String>()
        var errors = 0
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, nil, nil, &result)
            guard status == 0, let result else { errors += 1; continue }
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            var row: UnsafeMutablePointer<addrinfo>? = result
            while let next = row {
                var address = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(next.pointee.ai_addr, next.pointee.ai_addrlen, &address, socklen_t(address.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    addresses.insert(String(cString: address))
                }
                row = next.pointee.ai_next
            }
            freeaddrinfo(result)
        }
        times.sort()
        let median = times.isEmpty ? nil : (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
        return (median, errors, addresses)
    }
}
