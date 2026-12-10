import Darwin
import Foundation

struct FleetEndpoint: Sendable {
    let address: sockaddr_storage
    let length: socklen_t
    var family: Int32 { Int32(address.ss_family) }

    var host: String? {
        var storage = address
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Self.numericHost($0) }
        }
    }

    init?(_ value: String) {
        guard let separator = value.lastIndex(of: ":") else { return nil }
        let port = value[value.index(after: separator)...]
        guard port.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(port), number != 0 else { return nil }

        let host = value[..<separator]
        let v6 = host.first == "[" && host.last == "]"
        let ip = v6 ? String(host.dropFirst().dropLast()) : String(host)
        guard !ip.utf8.contains(0) else { return nil }
        var storage = sockaddr_storage()
        if v6 {
            var addr = sockaddr_in6()
            guard inet_pton(AF_INET6, ip, &addr.sin6_addr) == 1,
                  withUnsafeBytes(of: addr.sin6_addr, { $0.prefix(6).elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) })
            else { return nil }
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = number.bigEndian
            length = socklen_t(addr.sin6_len)
            withUnsafeBytes(of: addr) { source in
                withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: source) }
            }
        } else {
            var addr = sockaddr_in()
            guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1,
                  (UInt32(bigEndian: addr.sin_addr.s_addr) & 0xffc00000) == 0x64400000 else { return nil }
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = number.bigEndian
            length = socklen_t(addr.sin_len)
            withUnsafeBytes(of: addr) { source in
                withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: source) }
            }
        }
        address = storage
    }

    func isAssignedLocally() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return false }
        defer { freeifaddrs(first) }

        guard let host else { return false }
        var item: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = item?.pointee {
            if let candidate = interface.ifa_addr, Int32(candidate.pointee.sa_family) == family,
               Self.numericHost(candidate) == host {
                return true
            }
            item = interface.ifa_next
        }
        return false
    }

    static func numericPeer(_ storage: inout sockaddr_storage) -> String? {
        withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                guard let host = numericHost(address) else { return nil }
                var service = [CChar](repeating: 0, count: Int(NI_MAXSERV))
                guard getnameinfo(address, socklen_t(address.pointee.sa_len),
                                  nil, 0, &service, socklen_t(service.count), NI_NUMERICSERV) == 0 else { return nil }
                let port = String(cString: service)
                let peer = address.pointee.sa_family == AF_INET6 ? "[\(host)]:\(port)" : "\(host):\(port)"
                return FleetEndpoint(peer) == nil ? nil : peer
            }
        }
    }

    private static func numericHost(_ address: UnsafePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len),
                          &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: host)
    }
}

public struct FleetConfiguration {
    struct Credential {
        let nodeID: String
        let token: [UInt8]
    }

    struct OutboundPeer: Sendable {
        struct Target: Sendable {
            let address: String
            let endpoint: FleetEndpoint
            let nodeID: String
            let token: String
        }

        let name: String
        let target: Target?
    }

    private struct FileContents: Decodable {
        let bind: String?
        let peers: [Peer]

        enum CodingKeys: String, CodingKey { case bind, peers }

        init(from decoder: Decoder) throws {
            let values = try FleetConfiguration.strictContainer(decoder, keyedBy: CodingKeys.self)
            bind = try values.decodeIfPresent(String.self, forKey: .bind)
            peers = values.contains(.peers) ? try values.decode([Peer].self, forKey: .peers) : []
        }
    }

    private struct Peer: Decodable {
        let name: String
        let nodeID: String?
        let inboundToken: String?
        let address: String?
        let outboundToken: String?

        enum CodingKeys: String, CodingKey {
            case name, address
            case nodeID = "node_id"
            case inboundToken = "inbound_token"
            case outboundToken = "outbound_token"
        }

        init(from decoder: Decoder) throws {
            let values = try FleetConfiguration.strictContainer(decoder, keyedBy: CodingKeys.self)
            name = try values.decode(String.self, forKey: .name)
            nodeID = try values.decodeIfPresent(String.self, forKey: .nodeID)
            inboundToken = try values.decodeIfPresent(String.self, forKey: .inboundToken)
            address = try values.decodeIfPresent(String.self, forKey: .address)
            outboundToken = try values.decodeIfPresent(String.self, forKey: .outboundToken)
        }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    enum Invalid: String, LocalizedError {
        case file = "Fleet requires a readable, user-owned regular fleet.json with mode 0600 and at most 16 KiB."
        case json = "Fleet configuration is invalid JSON or has invalid fields."
        case endpoint = "Fleet bind must be a numeric tailnet address with a nonzero port."
        case peer = "Fleet peer configuration is invalid."
        case token = "Fleet tokens must be distinct 64-character hex values."

        var errorDescription: String? { rawValue }
    }

