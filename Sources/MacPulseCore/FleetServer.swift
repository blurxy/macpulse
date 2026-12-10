import Darwin
import Foundation
import os

public final class FleetServer: @unchecked Sendable {
    private struct Sample {
        var reading: MacmonReading?
        var disk: DiskSpace?
        var hasSample = false
    }

    private static let log = Logger(subsystem: "app.macpulse.monitor", category: "fleet")
    private static let tailscale = URL(fileURLWithPath: "/usr/local/bin/tailscale")
    private let sample = OSAllocatedUnfairLock(initialState: Sample())
    private let listener: DispatchSourceRead
    private let permits = DispatchSemaphore(value: 8)
    private let slots: SlotStore
    private let responder: FleetResponder

    public static func start(in directory: URL, slots: SlotStore) -> FleetServer? {
        do {
            guard let config = try FleetConfiguration.load(in: directory), let endpoint = config.bind else {
                return nil
            }
            guard FileManager.default.isExecutableFile(atPath: tailscale.path) else {
                log.error("Fleet disabled because the Tailscale CLI is unavailable.")
                return nil
            }
            guard endpoint.isAssignedLocally() else {
                log.error("Fleet disabled because the bind address is not assigned to a local interface.")
                return nil
            }
            return try FleetServer(endpoint: endpoint, slots: slots,
                                   responder: FleetResponder(credentials: config.credentials))
        } catch {
            log.error("Fleet disabled. \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private init(endpoint: FleetEndpoint, slots: SlotStore, responder: FleetResponder) throws {
        let fd = try Self.openListener(endpoint: endpoint)
        self.slots = slots
        self.responder = responder
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "MacPulse.fleet"))
        listener.setCancelHandler { close(fd) }
        listener.setEventHandler { [weak self] in self?.acceptConnection(on: fd) }
        listener.activate()
    }

    deinit { listener.cancel() }

    public func stop() { listener.cancel() }

    public func update(reading: MacmonReading?) {
        sample.withLock {
            if reading != nil { $0.hasSample = true }
            $0.reading = reading
        }
    }

    public func update(disk: DiskSpace?) {
        sample.withLock { $0.disk = disk }
    }

    private static func openListener(endpoint: FleetEndpoint) throws -> Int32 {
        let fd = socket(endpoint.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var ready = false
        defer { if !ready { close(fd) } }
        guard setDescriptorFlags(fd) else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0
        else { throw POSIXError(.EIO) }
        var storage = endpoint.address
        let result = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, endpoint.length) }
        }
        guard result == 0, listen(fd, 16) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        ready = true
        return fd
    }

    private static func setDescriptorFlags(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    private func acceptConnection(on fd: Int32) {
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let connection = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
        }
        guard connection >= 0 else { return }
        let deadline = DispatchTime.now() + .seconds(2)
        guard permits.wait(timeout: .now()) == .success else {
            close(connection)
            return
        }
        var noSignal: Int32 = 1
        guard Self.setDescriptorFlags(connection),
              setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0
        else {
            close(connection)
            permits.signal()
            return
        }
        let peer = FleetEndpoint.numericPeer(&address)
        DispatchQueue.global(qos: .utility).async { [self] in
            defer {
                close(connection)
                permits.signal()
            }
            guard let request = Self.request(on: connection, deadline: deadline) else { return }
            let response = responder.respond(to: request, peer: peer, whois: {
                Self.whois(peer: $0, deadline: deadline)
            }, summary: currentSummary)
            Self.send(response, to: connection, deadline: deadline)
        }
    }

    private func currentSummary() -> FleetSummary? {
        let sample = sample.withLock { $0 }
        guard sample.hasSample else { return nil }
        let kinds = (try? slots.status().map(\.kind)) ?? []
        return FleetSummary(reading: sample.reading, disk: sample.disk, slotKinds: kinds)
    }

    private static func request(on fd: Int32, deadline: DispatchTime) -> FleetRequest? {
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while wait(for: POLLIN, on: fd, deadline: deadline) {
            let limit = min(bytes.count, FleetRequest.cap + 1 - data.count)
            let count = Darwin.read(fd, &bytes, limit)
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(count))
            if data.count >= FleetRequest.cap || data.range(of: FleetRequest.terminator) != nil {
                return FleetRequest.parse(data)
            }
        }
        return nil
    }

    private static func send(_ data: Data, to fd: Int32, deadline: DispatchTime) {
        data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count, wait(for: POLLOUT, on: fd, deadline: deadline) {
                let count = Darwin.write(fd, address.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    private static func whois(peer: String, deadline: DispatchTime) -> Data? {
        guard DispatchTime.now() < deadline else { return nil }
        let output = Pipe()
        let exited = DispatchSemaphore(value: 0)
        let process = Process()
        process.executableURL = tailscale
        process.arguments = ["whois", "--json", peer]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() }
        catch { return nil }
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }

        let fd = output.fileHandleForReading.fileDescriptor
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while wait(for: POLLIN, on: fd, deadline: deadline) {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0, data.count + count <= 32_768 else { return nil }
            if count == 0 {
                guard exited.wait(timeout: deadline) == .success, process.terminationStatus == 0 else { return nil }
                return data
            }
            data.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    private static func wait(for events: Int32, on fd: Int32, deadline: DispatchTime) -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            let nanos = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let milliseconds = Int32((nanos + 999_999) / 1_000_000)
            let result = poll(&descriptor, 1, milliseconds)
            if result < 0, errno == EINTR { continue }
            return result > 0 && DispatchTime.now() < deadline
        }
    }
}
