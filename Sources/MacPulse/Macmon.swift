import Darwin
import Foundation
import MacPulseCore

@MainActor
final class Macmon {
    private var interval: Int
    private let onReading: (MacmonReading) -> Void
    private let onStatus: (String?) -> Void
    private var child: Process?
    private var pipe: Pipe?
    private var pending = Data()
    private var retry: DispatchWorkItem?
    private var backoff: TimeInterval = 1
    private var stopping = false
    private var intervalChanged = false

    init(interval: Int, onReading: @escaping (MacmonReading) -> Void, onStatus: @escaping (String?) -> Void) {
        self.interval = interval
        self.onReading = onReading
        self.onStatus = onStatus
    }

    func start() {
        guard !stopping, child == nil else { return }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"])
            .filter { $0.hasPrefix("/") }
        guard let executable = dirs.map({ $0 + "/macmon" }).first(where: FileManager.default.isExecutableFile) else {
            onStatus("macmon not found: brew install macmon")
            scheduleRestart()
            return
        }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["pipe", "-i", String(interval)]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let started = ProcessInfo.processInfo.systemUptime

        output.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async {
                guard let self, let process, self.child === process else { return }
                self.consume(data)
            }
        }
        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self, self.child === process else { return }
                self.closePipe()
                self.child = nil
                guard !self.stopping else { return }
                if self.intervalChanged {
                    self.intervalChanged = false
                    self.start()
                    return
                }
                if ProcessInfo.processInfo.systemUptime - started >= 20 { self.backoff = 1 }
                self.onStatus("macmon exited (\(process.terminationStatus)). Retrying…")
                self.scheduleRestart()
            }
        }

        child = process
        pipe = output
        do {
            try process.run()
        } catch {
            child = nil
            closePipe()
            onStatus("Could not start macmon. Retrying…")
            scheduleRestart()
        }
    }

    func setInterval(_ value: Int) {
        guard interval != value else { return }
        interval = value
        retry?.cancel()
        backoff = 1
        if let child {
            intervalChanged = true
            if child.isRunning { child.terminate() }
        } else {
            start()
        }
    }

    func stop() {
        stopping = true
        retry?.cancel()
        if let child, child.isRunning {
            child.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 0.3
            while child.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            child.waitUntilExit()
        }
        child = nil
        closePipe()
    }

    private func closePipe() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        pending.removeAll()
    }

    private func consume(_ chunk: Data) {
        pending.append(chunk)
        while let newline = pending.firstIndex(of: 10) {
            let line = pending.prefix(upTo: newline)
            pending.removeSubrange(...newline)
            guard let reading = try? MacmonReading.decode(line) else {
                onStatus("macmon returned unreadable sensor data.")
                continue
            }
            onStatus(nil)
            onReading(reading)
        }
        if pending.count > 1_000_000 { pending.removeAll() }
    }

    private func scheduleRestart() {
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.start() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: work)
        backoff = min(60, backoff * 2)
    }
}
