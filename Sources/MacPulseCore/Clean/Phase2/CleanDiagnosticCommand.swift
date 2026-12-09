import Darwin
import Foundation

public enum CleanDiagnosticCommand: Sendable {
    case osBuild, xprotectVersion, xprotectReceipt, remediatorReceipt, installHistory
    case verifyNotarization(URL)
    case diskInfo(String), verifyVolume(String), snapshots, timeMachineSnapshots
    case power, nvme, packages, packageInfo(String), packageFiles(String), extensions, listeners, brewInventory, brewUpdates

    func invocation() throws -> (String, [String]) {
        switch self {
        case .osBuild: return ("/usr/bin/sw_vers", ["-buildVersion"])
        case .xprotectVersion: return ("/usr/bin/xprotect", ["version"])
        case .xprotectReceipt: return ("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.apple.pkg.XProtectPlistConfigData"])
        case .remediatorReceipt: return ("/usr/sbin/pkgutil", ["--pkg-info-plist", "com.apple.pkg.XProtectPayloads"])
        case .installHistory: return ("/usr/sbin/system_profiler", ["SPInstallHistoryDataType", "-json"])
        case .verifyNotarization(let url):
            guard url.isFileURL, url.path.hasPrefix("/"), url.pathExtension == "app" else {
                throw CleanPhase2Error.ineligible
            }
            return ("/usr/bin/syspolicy_check", ["distribution", url.path])
        case .diskInfo(let id): return ("/usr/sbin/diskutil", ["info", "-plist", try Self.diskID(id)])
        case .verifyVolume(let id): return ("/usr/sbin/diskutil", ["verifyVolume", try Self.diskID(id)])
        case .snapshots: return ("/usr/sbin/diskutil", ["apfs", "listSnapshots", "-plist", "/"])
        case .timeMachineSnapshots: return ("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        case .power: return ("/usr/sbin/system_profiler", ["SPPowerDataType", "-json"])
        case .nvme: return ("/usr/sbin/system_profiler", ["SPNVMeDataType", "-json"])
        case .packages: return ("/usr/sbin/pkgutil", ["--pkgs"])
        case .packageInfo(let id): return ("/usr/sbin/pkgutil", ["--pkg-info-plist", try Self.packageID(id)])
        case .packageFiles(let id): return ("/usr/sbin/pkgutil", ["--files", try Self.packageID(id)])
        case .extensions: return ("/usr/bin/systemextensionsctl", ["list"])
        case .listeners: return ("/usr/sbin/lsof", ["-a", "-u", String(getuid()), "-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"])
        case .brewInventory: return ("/opt/homebrew/bin/brew", ["list", "--versions"])
        case .brewUpdates: return ("/opt/homebrew/bin/brew", ["outdated", "--json=v2"])
        }
    }

    private static func diskID(_ value: String) throws -> String {
        guard value.range(of: #"^disk[0-9]{1,5}(s[0-9]{1,5}){0,3}$"#, options: .regularExpression)
            == value.startIndex..<value.endIndex else { throw CleanPhase2Error.ineligible }
        return value
    }

    private static func packageID(_ value: String) throws -> String {
        guard value.count <= 255, value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]+$"#, options: .regularExpression)
            == value.startIndex..<value.endIndex else { throw CleanPhase2Error.ineligible }
        return value
    }
}

public struct CleanDiagnosticOutput: Sendable {
    public enum State: Equatable, Sendable { case exited(Int32), unavailable, timeout, cancelled, limit }

    public let state: State
    public let output: Data
    public var successful: Bool { state == .exited(0) }

    public init(state: State, output: Data = Data()) {
        self.state = state
        self.output = output
    }
}

public protocol CleanDiagnosticRunner: Sendable {
    func run(_ command: CleanDiagnosticCommand, timeout: TimeInterval, maxBytes: Int) -> CleanDiagnosticOutput
}

/// Run off the main actor. A fixed command supplies its own literal options.
public struct CleanLocalDiagnosticRunner: CleanDiagnosticRunner {
    public init() {}

    public func run(_ command: CleanDiagnosticCommand, timeout: TimeInterval = 4, maxBytes: Int = 65_536)
        -> CleanDiagnosticOutput {
        guard !Task.isCancelled else { return .init(state: .cancelled) }
        guard timeout.isFinite, (0.1...90).contains(timeout), (1...2_000_000).contains(maxBytes),
              let (executable, arguments) = try? command.invocation(),
              FileManager.default.isExecutableFile(atPath: executable) else { return .init(state: .unavailable) }

        let pipe = Pipe()
        let read = pipe.fileHandleForReading
        defer { try? read.close() }
        let fd = read.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return .init(state: .unavailable) }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.currentDirectoryURL = URL(fileURLWithPath: "/")
        child.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1",
            "HOMEBREW_NO_ENV_HINTS": "1", "HOMEBREW_NO_INSTALL_FROM_API": "1"
        ]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.standardOutput = pipe
        do { try child.run() } catch { return .init(state: .unavailable) }
        try? pipe.fileHandleForWriting.close()

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                guard result.count + count <= maxBytes else {
                    if child.isRunning { child.terminate() }
                    return .init(state: .limit)
                }
                result.append(contentsOf: buffer.prefix(count))
            } else if !child.isRunning {
                return .init(state: .exited(child.terminationStatus), output: result)
            } else {
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        if child.isRunning { child.terminate() }
        return .init(state: Task.isCancelled ? .cancelled : .timeout)
    }
}
