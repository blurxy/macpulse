import Foundation

public struct MinuteSummary: Codable, Identifiable, Sendable {
    public let minute: Int
    public var id: Int { minute }
    public var time: Date { Date(timeIntervalSince1970: Double(minute) * 60) }
    public private(set) var cpuC: Double?
    public private(set) var gpuC: Double?
    public private(set) var maxPower: Double?
    public private(set) var thermal: Thermal = .nominal
    public private(set) var pressure: Int?
    public private(set) var pressureLevel: Int?
    public private(set) var processes: [String] = []
    private var powerTotal = 0.0
    private var powerCount = 0
    private var processPower: Double?
    public var meanPower: Double? { powerCount > 0 ? powerTotal / Double(powerCount) : nil }
    public var hottest: Double? { [cpuC, gpuC].compactMap { $0 }.max() }

    private enum CodingKeys: String, CodingKey {
        case minute = "m", cpuC = "c", gpuC = "g", maxPower = "w", thermal = "t",
             pressure = "p", pressureLevel = "l", processes = "n", powerTotal = "s",
             powerCount = "k", processPower = "a"
    }

    public init(time: Date) { minute = Self.index(time) }

    public static func index(_ time: Date) -> Int { Int(floor(time.timeIntervalSince1970 / 60)) }

    public mutating func add(_ values: HeatValues, pressure: Int?, pressureLevel: Int?, processes: [String]) {
        let watts = values.powerW.map(Self.rounded)
        addProcesses(processes, watts: watts)
        if let watts { powerTotal = Self.rounded(powerTotal + watts); powerCount += 1 }
        maxPower = Self.maximum(maxPower, watts)
        cpuC = Self.maximum(cpuC, values.cpuC.map(Self.rounded))
        gpuC = Self.maximum(gpuC, values.gpuC.map(Self.rounded))
        thermal = max(thermal, values.thermal)
        self.pressure = [self.pressure, pressure].compactMap { $0 }.max()
        self.pressureLevel = [self.pressureLevel, pressureLevel].compactMap { $0 }.max()
    }

    public mutating func addProcesses(_ names: [String], watts: Double?) {
        let names = Array(names.filter { !$0.isEmpty }.prefix(3)).map { String($0.prefix(80)) }
        guard !names.isEmpty, processes.isEmpty || (watts ?? 0) >= (processPower ?? 0) else { return }
        processes = names
        processPower = watts.map(Self.rounded)
    }

    mutating func merge(_ other: Self) {
        addProcesses(other.processes, watts: other.processPower)
        powerTotal = Self.rounded(powerTotal + other.powerTotal)
        powerCount += other.powerCount
        maxPower = Self.maximum(maxPower, other.maxPower)
        cpuC = Self.maximum(cpuC, other.cpuC)
        gpuC = Self.maximum(gpuC, other.gpuC)
        thermal = max(thermal, other.thermal)
        pressure = [pressure, other.pressure].compactMap { $0 }.max()
        pressureLevel = [pressureLevel, other.pressureLevel].compactMap { $0 }.max()
    }

    private static func maximum(_ first: Double?, _ second: Double?) -> Double? {
        [first, second].compactMap { $0 }.max()
    }

    private static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
}

public struct MinuteAccumulator {
    public private(set) var current: MinuteSummary?
    public init() {}

    public mutating func accept(time: Date, values: HeatValues, pressure: Int?,
                                pressureLevel: Int?, processes: [String] = []) -> MinuteSummary? {
        let previous = current.flatMap { $0.minute == MinuteSummary.index(time) ? nil : $0 }
        if current == nil || previous != nil { current = MinuteSummary(time: time) }
        current?.add(values, pressure: pressure, pressureLevel: pressureLevel, processes: processes)
        return previous
    }

    public mutating func label(time: Date, names: [String], watts: Double?) {
        guard current?.minute == MinuteSummary.index(time) else { return }
        current?.addProcesses(names, watts: watts)
    }
}

