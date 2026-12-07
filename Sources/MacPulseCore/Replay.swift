import Foundation

public struct ReplayPoint: Codable, Identifiable, Sendable {
    public let time: Date
    public let cpuC: Double?
    public let gpuC: Double?
    public let power: Double?
    public let cpuPower: Double?
    public let gpuPower: Double?
    public let anePower: Double?
    public let gpuLoad: Double?
    public let fanPercent: Double?
    public let pressure: Int?
    public let swapBytes: UInt64?
    public let thermal: Thermal

    public var id: Date { time }
    public var hottest: Double? { [cpuC, gpuC].compactMap { $0 }.max() }

    public init(_ sample: SystemSample) {
        time = sample.time
        let reading = sample.reading
        cpuC = reading?.temp.cpuTempAvg
        gpuC = reading?.temp.gpuTempAvg
        power = reading?.heatPower
        cpuPower = reading?.cpuPower
        gpuPower = reading?.gpuPower
        anePower = reading?.anePower
        gpuLoad = reading?.gpuLoad
        fanPercent = reading?.fans.filter { $0.maxRpm > 0 }
            .map { 100 * Double($0.rpm) / Double($0.maxRpm) }.max()
        pressure = reading?.memory.pressurePercent
        swapBytes = reading?.memory.swapUsage
        thermal = sample.thermal
    }

    /// Rank by measured power, with temperature and thermal state as tie breakers.
    public func isHigherLoad(than other: Self) -> Bool {
        (power ?? -1, hottest ?? -1, thermal.rawValue) > (other.power ?? -1, other.hottest ?? -1, other.thermal.rawValue)
    }
}

public struct RecordedTriggers: Codable, Sendable {
    public let temperatureC: Double
    public let powerW: Double

    public init(_ configuration: Configuration) {
        temperatureC = configuration.temperatureC
        powerW = configuration.powerW
    }
}

public extension HeatEvent {
    var derivedCause: String {
        Attribution.cause(hot: true, hasReading: true, leaders: topProcesses, names: modelNames ?? [:],
                          gpuBusy: (peakSample?.gpuLoad ?? 0) >= 0.20 ||
                              (topProcesses?.gpu.first.map { modelNames?[$0.pid] != nil } ?? false),
                          past: true)
    }

    var topProcesses: ProcessLeaders? { peakLeaders ?? leaders }

    var hottest: Double? { [peak.cpuC, peak.gpuC].compactMap { $0 }.max() }

    var topNames: [String] {
        guard let topProcesses else { return [] }
        let ranked = topProcesses.energy + topProcesses.cpu + topProcesses.gpu
        var seen: Set<String> = []
        return Array(ranked.compactMap { activity in
            let name = modelNames?[activity.pid] ?? activity.name
            return seen.insert(name).inserted ? name : nil
        }.prefix(3))
    }

    var series: [ReplayPoint] {
        let points = history.map(ReplayPoint.init) + (timeline ?? []) + [peakSample].compactMap { $0 }
        return Dictionary(grouping: points, by: \.time).values.compactMap(\.first).sorted { $0.time < $1.time }
    }
}

public enum HeatCSV {
    public static func encode(_ events: [HeatEvent], unit: TemperatureUnit) -> String {
        let temperature = unit == .fahrenheit ? "f" : "c"
        let heading = ["start", "end", "complete", "seconds", "peak_cpu_\(temperature)",
                       "peak_gpu_\(temperature)", "peak_watts", "thermal_state", "top_processes"]
        let iso = ISO8601DateFormatter()
        func decimal(_ value: Double?) -> String {
            value.map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? ""
        }
        func cell(_ text: String) -> String {
            var safe = text
            // Prevent a process label from being evaluated as a spreadsheet formula.
            if let first = safe.drop(while: \.isWhitespace).first, "=+-@".contains(first) {
                safe = "'" + safe
            }
            if safe.contains(where: { ",\"\r\n".contains($0) }) {
                return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return safe
        }
        let rows = events.sorted { $0.start < $1.start }.map { event in
            [iso.string(from: event.start), iso.string(from: event.end), String(event.ended),
             decimal(event.end.timeIntervalSince(event.start)), decimal(event.peak.cpuC.map(unit.value)),
             decimal(event.peak.gpuC.map(unit.value)), decimal(event.peak.powerW),
             String(describing: event.peak.thermal), cell(event.topNames.joined(separator: "; "))]
        }
        return ([heading] + rows).map { $0.joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }
}

public struct HeatWeek {
    public let interval: DateInterval
    public let events: [HeatEvent]
    public let hours: [[TimeInterval]]
    public let leaders: [(name: String, seconds: TimeInterval)]
    public let totalSeconds: TimeInterval
    public let busiestHour: Int?

    public static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    public init(containing date: Date, events: [HeatEvent], calendar: Calendar = Self.calendar) {
        let week = calendar.dateInterval(of: .weekOfYear, for: date) ?? DateInterval(start: date, duration: 7 * 86_400)
        interval = week
        self.events = events.filter { $0.start < week.end && $0.end >= week.start }
        var grid = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        var names: [String: TimeInterval] = [:]
        for event in self.events {
            var left = max(event.start, week.start)
            let right = min(event.end, week.end)
            let elapsed = max(0, right.timeIntervalSince(left))
            if let name = event.topNames.first { names[name, default: 0] += elapsed }
            while left < right {
                let hour = calendar.component(.hour, from: left)
                let day = (calendar.component(.weekday, from: left) - calendar.firstWeekday + 7) % 7
                guard let end = calendar.dateInterval(of: .hour, for: left)?.end, end > left else { break }
                let next = min(right, end)
                grid[day][hour] += next.timeIntervalSince(left)
                left = next
            }
        }
        hours = grid
        leaders = names.map { ($0.key, $0.value) }.sorted {
            $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1
        }
        let sums = (0..<24).map { hour in grid.reduce(0) { $0 + $1[hour] } }
        totalSeconds = sums.reduce(0, +)
        busiestHour = sums.indices.max { sums[$0] < sums[$1] }.flatMap { sums[$0] > 0 ? $0 : nil }
    }

    public static func nextDelivery(after date: Date, calendar: Calendar = Self.calendar) -> Date? {
        calendar.nextDate(after: date, matching: DateComponents(hour: 9, minute: 0, weekday: 2),
                          matchingPolicy: .nextTime)
    }
}
