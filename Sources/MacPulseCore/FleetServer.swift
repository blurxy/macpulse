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
    private let sample = OSAllocatedUnfairLock(initialState: Sample())
    private let listener: DispatchSourceRead
    private let permits = DispatchSemaphore(value: 8)
    private let slots: SlotStore
    private let responder: FleetResponder

    public static func start(configuration: FleetConfiguration, slots: SlotStore) -> FleetServer? {
        do {
            guard let endpoint = configuration.bind else { return nil }
            guard FileManager.default.isExecutableFile(atPath: FleetWhoIs.tailscale.path) else {
                log.error("Fleet listener disabled because the Tailscale CLI is unavailable.")
                return nil
            }
            guard endpoint.isAssignedLocally() else {
                log.error("Fleet listener disabled because the bind address is not assigned to a local interface.")
                return nil
            }
            return try FleetServer(endpoint: endpoint, slots: slots,
                                   responder: FleetResponder(credentials: configuration.credentials))
        } catch {
            log.error("Fleet listener disabled. \(error.localizedDescription, privacy: .public)")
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
        guard FleetSocket.setDescriptorFlags(fd) else { throw POSIXError(.EIO) }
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
        guard FleetSocket.prepareConnection(connection) else {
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
                FleetWhoIs.lookup(peer: $0, deadline: deadline)
            }, summary: currentSummary)
            _ = FleetSocket.send(response, to: connection, deadline: deadline)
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
        while FleetSocket.wait(for: POLLIN, on: fd, deadline: deadline) {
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
}
