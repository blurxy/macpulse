import Darwin
import Foundation

enum FleetStatus: String {
    case ok = "200 OK"
    case badRequest = "400 Bad Request"
    case unauthorized = "401 Unauthorized"
    case notFound = "404 Not Found"
    case methodNotAllowed = "405 Method Not Allowed"
    case unavailable = "503 Service Unavailable"
}

enum FleetRequest {
    static let cap = 4096
    static let terminator = Data([13, 10, 13, 10])
    private static let namePunctuation = Array("!#$%&'*+-.^`_|~".utf8)

    case summary([UInt8])
    case reject(FleetStatus)

    static func parse(_ data: Data) -> Self {
        guard data.count <= cap,
              let end = data.range(of: terminator), end.upperBound == data.endIndex,
              let text = String(data: data[..<end.lowerBound], encoding: .ascii) else { return .reject(.badRequest) }
        let lines = text.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, isHTTPToken(request[0]), !request[1].isEmpty,
              request[1].utf8.allSatisfy({ (33...126).contains($0) }),
              request[2] == "HTTP/1.0" || request[2] == "HTTP/1.1" else { return .reject(.badRequest) }

        var authorization: String?
        var duplicateAuthorization = false
        var hasLength = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), isHTTPToken(line[..<colon]) else { return .reject(.badRequest) }
            let rawValue = line[line.index(after: colon)...]
            guard rawValue.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return .reject(.badRequest) }
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            switch line[..<colon].lowercased() {
            case "authorization":
                duplicateAuthorization = authorization != nil
                authorization = value
            case "content-length":
                guard !hasLength, value == "0" else { return .reject(.badRequest) }
                hasLength = true
            case "transfer-encoding":
                return .reject(.badRequest)
            default:
                break
            }
        }

        guard request[0] == "GET" else { return .reject(.methodNotAllowed) }
        guard request[1] == "/v1/fleet/summary" else { return .reject(.notFound) }
        guard !duplicateAuthorization, let authorization, authorization.hasPrefix("Bearer ") else {
            return .reject(.unauthorized)
        }
        let token = String(authorization.dropFirst("Bearer ".count))
        guard FleetConfiguration.isHexToken(token) else { return .reject(.unauthorized) }
        return .summary(Array(token.lowercased().utf8))
    }

    private static func isHTTPToken(_ token: Substring) -> Bool {
        !token.isEmpty && token.utf8.allSatisfy {
            FleetConfiguration.isASCIILetterOrDigit($0) || namePunctuation.contains($0)
        }
    }
}

struct FleetSummary: Encodable {
    private struct Categories: Encodable {
        var gpu_model = 0
        var heavy_build = 0
    }

    private let cpuTemp: Double?
    private let gpuTemp: Double?
    private let cpuBusy: Double?
    private let load1m: Double?
    private let freeRAM: Double?
    private let diskPercent: Double?
    private let categories: Categories

    init(reading: MacmonReading?, disk: DiskSpace?, slotKinds: [SlotKind],
         loadAverage: Double? = FleetSummary.currentLoadAverage()) {
        load1m = loadAverage.flatMap { $0.isFinite && $0 >= 0 ? ($0 * 100).rounded() / 100 : nil }
        func temperature(_ value: Double?) -> Double? {
            value.flatMap { (-40...150).contains($0) ? $0 : nil }
        }
        cpuTemp = temperature(reading?.temp.cpuTempAvg)
        gpuTemp = temperature(reading?.temp.gpuTempAvg)
        cpuBusy = reading?.cpuActiveRatio.flatMap { (0...1).contains($0) ? $0 * 100 : nil }
        if let memory = reading?.memory, memory.ramTotal > 0, memory.ramUsage <= memory.ramTotal {
            freeRAM = Double(memory.ramTotal - memory.ramUsage) / 1_073_741_824
        } else {
            freeRAM = nil
        }
        if let disk, disk.totalBytes > 0, (0...disk.totalBytes).contains(disk.freeBytes) {
            diskPercent = 100 * Double(disk.totalBytes - disk.freeBytes) / Double(disk.totalBytes)
        } else {
            diskPercent = nil
        }

        var counts = Categories()
        for kind in slotKinds {
            switch kind {
            case .gpuModel: counts.gpu_model += 1
            case .heavyBuild: counts.heavy_build += 1
            }
        }
        categories = counts
    }

    static func currentLoadAverage() -> Double? {
        var loads = [Double](repeating: 0, count: 1)
        return getloadavg(&loads, 1) == 1 ? loads[0] : nil
    }

    private enum CodingKeys: String, CodingKey {
        case cpu_temp_c, gpu_temp_c, load_1m, cpu_busy_pct, free_ram_gb, free_vram_gb, disk_pct, slot_count, slot_categories
    }

    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(cpuTemp, forKey: .cpu_temp_c)
        try object.encode(gpuTemp, forKey: .gpu_temp_c)
        try object.encode(load1m, forKey: .load_1m)
        try object.encode(cpuBusy, forKey: .cpu_busy_pct)
        try object.encode(freeRAM, forKey: .free_ram_gb)
        try object.encodeNil(forKey: .free_vram_gb)
        try object.encode(diskPercent, forKey: .disk_pct)
        try object.encode(categories.gpu_model + categories.heavy_build, forKey: .slot_count)
        try object.encode(categories, forKey: .slot_categories)
    }
}

struct FleetResponder {
    let credentials: [FleetConfiguration.Credential]

    func respond(to request: FleetRequest, peer: String?, whois: (String) -> Data?,
                 summary: () -> FleetSummary?) -> Data {
        switch request {
        case .reject(let status):
            return Self.response(status)
        case .summary(let token):
            var nodeID: String?
            for credential in credentials {
                if Self.tokenMatches(credential.token, token) { nodeID = credential.nodeID }
            }
            guard let nodeID, let peer, let identity = whois(peer), FleetWhoIs.matches(identity, nodeID: nodeID) else {
                return Self.response(.unauthorized)
            }
            guard let summary = summary(), let body = try? JSONEncoder().encode(summary) else {
                return Self.response(.unavailable)
            }
            return Self.response(.ok, body: body)
        }
    }

    static func tokenMatches(_ expected: [UInt8], _ supplied: [UInt8]) -> Bool {
        guard expected.count == 64, supplied.count == 64 else { return false }
        return expected.withUnsafeBytes { lhs in
            supplied.withUnsafeBytes { rhs in
                timingsafe_bcmp(lhs.baseAddress!, rhs.baseAddress!, 64) == 0
            }
        }
    }

    private static func response(_ status: FleetStatus, body: Data = Data()) -> Data {
        let header = "HTTP/1.1 \(status.rawValue)\r\nContent-Type: application/json\r\n"
            + "Cache-Control: no-store\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        let additional: String
        switch status {
        case .unauthorized: additional = "WWW-Authenticate: Bearer\r\n"
        case .methodNotAllowed: additional = "Allow: GET\r\n"
        default: additional = ""
        }
        var response = Data((header + additional + "\r\n").utf8)
        response.append(body)
        return response
    }
}
