import Darwin
import Foundation

public struct FleetPeerStatus: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let summary: FleetSummary?
    public var id: String { name }
    public var reachable: Bool { summary != nil }

    public init(name: String, summary: FleetSummary? = nil) {
        self.name = name
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey { case name, reachable, summary }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        summary = try values.decode(Bool.self, forKey: .reachable)
            ? values.decode(FleetSummary.self, forKey: .summary) : nil
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(name, forKey: .name)
        try values.encode(reachable, forKey: .reachable)
        try values.encode(summary, forKey: .summary)
    }
}

public struct FleetSnapshot: Codable, Equatable, Sendable {
    private let checkedAt: Date?
    private let peers: [FleetPeerStatus]

    init(peers: [FleetPeerStatus], checkedAt: Date?) {
        self.peers = peers
        self.checkedAt = checkedAt
    }

    public func statuses(at now: Date = .now) -> [FleetPeerStatus] {
        guard let checkedAt,
              (0...FleetReader.maxAge).contains(now.timeIntervalSince(checkedAt)) else {
            return peers.map { FleetPeerStatus(name: $0.name) }
        }
        return peers
    }

    public func ranked(at now: Date = .now) -> [FleetPeerStatus] {
        statuses(at: now).sorted { ($0.summary?.rank ?? -.infinity) > ($1.summary?.rank ?? -.infinity) }
    }
}

public struct FleetReader: Sendable {
    public static let pollInterval: TimeInterval = 30
    private static let timeoutSeconds = 2
    fileprivate static let maxAge = pollInterval + Double(timeoutSeconds)

    typealias WhoIs = @Sendable (String, DispatchTime) -> Data?
    typealias Transport = @Sendable (FleetConfiguration.OutboundPeer.Target, DispatchTime) -> Data?

    private let peers: [FleetConfiguration.OutboundPeer]
    private let whois: WhoIs
    private let transport: Transport

    public init(configuration: FleetConfiguration) {
        self.init(configuration: configuration, whois: { FleetWhoIs.lookup(peer: $0, deadline: $1) },
                  transport: { FleetTransport.fetch($0, deadline: $1) })
    }

    init(configuration: FleetConfiguration, whois: @escaping WhoIs, transport: @escaping Transport) {
        peers = configuration.peers
        self.whois = whois
        self.transport = transport
    }

    public var hasPollablePeers: Bool { peers.contains { $0.target != nil } }

    public var unavailable: FleetSnapshot {
        FleetSnapshot(peers: peers.map { FleetPeerStatus(name: $0.name) }, checkedAt: nil)
    }

    public func poll() async -> FleetSnapshot {
        // Whois and socket I/O share one deadline. Run both off the cooperative
        // executor so each configured endpoint can start independently.
        let startedAt = Date()
        return await withTaskGroup(of: (Int, FleetPeerStatus).self) { group in
            var statuses = peers.map { FleetPeerStatus(name: $0.name) }
            for (index, peer) in peers.enumerated() {
                guard let target = peer.target else { continue }
                group.addTask {
                    let summary: FleetSummary? = await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .utility).async {
                            continuation.resume(returning: probe(target))
                        }
                    }
                    return (index, FleetPeerStatus(name: peer.name, summary: summary))
                }
            }
            for await (index, status) in group { statuses[index] = status }
            return FleetSnapshot(peers: statuses, checkedAt: startedAt)
        }
    }

    private func probe(_ target: FleetConfiguration.OutboundPeer.Target) -> FleetSummary? {
        let deadline = DispatchTime.now() + .seconds(Self.timeoutSeconds)
        guard let ip = target.endpoint.host,
              let identity = whois(ip, deadline),
              FleetWhoIs.matches(identity, nodeID: target.nodeID), DispatchTime.now() < deadline,
              let response = transport(target, deadline),
              let summary = FleetResponse.parse(response), DispatchTime.now() < deadline else { return nil }
        return summary
    }
}

enum FleetResponse {
    static let cap = 4096

    static func parse(_ data: Data) -> FleetSummary? {
        guard data.count <= cap,
              let end = data.range(of: FleetRequest.terminator),
              let header = String(data: data[..<end.lowerBound], encoding: .ascii) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard status.count >= 2, status[1] == "200",
              status[0] == "HTTP/1.0" || status[0] == "HTTP/1.1" else { return nil }

        var contentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), FleetRequest.isHTTPToken(line[..<colon]) else { return nil }
            let rawValue = line[line.index(after: colon)...]
            guard rawValue.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
            switch line[..<colon].lowercased() {
            case "transfer-encoding", "content-encoding":
                return nil
            case "content-length":
                let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                guard contentLength == nil, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let length = Int(value) else { return nil }
                contentLength = length
            default:
                break
            }
        }
        let body = data[end.upperBound...]
        guard contentLength == body.count else { return nil }
        return try? JSONDecoder().decode(FleetSummary.self, from: body)
    }
}

enum FleetTransport {
    static func fetch(_ target: FleetConfiguration.OutboundPeer.Target, deadline: DispatchTime) -> Data? {
        let endpoint = target.endpoint
        let fd = socket(endpoint.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard FleetSocket.prepareConnection(fd), connect(fd, to: endpoint, deadline: deadline) else { return nil }
        let request = "GET \(FleetRequest.path) HTTP/1.0\r\nHost: \(target.address)\r\n"
            + "Authorization: Bearer \(target.token)\r\nConnection: close\r\n\r\n"
        guard FleetSocket.send(Data(request.utf8), to: fd, deadline: deadline) else { return nil }
        return readResponse(on: fd, deadline: deadline)
    }

    private static func connect(_ fd: Int32, to endpoint: FleetEndpoint, deadline: DispatchTime) -> Bool {
        guard DispatchTime.now() < deadline else { return false }
        var address = endpoint.address
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, endpoint.length) }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS || errno == EINTR,
              FleetSocket.wait(for: POLLOUT, on: fd, deadline: deadline) else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout.size(ofValue: error))
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }

    static func readResponse(on fd: Int32, deadline: DispatchTime) -> Data? {
        var response = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while FleetSocket.wait(for: POLLIN, on: fd, deadline: deadline) {
            // Read at most one byte beyond the cap to distinguish a full response from an oversized one.
            let count = Darwin.read(fd, &bytes, min(bytes.count, FleetResponse.cap + 1 - response.count))
            if count < 0, errno == EINTR || errno == EAGAIN { continue }
            guard count >= 0, response.count + count <= FleetResponse.cap else { return nil }
            if count == 0 { return response }
            response.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }
}
