import Darwin
import Dispatch
import Foundation
import MacPulseCore

enum OneSample {
    static func read(deadline: DispatchTime? = nil) throws -> SystemSample {
        let timeout = ToolError("macmon did not return a readable sample within five seconds.")
        if let deadline, DispatchTime.now() >= deadline { throw timeout }
        guard let executable = MacPulseData.macmon else { throw ToolError("macmon is missing. Install it with brew install macmon.") }
        let pipe = Pipe()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["pipe", "-s", "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
        }

        let fd = pipe.fileHandleForReading.fileDescriptor
        let deadline = deadline ?? (.now() + .seconds(5))
        var bytes = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while data.count < 65_536 {
            let now = DispatchTime.now()
            guard now < deadline else { break }
            let milliseconds = Int32(min(5000, (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000))
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, milliseconds)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
            if let newline = data.firstIndex(of: 10),
               let reading = try? MacmonReading.decode(data.prefix(upTo: newline)) {
                return SystemSample(reading: reading, thermal: Thermal(ProcessInfo.processInfo.thermalState))
            }
        }
        throw timeout
    }
}
