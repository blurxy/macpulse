import Darwin
import Foundation

public struct FleetSummary: Codable, Equatable, Sendable {
    public struct Categories: Codable, Equatable, Sendable {
        public fileprivate(set) var gpuModel = 0
        public fileprivate(set) var heavyBuild = 0

        private enum CodingKeys: String, CodingKey {
            case gpuModel = "gpu_model"
            case heavyBuild = "heavy_build"
        }

        fileprivate init() {}

        public init(from decoder: Decoder) throws {
            let values = try FleetConfiguration.strictContainer(decoder, keyedBy: CodingKeys.self)
            gpuModel = try values.decode(Int.self, forKey: .gpuModel)
            heavyBuild = try values.decode(Int.self, forKey: .heavyBuild)
        }
    }

    public let cpuTemp: Double?
    public let gpuTemp: Double?
    public let cpuBusy: Double?
    public let load1m: Double?
    public let freeRAM: Double?
    public let freeVRAM: Double?
    public let diskPercent: Double?
    public let categories: Categories

    public init(reading: MacmonReading?, disk: DiskSpace?, slotKinds: [SlotKind],
         loadAverage: Double? = FleetSummary.currentLoadAverage()) {
        load1m = loadAverage.flatMap { (0...100_000).contains($0) ? ($0 * 100).rounded() / 100 : nil }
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
        freeVRAM = nil
        if let disk, disk.totalBytes > 0, (0...disk.totalBytes).contains(disk.freeBytes) {
            diskPercent = 100 * Double(disk.totalBytes - disk.freeBytes) / Double(disk.totalBytes)
        } else {
            diskPercent = nil
        }

        var counts = Categories()
        for kind in slotKinds {
            switch kind {
            case .gpuModel: counts.gpuModel += 1
            case .heavyBuild: counts.heavyBuild += 1
            }
        }
        categories = counts
    }

    public static func currentLoadAverage() -> Double? {
        var loads = [Double](repeating: 0, count: 1)
        return getloadavg(&loads, 1) == 1 ? loads[0] : nil
    }

    private enum CodingKeys: String, CodingKey {
        case cpu_temp_c, gpu_temp_c, load_1m, cpu_busy_pct, free_ram_gb, free_vram_gb, disk_pct, slot_count, slot_categories
    }

    public var slotCount: Int { categories.gpuModel + categories.heavyBuild }

    var rank: Double {
        let busy = cpuBusy.map { $0 / 100 * 8 } ?? load1m ?? 4
        let heat = max(0, (cpuTemp ?? 70) - 70)
        return (freeRAM ?? 0) + (freeVRAM ?? 0) - 2 * Double(slotCount) - busy - heat
    }

    public init(from decoder: Decoder) throws {
        let values = try FleetConfiguration.strictContainer(decoder, keyedBy: CodingKeys.self)
        func metric(_ key: CodingKeys, in bounds: ClosedRange<Double>) throws -> Double? {
            guard let value = try values.decodeIfPresent(Double.self, forKey: key) else { return nil }
            guard bounds.contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Fleet metric out of range.")
            }
            return value
        }
        cpuTemp = try metric(.cpu_temp_c, in: -40...150)
        gpuTemp = try metric(.gpu_temp_c, in: -40...150)
        load1m = try metric(.load_1m, in: 0...100_000)
        cpuBusy = try metric(.cpu_busy_pct, in: 0...100)
        freeRAM = try metric(.free_ram_gb, in: 0...1_000_000)
        freeVRAM = try metric(.free_vram_gb, in: 0...10_000)
        diskPercent = try metric(.disk_pct, in: 0...100)
        let count = try values.decode(Int.self, forKey: .slot_count)
        let categories = try values.decode(Categories.self, forKey: .slot_categories)
        guard (0...100_000).contains(count),
              (0...count).contains(categories.gpuModel),
              categories.heavyBuild == count - categories.gpuModel else {
            throw DecodingError.dataCorruptedError(forKey: .slot_count, in: values, debugDescription: "Invalid Fleet slot counts.")
        }
        self.categories = categories
    }

    public func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(cpuTemp, forKey: .cpu_temp_c)
        try object.encode(gpuTemp, forKey: .gpu_temp_c)
        try object.encode(load1m, forKey: .load_1m)
        try object.encode(cpuBusy, forKey: .cpu_busy_pct)
        try object.encode(freeRAM, forKey: .free_ram_gb)
        try object.encode(freeVRAM, forKey: .free_vram_gb)
        try object.encode(diskPercent, forKey: .disk_pct)
        try object.encode(slotCount, forKey: .slot_count)
        try object.encode(categories, forKey: .slot_categories)
    }
}
