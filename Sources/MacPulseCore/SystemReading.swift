import Foundation

public struct MacmonReading: Codable, Sendable {
    public struct Temperatures: Codable, Sendable {
        public let cpuTempAvg: Double?
        public let gpuTempAvg: Double?
    }

    public struct Fan: Codable, Sendable {
        public let name: String
        public let rpm: Int
        public let maxRpm: Int
    }

    public struct Memory: Codable, Sendable {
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
    public private(set) var cpuActiveRatio: Double?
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

public enum Thermal: Int, Codable, Sendable, Comparable {
    case nominal, fair, serious, critical

    public init(_ value: ProcessInfo.ThermalState) {
        self = Thermal(rawValue: value.rawValue) ?? .nominal
    }

    public static func < (lhs: Thermal, rhs: Thermal) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct SystemSample: Codable, Sendable {
    public let time: Date
    public let reading: MacmonReading?
    public let thermal: Thermal

    public init(time: Date = Date(), reading: MacmonReading?, thermal: Thermal) {
        self.time = time
        self.reading = reading
        self.thermal = thermal
    }
}
