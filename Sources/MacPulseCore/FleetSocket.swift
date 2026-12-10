import Darwin
import Foundation

enum FleetSocket {
    static func setDescriptorFlags(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    static func prepareConnection(_ fd: Int32) -> Bool {
        var noSignal: Int32 = 1
        return setDescriptorFlags(fd) &&
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0
    }

    static func send(_ data: Data, to fd: Int32, deadline: DispatchTime) -> Bool {
        return data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return false }
            var offset = 0
            while offset < bytes.count, wait(for: POLLOUT, on: fd, deadline: deadline) {
                let count = Darwin.write(fd, address.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR || errno == EAGAIN { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return offset == bytes.count
        }
    }

    static func wait(for events: Int32, on fd: Int32, deadline: DispatchTime) -> Bool {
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

extension FleetWhoIs {
    static let tailscale = URL(fileURLWithPath: "/usr/local/bin/tailscale")

    static func lookup(peer: String, deadline: DispatchTime) -> Data? {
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
        while FleetSocket.wait(for: POLLIN, on: fd, deadline: deadline) {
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
}
