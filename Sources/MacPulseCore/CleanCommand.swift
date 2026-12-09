import Darwin
import Foundation

public struct CleanCommandResult: Sendable {
    public var status: Int32?
    public var output: Data
    public var timedOut: Bool
    public var cancelled: Bool
    public var succeeded: Bool { status == 0 && !timedOut && !cancelled }
    public var text: String { String(decoding: output, as: UTF8.self) }

    public init(status: Int32?, output: Data = Data(), timedOut: Bool = false, cancelled: Bool = false) {
        self.status = status
        self.output = output
        self.timedOut = timedOut
        self.cancelled = cancelled
    }
}

public struct CleanCommandRunner: Sendable {
    public typealias Run = @Sendable (String, [String], [String: String], TimeInterval, Int) -> CleanCommandResult
    private let run: Run

    public init(run: @escaping Run) { self.run = run }
    public static let system = Self { program, arguments, environment, timeout, limit in
        execute(program, arguments, environment, timeout, limit)
    }

    func callAsFunction(_ program: String, _ arguments: [String], home: URL,
                        environment: [String: String] = [:], timeout: TimeInterval = 2,
                        limit: Int = 1_048_576) -> CleanCommandResult {
        guard !Task.isCancelled else { return .init(status: nil, cancelled: true) }
        var clean = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                     "NO_COLOR": "1", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0"]
        clean.merge(environment) { _, explicit in explicit }
        return run(program, arguments, clean, timeout, limit)
    }

    private static func execute(_ program: String, _ arguments: [String], _ environment: [String: String],
                                _ timeout: TimeInterval, _ limit: Int) -> CleanCommandResult {
        guard program.hasPrefix("/"), access(program, X_OK) == 0 else { return .init(status: nil) }
        let child = Process()
        let pipe = Pipe()
        child.executableURL = URL(fileURLWithPath: program)
        child.arguments = arguments
        child.environment = environment
        child.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .init(status: nil) }
        do { try child.run() }
        catch { return .init(status: nil) }
        defer { try? pipe.fileHandleForReading.close() }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 { output.append(contentsOf: buffer.prefix(count)) }
            let cancelled = Task.isCancelled
            let timedOut = ProcessInfo.processInfo.systemUptime >= deadline
            if output.count > limit || cancelled || timedOut {
                if child.isRunning {
                    child.terminate()
                    let grace = ProcessInfo.processInfo.systemUptime + 0.15
                    while child.isRunning && ProcessInfo.processInfo.systemUptime < grace { usleep(10_000) }
                    if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                }
                return .init(status: nil, timedOut: timedOut, cancelled: cancelled)
            }
            if count <= 0, !child.isRunning {
                return .init(status: child.terminationReason == .exit ? child.terminationStatus : nil, output: output)
            }
            if count <= 0 { usleep(10_000) }
        }
    }
}
