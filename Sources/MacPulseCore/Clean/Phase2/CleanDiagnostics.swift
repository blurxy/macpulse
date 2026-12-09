import Darwin
import Foundation
import IOKit.ps

public struct CleanDiskDiagnostics: Sendable {
    public let space: DiskSpace?
    public let deviceID: String?
    public let smartStatus: String?
    public let trimSupported: Bool?
    public let solidState: Bool?
    public let snapshotCount: Int?
    public let timeMachineSnapshotCount: Int?
    public let potentiallyAvailableBytes: Int64?
}

public struct CleanTCPListener: Sendable, Equatable, Identifiable {
    public var id: String { "\(pid):\(port)" }
    public let pid: Int32
    public let port: UInt16
}

public struct CleanBatteryState: Sendable {
    public let percent: Int?
    public let charging: Bool?
    public let connectedToPower: Bool?
}

public struct CleanDiagnostics: Sendable {
    private let runner: any CleanDiagnosticRunner

    public init(runner: any CleanDiagnosticRunner = CleanLocalDiagnosticRunner()) { self.runner = runner }

    public func startupDisk() -> CleanDiskDiagnostics {
        let root = URL(fileURLWithPath: "/")
        let info = volumeInfo(for: root)
        let space = DiskSpace.read(at: root)
        let possible = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))
            .flatMap(\.volumeAvailableCapacityForImportantUsage)
        let snapshots = runner.run(.snapshots, timeout: 4, maxBytes: 262_144)
        let snapshotRows = snapshots.successful ? CleanSecurityReview.plist(snapshots.output)?["Snapshots"] as? [[String: Any]] : nil
        let timeMachine = runner.run(.timeMachineSnapshots, timeout: 3, maxBytes: 65_536)
        let timeMachineCount = timeMachine.successful
            ? String(decoding: timeMachine.output, as: UTF8.self).split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("com.apple.TimeMachine.") }.count : nil
        return .init(space: space, deviceID: info?["DeviceIdentifier"] as? String,
                     smartStatus: info?["SMARTStatus"] as? String, trimSupported: info?["TRIMSupport"] as? Bool,
                     solidState: info?["SolidState"] as? Bool, snapshotCount: snapshotRows?.count,
                     timeMachineSnapshotCount: timeMachineCount,
                     potentiallyAvailableBytes: space.flatMap { space in possible.map { max(0, $0 - space.freeBytes) } })
    }

    public func verifyVolume(_ mount: URL, confirmed: Bool) throws -> Bool {
        guard confirmed else { throw CleanPhase2Error.consentRequired }
        guard let disk = volumeInfo(for: mount)?["DeviceIdentifier"] as? String else {
            throw CleanPhase2Error.ineligible
        }
        let result = runner.run(.verifyVolume(disk), timeout: 60, maxBytes: 131_072)
        guard case .exited(let status) = result.state else { throw CleanPhase2Error.unavailable }
        return status == 0
    }

    private func volumeInfo(for mount: URL) -> [String: Any]? {
        let known = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        guard mount.isFileURL, mount.path == "/" || known.contains(where: { $0.path == mount.path }),
              let diskID = mount.path == "/" ? rootDevice() : volumeDevice(mount) else { return nil }
        let result = runner.run(.diskInfo(diskID), timeout: 4, maxBytes: 65_536)
        guard result.successful else { return nil }
        let info = CleanSecurityReview.plist(result.output)
        return (info?["DeviceIdentifier"] as? String) == diskID ? info : nil
    }

    private func rootDevice() -> String? { volumeDevice(URL(fileURLWithPath: "/")) }

    private func volumeDevice(_ url: URL) -> String? {
        var mount = statfs()
        guard statfs(url.path, &mount) == 0 else { return nil }
        let path = withUnsafeBytes(of: &mount.f_mntfromname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard path.hasPrefix("/dev/disk") else { return nil }
        return String(path.dropFirst("/dev/".count))
    }

    public func listeners() -> [CleanTCPListener]? {
        let result = runner.run(.listeners, timeout: 4, maxBytes: 65_536)
        // lsof exits 1 with no matches. It can also exit 1 on restricted reads.
        guard result.successful else { return nil }
        return Self.parseListeners(result.output)
    }

    static func parseListeners(_ data: Data) -> [CleanTCPListener] {
        var pid: Int32?
        var rows: [String: CleanTCPListener] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            switch line.first {
            case "p": pid = Int32(line.dropFirst())
            case "n":
                guard let pid, pid > 1, let last = line.split(separator: ":").last,
                      let port = UInt16(last), port > 0 else { continue }
                let row = CleanTCPListener(pid: pid, port: port)
                rows[row.id] = row
            default: break
            }
        }
        return rows.values.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
    }

    public static func battery() -> CleanBatteryState {
        guard let sources = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(sources)?.takeRetainedValue() as? [Any],
              let first = list.first,
              let values = IOPSGetPowerSourceDescription(sources, first as CFTypeRef)?.takeUnretainedValue()
                as? [String: Any] else { return .init(percent: nil, charging: nil, connectedToPower: nil) }
        let current = values[kIOPSCurrentCapacityKey] as? Int
        let max = values[kIOPSMaxCapacityKey] as? Int
        let percent = current.flatMap { value in max.flatMap { (1...10_000).contains($0) && value >= 0 && value <= $0 ? value * 100 / $0 : nil } }
        return .init(percent: percent, charging: values[kIOPSIsChargingKey] as? Bool,
                     connectedToPower: (values[kIOPSPowerSourceStateKey] as? String).map { $0 == kIOPSACPowerValue })
    }

    public static func interfaceByteCounters() -> [String: UInt64] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [:] }
        defer { freeifaddrs(head) }
        var result: [String: UInt64] = [:]
        var row = first
        while let node = row {
            let link = node.pointee
            if link.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK), let data = link.ifa_data,
               link.ifa_flags & UInt32(IFF_LOOPBACK) == 0 {
                let counters = data.assumingMemoryBound(to: if_data.self).pointee
                result[String(cString: link.ifa_name)] = UInt64(counters.ifi_ibytes) + UInt64(counters.ifi_obytes)
            }
            row = link.ifa_next
        }
        return result
    }
}
