import Darwin
import Dispatch
import Foundation

public struct OffloadTarget: Codable, Equatable, Sendable {
    public enum Shell: String, Codable, Sendable { case posix, pwsh }

    public let name: String
    public let sshHost: String
    public let sshOptions: [String]?
    public let shell: Shell
    public let probeCommand: String?
    public let portableKinds: String?
    public let notes: String?
}

public enum OffloadLoad {
    public static func reasons(config: Configuration, sample: SystemSample, heatEventOngoing: Bool,
                               slotBusy: Bool) -> [String] {
        let heat = HeatValues(sample)
        var reasons: [String] = []
        if slotBusy { reasons.append("slot_busy") }
        if heatEventOngoing { reasons.append("heat_event_active") }
        if [heat.cpuC, heat.gpuC].compactMap({ $0 }).contains(where: { $0 >= config.temperatureC }) {
            reasons.append("temperature_trigger")
        }
        if let power = heat.powerW, power >= config.powerW { reasons.append("power_trigger") }
        if let pressure = sample.reading?.memory.pressureLevel, pressure >= 1 { reasons.append("memory_pressure") }
        if heat.thermal >= .serious { reasons.append("thermal_state") }
        return reasons
    }
}

public actor OffloadProbe {
    public struct RemoteLoad: Codable, Equatable, Sendable {
        public let cpuPercent: Double
        public let memFreeGB: Double
    }

    public struct Check: Equatable, Sendable {
        public let checkedAt: Date
        public let remoteLoad: RemoteLoad?
        public let failureReason: String?
        public var reachable: Bool { failureReason == nil }

        fileprivate init(remoteLoad: RemoteLoad? = nil, failureReason: String? = nil) {
            self.checkedAt = .now
            self.remoteLoad = remoteLoad
            self.failureReason = failureReason
        }
    }

    enum RunResult: Sendable {
        case output(Data), timedOut, failed
    }

    private struct Pending {
        let id = UUID()
        let target: OffloadTarget
        let deadline: DispatchTime
        let task: Task<Check, Never>
    }

    private let run: @Sendable (OffloadTarget, DispatchTime) -> RunResult
    private let uptime: @Sendable () -> TimeInterval
    private var cached: (target: OffloadTarget, uptime: TimeInterval, check: Check)?
    private var pending: Pending?

    public init() {
        run = { Self.runSSH($0, deadline: $1) }
        uptime = { ProcessInfo.processInfo.systemUptime }
    }

    init(run: @escaping @Sendable (OffloadTarget, DispatchTime) -> RunResult,
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.run = run
        self.uptime = uptime
    }

    public static func deadline() -> DispatchTime { .now() + .seconds(5) }

    public func check(_ target: OffloadTarget, deadline: DispatchTime = OffloadProbe.deadline()) async -> Check {
        if let cached, cached.target == target, uptime() - cached.uptime < 60 { return cached.check }
        guard DispatchTime.now() < deadline else { return Check(failureReason: Self.timeoutReason) }
        if let pending, pending.target == target, pending.deadline <= deadline {
            return await pending.task.value
        }

        let task = Task { [run] in
            let result: RunResult = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: run(target, deadline))
                }
            }
            switch result {
            case .timedOut: return Check(failureReason: Self.timeoutReason)
            case .failed: return Check(failureReason: "SSH connection or remote command failed.")
            case .output(let data):
                guard target.probeCommand != nil else { return Check() }
                // Decode only the expected numbers. Never expose the command's raw output.
                guard let load = try? JSONDecoder().decode(RemoteLoad.self, from: data),
                      load.cpuPercent.isFinite, load.memFreeGB.isFinite else {
                    return Check(failureReason: "SSH probe did not return valid load metrics.")
                }
                return Check(remoteLoad: load)
            }
        }
        let check = Pending(target: target, deadline: deadline, task: task)
        pending = check
        let result = await task.value
        if pending?.id == check.id {
            cached = (target, uptime(), result)
            pending = nil
        }
        return result
    }

    private static let timeoutReason = "SSH probe timed out."

    private static func runSSH(_ target: OffloadTarget, deadline: DispatchTime) -> RunResult {
        guard !target.sshHost.isEmpty, !target.sshHost.hasPrefix("-"),
              target.sshHost.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return .failed }
        guard DispatchTime.now() < deadline else { return .timedOut }

        let pipe = Pipe()
        let process = Process()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=3"]
            + (target.sshOptions ?? []) + ["--", target.sshHost, target.probeCommand ?? "exit 0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in _ = exited.signal() }
        do { try process.run() }
        catch { return .failed }
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }

        let fd = pipe.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return .timedOut }
            let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(5000, remaining / 1_000_000)))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { return .timedOut }
            guard ready > 0 else { return .failed }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return .failed }
            if count == 0 {
                guard exited.wait(timeout: deadline) == .success else { return .timedOut }
                return process.terminationStatus == 0 ? .output(data) : .failed
            }
            if target.probeCommand != nil {
                guard data.count + count <= 8_192 else { return .failed }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
    }
}
