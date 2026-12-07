import Foundation

public enum TemperatureUnit: String, Codable, CaseIterable, Sendable {
    case celsius = "°C", fahrenheit = "°F"

    public func display(_ celsius: Double?) -> String {
        guard let celsius else { return "—" }
        return value(celsius).formatted(.number.precision(.fractionLength(0))) + rawValue
    }

    public func value(_ celsius: Double) -> Double {
        self == .celsius ? celsius : celsius * 9 / 5 + 32
    }
}

public enum HeatAlert: String, Codable, CaseIterable, Sendable {
    case notificationAndRed, redOnly, silent

    public var label: String {
        switch self {
        case .notificationAndRed: return "Notification + red icon"
        case .redOnly: return "Red icon only"
        case .silent: return "Silent"
        }
    }
}

public enum ModelRuntime: String, Codable, CaseIterable, Sendable {
    case mlxLM = "mlx_lm", mlxWhisper = "mlx-whisper", ollama = "Ollama", other = "Other"

    public static func detect(process: String, arguments: [String], model: String? = nil) -> Self {
        let tokens = ([process] + Array(arguments.prefix(4))).map {
            ($0 as NSString).lastPathComponent.lowercased().replacingOccurrences(of: "-", with: "_")
        }
        if tokens.contains(where: { $0.hasPrefix("ollama") }) { return .ollama }
        if tokens.contains(where: { $0.contains("whisper") }) { return .mlxWhisper }
        if tokens.contains(where: { $0.hasPrefix("mlx_lm") }) { return .mlxLM }
        if model?.localizedCaseInsensitiveContains("whisper") == true { return .mlxWhisper }
        return .other
    }
}

public struct ModelPreference: Codable, Equatable, Sendable {
    public var name = ""
    public var hidden = false
    public var runtime: ModelRuntime?
    public init() {}
}

public struct Configuration: Codable, Equatable, Sendable {
    public var temperatureC: Double = 85
    public var powerW: Double = 40
    public var thermalThreshold: Thermal = .serious
    public var watchThermal = true
    public var minimumHeatSeconds: TimeInterval = 0
    public var temperatureHysteresisC: Double = 5
    public var powerHysteresisW: Double = 4
    public var cooldownSeconds: TimeInterval = 20
    public var sampleIntervalMS: Int = 4_000
    public var modelScanSeconds: TimeInterval = 45
    public var snapshotSeconds: TimeInterval = 2
    public var logBytes: Int = 2_000_000
    public var temperatureUnit = TemperatureUnit.celsius
    public var showTemperature = true
    public var showPower = true
    public var showModelCount = true
    public var showMemoryPressure = true
    public var alert = HeatAlert.notificationAndRed
    public var launchAtLogin: Bool?
    public var watchMLX = true
    public var watchWhisper = true
    public var watchOllama = true
    public var modelPreferences: [String: ModelPreference] = [:]
    public var retentionDays = 30
    public var weeklySummary = false
    public var lastWeeklySummary: Date?
    public var slotMaxMinutes = SlotStore.defaultCapMinutes
    public var offload: OffloadTarget?
    public var diskFreeAlertGB: Double = 10

    public init() {}

    public func watches(_ runtime: ModelRuntime) -> Bool {
        switch runtime {
        case .mlxLM: return watchMLX
        case .mlxWhisper: return watchWhisper
        case .ollama: return watchOllama
        case .other: return true
        }
    }

    public func modelName(_ model: String) -> String {
        let alias = modelPreferences[model]?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return alias.flatMap { $0.isEmpty ? nil : $0 } ?? model
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    public static func load(from url: URL, createIfMissing: Bool = true) throws -> Self {
        let defaults = Self()
        guard FileManager.default.fileExists(atPath: url.path) else {
            if createIfMissing { try defaults.save(to: url) }
            return defaults
        }
        var values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? [String: Any] ?? [:]
        let data = try Data(contentsOf: url)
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
              (0...300).contains(config.minimumHeatSeconds),
              (1_000...60_000).contains(config.sampleIntervalMS),
              (10...600).contains(config.modelScanSeconds),
              (0.5...10).contains(config.snapshotSeconds),
              (500_000...20_000_000).contains(config.logBytes),
              [7, 30, 90].contains(config.retentionDays),
              (1...1440).contains(config.slotMaxMinutes),
              (0...10_000).contains(config.diskFreeAlertGB),
              config.thermalThreshold >= .fair else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return config
    }
}