    private static let cap = 16_384
    let bind: FleetEndpoint?
    let credentials: [Credential]
    let peers: [OutboundPeer]

    public static func load(in directory: URL) throws -> FleetConfiguration? {
        let path = directory.appendingPathComponent("fleet.json").path
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Invalid.file }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0,
              secureFile(mode: info.st_mode, owner: info.st_uid, user: geteuid()),
              (0...Int64(cap)).contains(info.st_size) else { throw Invalid.file }
        guard let data = try? file.read(upToCount: cap + 1), data.count <= cap else { throw Invalid.file }
        return try decode(data)
    }

    static func secureFile(mode: mode_t, owner: uid_t, user: uid_t) -> Bool {
        mode & S_IFMT == S_IFREG && mode & 0o7777 == 0o600 && owner == user
    }

    static func decode(_ data: Data) throws -> FleetConfiguration {
        guard let file = try? JSONDecoder().decode(FileContents.self, from: data) else { throw Invalid.json }
        let bind = file.bind.flatMap(FleetEndpoint.init)
        guard file.bind == nil || bind != nil else { throw Invalid.endpoint }
        let peers = file.peers
        guard peers.count <= 8 else { throw Invalid.peer }
        var names = Set<String>()
        var nodes = Set<String>()
        var tokens = Set<String>()
        var credentials: [Credential] = []
        var outboundPeers: [OutboundPeer] = []
        for peer in peers {
            let endpoint = peer.address.flatMap(FleetEndpoint.init)
            guard (1...32).contains(peer.name.unicodeScalars.count),
                  peer.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  names.insert(peer.name).inserted,
                  (peer.address == nil) == (peer.outboundToken == nil),
                  peer.address == nil || endpoint != nil else { throw Invalid.peer }
            if let node = peer.nodeID {
                guard (1...80).contains(node.utf8.count),
                      node.utf8.allSatisfy({ isASCIILetterOrDigit($0) || $0 == 45 }),
                      nodes.insert(node).inserted else { throw Invalid.peer }
            } else if peer.address != nil || peer.inboundToken != nil {
                throw Invalid.peer
            }
            for token in [peer.inboundToken, peer.outboundToken].compactMap({ $0 }) {
                guard isHexToken(token), tokens.insert(token.lowercased()).inserted else { throw Invalid.token }
            }
            if let node = peer.nodeID, let token = peer.inboundToken {
                credentials.append(Credential(nodeID: node, token: Array(token.lowercased().utf8)))
            }
            let target: OutboundPeer.Target?
            if let nodeID = peer.nodeID, let address = peer.address, let endpoint, let token = peer.outboundToken {
                target = .init(address: address, endpoint: endpoint, nodeID: nodeID, token: token)
            } else {
                target = nil
            }
            outboundPeers.append(.init(name: peer.name, target: target))
        }
        return FleetConfiguration(bind: bind, credentials: credentials, peers: outboundPeers)
    }

    static func isASCIILetterOrDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    static func isHexToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    static func strictContainer<Key>(_ decoder: Decoder, keyedBy: Key.Type) throws -> KeyedDecodingContainer<Key>
    where Key: CodingKey & RawRepresentable, Key.RawValue == String {
        let keys = try decoder.container(keyedBy: AnyKey.self).allKeys
        guard keys.allSatisfy({ Key(rawValue: $0.stringValue) != nil }) else { throw Invalid.json }
        return try decoder.container(keyedBy: keyedBy)
    }
}

enum FleetWhoIs {
    private struct Result: Decodable {
        let Node: NodeInfo
    }

    private struct NodeInfo: Decodable {
        let StableID: String
    }

    static func matches(_ data: Data, nodeID: String) -> Bool {
        guard let result = try? JSONDecoder().decode(Result.self, from: data) else { return false }
        return result.Node.StableID.utf8.elementsEqual(nodeID.utf8)
    }
}
