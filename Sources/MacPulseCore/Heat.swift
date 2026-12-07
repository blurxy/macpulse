import Foundation

public struct HeatValues: Codable, Sendable {
    public let cpuC: Double?
    public let gpuC: Double?
    public let powerW: Double?
    public let thermal: Thermal

    public init(cpuC: Double?, gpuC: Double?, powerW: Double?, thermal: Thermal) {
        self.cpuC = cpuC
        self.gpuC = gpuC
        self.powerW = powerW
        self.thermal = thermal
    }

    public init(_ sample: SystemSample) {
        self.init(cpuC: sample.reading?.temp.cpuTempAvg, gpuC: sample.reading?.temp.gpuTempAvg,
                  powerW: sample.reading?.heatPower, thermal: sample.thermal)
    }

    func peaks(with next: Self) -> Self {
        func maximum(_ a: Double?, _ b: Double?) -> Double? { [a, b].compactMap { $0 }.max() }
        return Self(cpuC: maximum(cpuC, next.cpuC), gpuC: maximum(gpuC, next.gpuC),
                    powerW: maximum(powerW, next.powerW), thermal: max(thermal, next.thermal))
    }
}

public struct ProcessActivity: Codable, Sendable {
    public let pid: Int32
    public let name: String
    public let value: Double

    public init(pid: Int32, name: String, value: Double) {
        self.pid = pid
        self.name = name
        self.value = value
    }
}

public struct ProcessLeaders: Codable, Sendable {
    public let windowSeconds: Double
    public let cpu: [ProcessActivity]
    public let gpu: [ProcessActivity]
    public let energy: [ProcessActivity]
    public let energyUnavailable: Int

    public init(windowSeconds: Double, cpu: [ProcessActivity], gpu: [ProcessActivity],
                energy: [ProcessActivity], energyUnavailable: Int) {
        self.windowSeconds = windowSeconds
        self.cpu = cpu
        self.gpu = gpu
        self.energy = energy
        self.energyUnavailable = energyUnavailable
    }
}

public struct HeatEvent: Codable, Sendable {
    public let id: UUID
    public let start: Date
    public var end: Date
    public var ended: Bool
    public let crossings: HeatValues
    public var peak: HeatValues
    public let history: [SystemSample]
    public var leaders: ProcessLeaders?
    public var peakLeaders: ProcessLeaders? = nil
    public var peakActivityTime: Date? = nil
    public var modelNames: [Int32: String]? = nil
    public var peakSample: ReplayPoint? = nil
    public var timeline: [ReplayPoint]? = nil
    public var triggers: RecordedTriggers? = nil
    public var agentHolds: [ObservedHold]? = nil
}

public struct HeatTracker {
    public enum Change {
        case started(HeatEvent), updated(HeatEvent)
    }

    private var config: Configuration
    private var current: HeatEvent?
    private struct Candidate {
        let start: Date
        let crossing: HeatValues
        var peak: HeatValues
        var last: Date
    }

    private var candidate: Candidate?
    private var coolSince: Date?
    private var heldSensors: Set<Sensor> = []

    private enum Sensor: CaseIterable {
        case cpu, gpu, power, thermal

        func value(in values: HeatValues) -> Double? {
            switch self {
            case .cpu: return values.cpuC
            case .gpu: return values.gpuC
            case .power: return values.powerW
            case .thermal: return Double(values.thermal.rawValue)
            }
        }

        func threshold(_ config: Configuration) -> Double {
            switch self {
            case .cpu, .gpu: return config.temperatureC
            case .power: return config.powerW
            case .thermal: return Double(config.thermalThreshold.rawValue)
            }
        }

        func hysteresis(_ config: Configuration) -> Double {
            switch self {
            case .cpu, .gpu: return config.temperatureHysteresisC
            case .power: return config.powerHysteresisW
            case .thermal: return 0
            }
        }
    }

    public init(config: Configuration) { self.config = config }

    public var activeID: UUID? { current?.id }

    public mutating func apply(_ next: Configuration) {
        if config.temperatureC != next.temperatureC || config.powerW != next.powerW ||
            config.thermalThreshold != next.thermalThreshold || config.watchThermal != next.watchThermal ||
            config.minimumHeatSeconds != next.minimumHeatSeconds {
            candidate = nil
            heldSensors.removeAll()
            coolSince = nil
        }
        config = next
    }

    public mutating func observe(_ values: HeatValues, at time: Date, history: @autoclosure () -> [SystemSample] = [],
                                 maximumGap: TimeInterval? = nil) -> Change? {
        let crossed = Set(Sensor.allCases.filter { sensor in
            guard sensor != .thermal || config.watchThermal else { return false }
            return sensor.value(in: values).map { $0 >= sensor.threshold(config) } ?? false
        })
        heldSensors.formUnion(crossed)
        heldSensors = heldSensors.filter { sensor in
            sensor.value(in: values).map { $0 >= sensor.threshold(config) - sensor.hysteresis(config) } ?? true
        }

        guard var event = current else {
            guard !crossed.isEmpty else {
                candidate = nil
                heldSensors.removeAll()
                return nil
            }
            let crossing = HeatValues(cpuC: crossed.contains(.cpu) ? values.cpuC : nil,
                                      gpuC: crossed.contains(.gpu) ? values.gpuC : nil,
                                      powerW: crossed.contains(.power) ? values.powerW : nil,
                                      thermal: crossed.contains(.thermal) ? values.thermal : .nominal)
            if let previous = candidate,
               time < previous.last || time.timeIntervalSince(previous.last) > (maximumGap ?? .infinity) {
                candidate = nil
                heldSensors = crossed
            }
            var pending = candidate ?? Candidate(start: time, crossing: crossing, peak: values, last: time)
            pending.last = time
            pending.peak = pending.peak.peaks(with: values)
            if !crossed.contains(.thermal), time.timeIntervalSince(pending.start) < config.minimumHeatSeconds {
                candidate = pending
                return nil
            }
            candidate = nil
            let started = HeatEvent(id: UUID(), start: pending.start, end: time, ended: false,
                                    crossings: pending.crossing.peaks(with: crossing),
                                    peak: pending.peak, history: history(), leaders: nil)
            current = started
            return .started(started)
        }

        event.peak = event.peak.peaks(with: values)
        if heldSensors.isEmpty {
            coolSince = coolSince ?? time
            if let coolSince, time.timeIntervalSince(coolSince) >= config.cooldownSeconds {
                event.end = coolSince
                event.ended = true
                self.coolSince = nil
                current = nil
                return .updated(event)
            }
        } else {
            event.end = time
            coolSince = nil
        }
        current = event
        return .updated(event)
    }
}
