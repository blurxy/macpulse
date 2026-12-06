import Foundation

public struct MacmonReading: Codable {
    public struct Temperatures: Codable {
        public let cpuTempAvg: Double?
        public let gpuTempAvg: Double?
    }

    public struct Fan: Codable {
        public let name: String
        public let rpm: Int
        public let maxRpm: Int
    }

    public struct Memory: Codable {
        public let ramTotal: UInt64
        public let ramUsage: UInt64
        public let swapTotal: UInt64
        public let swapUsage: UInt64
        public let pressureLevel: Int?
        public let pressurePercent: Int?
    }

    public let temp: Temperatures
    public let fans: [Fan]
    public let cpuPower: Double?
    public let gpuPower: Double?
    public let anePower: Double?
    public let sysPower: Double?
    public let allPower: Double?
    public let cpuUsagePct: Double?
    public let gpuUsage: [Double]
    public let memory: Memory

    public var systemPower: Double? { sysPower.flatMap { $0 > 0 ? $0 : nil } ?? allPower }
    public var heatPower: Double? { [sysPower, allPower].compactMap { $0 }.max() }
    public var gpuLoad: Double? { gpuUsage.dropFirst().first }

    public static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Self.self, from: data)
    }
}

public enum Thermal: Int, Codable, Comparable {
    case nominal, fair, serious, critical

    public init(_ value: ProcessInfo.ThermalState) {
        self = Thermal(rawValue: value.rawValue) ?? .nominal
    }

    public static func < (lhs: Thermal, rhs: Thermal) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct SystemSample: Codable {
    public let time: Date
    public let reading: MacmonReading?
    public let thermal: Thermal

    public init(time: Date = Date(), reading: MacmonReading?, thermal: Thermal) {
        self.time = time
        self.reading = reading
        self.thermal = thermal
    }
}

public struct Configuration: Codable {
    public var temperatureC: Double = 90
    public var powerW: Double = 30
    public var thermalThreshold: Thermal = .serious
    public var temperatureHysteresisC: Double = 5
    public var powerHysteresisW: Double = 4
    public var cooldownSeconds: TimeInterval = 20
    public var sampleIntervalMS: Int = 4_000
    public var modelScanSeconds: TimeInterval = 45
    public var snapshotSeconds: TimeInterval = 2
    public var logBytes: Int = 2_000_000

    public init() {}

    public static func load(from url: URL) throws -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let defaults = try encoder.encode(Self())
        guard FileManager.default.fileExists(atPath: url.path) else {
            try defaults.write(to: url, options: .atomic)
            return Self()
        }
        let data = try Data(contentsOf: url)
        var values = try JSONSerialization.jsonObject(with: defaults) as? [String: Any] ?? [:]
        guard let userValues = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        values.merge(userValues) { _, supplied in supplied }
        let config = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: values))
        guard (1...150).contains(config.temperatureC),
              (1...500).contains(config.powerW),
              (0...config.temperatureC).contains(config.temperatureHysteresisC),
              (0...config.powerW).contains(config.powerHysteresisW),
              (0...600).contains(config.cooldownSeconds),
              (1_000...60_000).contains(config.sampleIntervalMS),
              (10...600).contains(config.modelScanSeconds),
              (0.5...10).contains(config.snapshotSeconds),
              (500_000...20_000_000).contains(config.logBytes),
              config.thermalThreshold >= .fair else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return config
    }
}
