import Foundation
import XCTest
@testable import MacPulseCore

final class MacPulseTests: XCTestCase {
    func testLiveMacmonSchema() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "macmon-m2-pro", withExtension: "json"))
        let reading = try MacmonReading.decode(Data(contentsOf: url))
        XCTAssertGreaterThan(try XCTUnwrap(reading.temp.cpuTempAvg), 0)
        XCTAssertGreaterThan(try XCTUnwrap(reading.temp.gpuTempAvg), 0)
        XCTAssertGreaterThan(try XCTUnwrap(reading.sysPower), 0)
        XCTAssertNotNil(reading.anePower)
        XCTAssertNotNil(reading.cpuPower)
        XCTAssertNotNil(reading.gpuPower)
        XCTAssertNotNil(reading.allPower)
        XCTAssertEqual(reading.fans.map(\.maxRpm), [5349, 5777])
        XCTAssertTrue((0...1).contains(try XCTUnwrap(reading.cpuUsagePct)))
        XCTAssertTrue((0...1).contains(try XCTUnwrap(reading.gpuLoad)))
        XCTAssertEqual(reading.memory.ramTotal, 16 * 1024 * 1024 * 1024)
        XCTAssertNotNil(reading.memory.pressurePercent)
        XCTAssertNotNil(reading.memory.pressureLevel)
    }

    func testModelArgumentsAndMappedPaths() {
        XCTAssertEqual(ModelNames.fromArguments(
            ["python3", "-m", "mlx_lm", "server", "--model", "example/small"], process: "Python"
        ), "example/small")
        XCTAssertEqual(ModelNames.fromArguments(["runner", "-m=/tmp/model.gguf"], process: "runner"), "model.gguf")
        XCTAssertEqual(ModelNames.fromArguments(["llama", "-m", "example/quantized"], process: "llama"),
                       "example/quantized")
        XCTAssertEqual(ModelNames.fromArguments(["python", "-m", "mlx_lm", "example/small"], process: "Python"),
                       "example/small")
        XCTAssertNil(ModelNames.fromArguments(["python3", "-m", "unittest", "tests/unit"], process: "Python"))
        XCTAssertNil(ModelNames.fromArguments(["chat", "--model", "remote-chat-v3"], process: "chat"))
        XCTAssertEqual(ModelNames.fromArguments(["llama-server", "-m", "local-model"], process: "llama-server"),
                       "local-model")
        XCTAssertNil(ModelNames.fromArguments(["ollama", "runner", "--model", "/tmp/blobs/sha256-aaa"],
                                              process: "ollama"))
        XCTAssertEqual(ModelNames.fromPath("/tmp/hub/models--example--whisper/snapshots/abc/weights.safetensors"),
                       "example/whisper")
        XCTAssertEqual(ModelNames.fromPath("/tmp/hub/models--whisper/blobs/abc"), "whisper")
        XCTAssertNil(ModelNames.fromPath("/tmp/weights.safetensors"))
    }

    func testOllamaManifestUsesOnlyModelLayers() throws {
        let root = try scratch()
        let url = root.appendingPathComponent("manifests/registry.ollama.ai/library/tiny/latest")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
            {"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:aaa"},
                       {"mediaType":"application/vnd.ollama.image.license","digest":"sha256:bbb"}]}
            """.utf8).write(to: url)
        let index = ModelNames.ollamaModels(in: root)
        XCTAssertEqual(index, ["sha256-aaa": "tiny:latest"])
        XCTAssertEqual(ModelNames.ollamaModel(from: "/tmp/models/blobs/sha256-aaa", blobs: index), "tiny:latest")
        XCTAssertNil(ModelNames.ollamaModel(from: "/tmp/models/blobs/sha256-bbb", blobs: index))
        let other = url.deletingLastPathComponent().appendingPathComponent("running")
        try Data(contentsOf: url).write(to: other)
        XCTAssertEqual(ModelNames.ollamaModels(in: root, preferred: ["tiny:running"]),
                       ["sha256-aaa": "tiny:running"])
    }

    func testTemperatureHysteresisAndCooldownMergeBriefRecrossing() throws {
        var config = Configuration()
        config.cooldownSeconds = 10
        config.temperatureC = 90
        var tracker = HeatTracker(config: config)
        let start = Date(timeIntervalSince1970: 1000)
        func sample(_ cpu: Double?, at offset: Double) -> HeatTracker.Change? {
            tracker.observe(.init(cpuC: cpu, gpuC: 43, powerW: 10, thermal: .nominal),
                            at: start.addingTimeInterval(offset))
        }

        XCTAssertNil(sample(89, at: 0))
        guard case .started(let active) = sample(90, at: 1) else { return XCTFail("Threshold did not start event") }
        XCTAssertEqual(active.crossings.cpuC, 90)
        guard case .updated(let held) = sample(85, at: 12) else { return XCTFail("Hysteresis lost active event") }
        XCTAssertEqual(held.end, start.addingTimeInterval(12))
        guard case .updated(let unavailable) = sample(nil, at: 13) else { return XCTFail("Missing sensor ended event") }
        XCTAssertFalse(unavailable.ended)
        _ = sample(84, at: 14)
        guard case .updated(let resumed) = sample(97, at: 20) else { return XCTFail("Cooldown split the event") }
        XCTAssertEqual(resumed.id, active.id)
        XCTAssertEqual(resumed.peak.cpuC, 97)
        _ = sample(84, at: 21)
        guard case .updated(let ended) = sample(84, at: 31) else { return XCTFail("Cooldown did not end event") }
        XCTAssertTrue(ended.ended)
        XCTAssertEqual(ended.end, start.addingTimeInterval(21))
        guard case .started(let next) = sample(90, at: 32) else { return XCTFail("New spell was missed") }
        XCTAssertNotEqual(next.id, active.id)
    }

    func testPowerGPUThermalAndHistory() {
        let time = Date()
        let history = [SystemSample(time: time, reading: nil, thermal: .fair)]
        for values in [
            HeatValues(cpuC: nil, gpuC: 90, powerW: nil, thermal: .nominal),
            HeatValues(cpuC: nil, gpuC: nil, powerW: 40, thermal: .fair),
            HeatValues(cpuC: nil, gpuC: nil, powerW: nil, thermal: .serious)
        ] {
            var tracker = HeatTracker(config: Configuration())
            guard case .started(let event) = tracker.observe(values, at: time, history: history) else {
                return XCTFail("Crossing did not trigger")
            }
            XCTAssertEqual(event.history.first?.time, time)
            XCTAssertEqual(event.start, time)
        }
    }

    func testLogRotatesAndUpdatesOneRecordPerEvent() throws {
        let root = try scratch()
        let limit = 900
        let log = HeatLog(url: root.appendingPathComponent("heatlog.jsonl"), limit: limit)
        let start = Date(timeIntervalSince1970: 1000)

        var ids: [UUID] = []
        for offset in 0..<12 {
            var tracker = HeatTracker(config: Configuration())
            let time = start.addingTimeInterval(Double(offset) * 60)
            let values = HeatValues(cpuC: 96, gpuC: 60, powerW: 33, thermal: .serious)
            guard case .started(var event) = tracker.observe(values, at: time, history: [
                SystemSample(time: time, reading: nil, thermal: .serious)
            ]) else { return XCTFail("Threshold did not start event") }
            ids.append(event.id)
            try log.save(event)
            event.end = time.addingTimeInterval(2)
            event.ended = true
            try log.save(event)
        }
        let recent = try log.recent()
        XCTAssertLessThan(recent.count, ids.count)
        XCTAssertGreaterThan(recent.count, 1)
        XCTAssertEqual(recent.first?.id, ids.last)
        XCTAssertEqual(Set(recent.map(\.id)).count, recent.count)
        XCTAssertTrue(recent.allSatisfy(\.ended))
        XCTAssertLessThanOrEqual(try Data(contentsOf: log.url).count, limit)
        XCTAssertLessThanOrEqual(try Data(contentsOf: log.archive).count, limit)
    }

    func testPartialConfigUsesDefaults() throws {
        let url = try scratch().appendingPathComponent("config.json")
        try Data(#"{"powerW": 14}"#.utf8).write(to: url)
        let config = try Configuration.load(from: url)
        XCTAssertEqual(config.powerW, 14)
        XCTAssertEqual(config.temperatureC, 85)
        XCTAssertEqual(config.sampleIntervalMS, 4000)
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}