/// UTC day files keep appends small. The caller serializes reads, appends and maintenance.
public final class MinuteStore {
    private let directory: URL
    private let limit: Int
    private var lastWritten: MinuteSummary?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL, limit: Int = 24 * 1024 * 1024) {
        self.directory = directory
        self.limit = limit
    }

    public func append(_ summary: MinuteSummary) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let day = Self.day(summary.minute)
        let file = url(day)
        let cached = lastWritten.flatMap { Self.day($0.minute) == day ? $0 : nil }
        if let last = try cached ?? read(file).last, last.minute >= summary.minute {
            var records = try read(file)
            if let index = records.firstIndex(where: { $0.minute == summary.minute }) { records[index].merge(summary) }
            else {
                records.append(summary)
                records.sort { $0.minute < $1.minute }
            }
            try write(records, to: file)
            lastWritten = records.last
        } else if FileManager.default.fileExists(atPath: file.path) {
            let handle = try FileHandle(forUpdating: file)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([10]) { try handle.write(contentsOf: Data([10])) }
            }
            try handle.write(contentsOf: try line(summary))
            lastWritten = summary
        } else {
            try write([summary], to: file)
            lastWritten = summary
        }
    }

    public func records(in interval: DateInterval) throws -> [MinuteSummary] {
        let start = MinuteSummary.index(interval.start)
        let end = MinuteSummary.index(interval.end)
        return try files().filter { (Self.day(start)...Self.day(end)).contains($0.day) }.flatMap {
            try read($0.url).filter { $0.minute >= start && $0.time < interval.end }
        }
    }

    public func prune(before cutoff: Date) throws {
        let first = MinuteSummary.index(cutoff)
        let day = Self.day(first)
        let fm = FileManager.default
        for file in try files() where file.day <= day {
            if file.day < day {
                try fm.removeItem(at: file.url)
            } else {
                let rows = try read(file.url)
                let retained = rows.filter { $0.minute >= first }
                if retained.count != rows.count { try write(retained, to: file.url) }
            }
        }
        try boundSize()
        lastWritten = nil
    }

    public func boundSize() throws {
        let fm = FileManager.default
        let entries = try files()
        var bytes = entries.reduce(0) { $0 + $1.bytes }
        for (index, file) in entries.enumerated() where bytes > limit {
            if index < entries.count - 1 {
                try fm.removeItem(at: file.url)
                bytes -= file.bytes
            } else {
                var space = limit
                let retained = try read(file.url).reversed().prefix { row in
                    space -= try line(row).count
                    return space >= 0
                }
                try write(Array(retained.reversed()), to: file.url)
                lastWritten = retained.first
            }
        }
    }

    private static func day(_ minute: Int) -> Int { Int(floor(Double(minute) / 1_440)) }
    private func url(_ day: Int) -> URL { directory.appendingPathComponent("\(day).jsonl") }

    private func files() throws -> [(day: Int, url: URL, bytes: Int)] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { file in
                guard file.pathExtension == "jsonl", let day = Int(file.deletingPathExtension().lastPathComponent) else { return nil }
                return (day, file, try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }.sorted { $0.day < $1.day }
    }

    private func read(_ file: URL) throws -> [MinuteSummary] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try Data(contentsOf: file).split(separator: 10).compactMap {
            try? decoder.decode(MinuteSummary.self, from: Data($0))
        }
    }

    private func line(_ summary: MinuteSummary) throws -> Data {
        var data = try encoder.encode(summary)
        data.append(10)
        return data
    }

    private func write(_ rows: [MinuteSummary], to file: URL) throws {
        var data = Data()
        for row in rows { data.append(try line(row)) }
        try data.write(to: file, options: .atomic)
    }
}

public enum TriggerPreview {
    public static func histogram(_ values: [Double], in range: ClosedRange<Double>, bins: Int = 16) -> [Int] {
        guard bins > 0, range.upperBound > range.lowerBound else { return [] }
        var counts = Array(repeating: 0, count: bins)
        for value in values where value.isFinite {
            let fraction = min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
            counts[min(bins - 1, Int(fraction * Double(bins)))] += 1
        }
        return counts
    }

    /// Minute maxima indicate possible crossings. Consecutive observed minutes are
    /// required to infer a sustained crossing; a missing minute breaks the run.
    public static func count(_ minutes: [MinuteSummary], configuration: Configuration) -> Int {
        var tracker = HeatTracker(config: configuration)
        var previous: MinuteSummary?
        var count = 0
        for minute in minutes.sorted(by: { $0.minute < $1.minute }) {
            if let previous, minute.minute - previous.minute > 1 {
                tracker = HeatTracker(config: configuration)
            }
            let values = HeatValues(cpuC: minute.cpuC, gpuC: minute.gpuC, powerW: minute.maxPower, thermal: minute.thermal)
            if case .started = tracker.observe(values, at: minute.time, maximumGap: 60) { count += 1 }
            // Cooldown lasts less than a minute by default, so confirm its endpoint
            // within a cool bucket before considering a new bucket a continuation.
            if configuration.cooldownSeconds < 60, tracker.activeID != nil {
                let time = minute.time.addingTimeInterval(configuration.cooldownSeconds)
                _ = tracker.observe(values, at: time, maximumGap: 60)
            }
            previous = minute
        }
        return count
    }
}
