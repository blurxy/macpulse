import Foundation
import XCTest
@testable import MacPulseCore

final class HistoryTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testMinuteAggregationAndRestartDoNotDuplicateABucket() throws {
        let directory = try scratch()
        var accumulator = MinuteAccumulator()
        XCTAssertNil(accumulator.accept(time: base, values: values(64, 12), pressure: 22, pressureLevel: 0))
        XCTAssertNil(accumulator.accept(time: base + 10, values: values(70, 18), pressure: 39,
                                        pressureLevel: 1, processes: ["compiler"]))
        XCTAssertNil(accumulator.accept(time: base + 27, values: values(68, 15), pressure: 37,
                                        pressureLevel: 0, processes: ["background"]))
        let first = try XCTUnwrap(accumulator.accept(time: base + 60, values: values(65, 9),
                                                    pressure: 20, pressureLevel: 0))
        XCTAssertEqual(first.cpuC, 70)
        XCTAssertEqual(first.maxPower, 18)
        XCTAssertEqual(first.meanPower, 15)
        XCTAssertEqual(first.pressure, 39)
        XCTAssertEqual(first.pressureLevel, 1)
        XCTAssertEqual(first.processes, ["compiler"])
        try MinuteStore(directory: directory).append(first)
        var resumed = MinuteSummary(time: base + 55)
        resumed.add(values(72, 46), pressure: 42, pressureLevel: 2, processes: ["model"])
        let store = MinuteStore(directory: directory)
        try store.append(resumed)
        let rows = try store.records(in: DateInterval(start: base, duration: 60))
        XCTAssertEqual(rows.count, 1)
        let combined = try XCTUnwrap(rows.first)
        XCTAssertEqual(combined.cpuC, 72)
        XCTAssertEqual(combined.maxPower, 46)
        XCTAssertEqual(combined.meanPower, 22.75)
        XCTAssertEqual(combined.processes, ["model"])
    }

    func testRetentionAndByteCapKeepNewestRecords() throws {
        let directory = try scratch()
        let store = MinuteStore(directory: directory, limit: 420)
        for offset in [0, 60, 86_400, 86_460, 172_800, 172_860] {
            var summary = MinuteSummary(time: base + Double(offset))
            summary.add(values(82, 39), pressure: 70, pressureLevel: 1, processes: [String(repeating: "x", count: 100)])
            try store.append(summary)
        }
        try store.prune(before: base + 86_460)
        let period = DateInterval(start: base, duration: 172_980)
        let rows = try store.records(in: period)
        XCTAssertEqual(rows.last?.time, base + 172_860)
        XCTAssertTrue(rows.allSatisfy { $0.time >= base + 86_460 })
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let size = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        XCTAssertLessThanOrEqual(size, 420)
        try store.prune(before: base + 172_860)
        XCTAssertEqual(try store.records(in: period).map(\.time), [base + 172_860])
    }

    func testTriggerReplayUsesDurationsCooldownAndGaps() {
        let series = [(0, 44.0), (1, 45), (2, 14), (3, 47), (5, 50), (6, 51)].map { offset, watts in
            var item = MinuteSummary(time: base + Double(offset) * 60)
            item.add(values(70, watts), pressure: nil, pressureLevel: nil, processes: [])
            return item
        }
        var config = Configuration()
        XCTAssertEqual(TriggerPreview.count(series, configuration: config), 3)
        config.minimumHeatSeconds = 30
        XCTAssertEqual(TriggerPreview.count(series, configuration: config), 2)
        config.minimumHeatSeconds = 120
        XCTAssertEqual(TriggerPreview.count(series, configuration: config), 0)
        XCTAssertEqual(TriggerPreview.histogram([1, 12, 14, 22, 55], in: 10...50, bins: 4), [3, 1, 0, 1])
    }

    func testCSVUsesSelectedUnitAndEscapesProcessNames() throws {
        var tracker = HeatTracker(config: Configuration())
        guard case .started(var event) = tracker.observe(values(90, 45), at: base) else {
            return XCTFail("Expected heat event")
        }
        event.leaders = ProcessLeaders(windowSeconds: 2, cpu: [],
                                       gpu: [], energy: [ProcessActivity(pid: 12, name: "=test,\"sample\"", value: 2)],
                                       energyUnavailable: 0)
        let csv = HeatCSV.encode([event], unit: .fahrenheit)
        XCTAssertTrue(csv.hasPrefix("start,end,complete,seconds,peak_cpu_f,peak_gpu_f,peak_watts"))
        XCTAssertTrue(csv.contains(",194.00,,45.00,nominal,"))
        XCTAssertTrue(csv.contains("\"'=test,\"\"sample\"\"\""))
        XCTAssertTrue(csv.hasSuffix("\r\n"))
    }

    func testWeekSplitsHeatAcrossHoursAndSchedulesMondayAtNine() throws {
        let calendar = HeatWeek.calendar
        let monday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 8, minute: 59)))
        let next = try XCTUnwrap(HeatWeek.nextDelivery(after: monday, calendar: calendar))
        XCTAssertEqual(calendar.component(.weekday, from: next), 2)
        XCTAssertEqual(calendar.component(.hour, from: next), 9)
        XCTAssertEqual(next.timeIntervalSince(monday), 60)
        var tracker = HeatTracker(config: Configuration())
        guard case .started(var event) = tracker.observe(values(93, 48), at: monday) else {
            return XCTFail("Expected heat event")
        }
        event.end = next + 120
        event.ended = true
        let week = HeatWeek(containing: monday, events: [event], calendar: calendar)
        XCTAssertEqual(week.hours[0][8], 60)
        XCTAssertEqual(week.hours[0][9], 120)
        XCTAssertEqual(week.totalSeconds, 180)
        XCTAssertEqual(week.busiestHour, 9)
    }

    func testLogPrunesEventArchivesAndDecodesLegacyFields() throws {
        let root = try scratch()
        let log = HeatLog(url: root.appendingPathComponent("heatlog.jsonl"), limit: 1000)
        var ids: [UUID] = []
        for offset in 0..<8 {
            var tracker = HeatTracker(config: Configuration())
            guard case .started(let event) = tracker.observe(values(90, 42), at: base + Double(offset) * 60) else {
                return XCTFail("Expected heat event")
            }
            try log.save(event)
            ids.append(event.id)
        }
        try log.prune(before: base + 360)
        let retained = try log.recent()
        XCTAssertEqual(retained.map(\.id), ids.suffix(2).reversed())
        XCTAssertTrue(retained.allSatisfy { $0.timeline == nil && $0.peakLeaders == nil })
    }

    private func values(_ temp: Double, _ power: Double) -> HeatValues {
        HeatValues(cpuC: temp, gpuC: nil, powerW: power, thermal: .nominal)
    }

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}
