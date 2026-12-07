import Foundation

public struct PowerShare: Identifiable {
    public let pid: Int32?
    public let label: String
    public let watts: Double
    public var id: Int32? { pid }
}

public enum Attribution {
    /// GPU-time shares distribute measured GPU watts. CPU energy comes from per-process counters.
    public static func watts(total: Double, gpuWatts: Double?, leaders: ProcessLeaders?,
                             names: [Int32: String] = [:]) -> [PowerShare] {
        guard total.isFinite, total > 0 else { return [] }
        var processes: [Int32: (name: String, watts: Double)] = [:]
        for row in leaders?.energy ?? [] where row.value.isFinite && row.value > 0 {
            processes[row.pid, default: (row.name, 0)].watts += row.value
        }
        if let gpuWatts, gpuWatts.isFinite, gpuWatts > 0 {
            for row in leaders?.gpu ?? [] where row.value.isFinite && row.value > 0 {
                processes[row.pid, default: (row.name, 0)].watts += gpuWatts * min(100, row.value) / 100
            }
        }
        let attributed = processes.values.reduce(0) { $0 + $1.watts }
        let scale = attributed > total ? total / attributed : 1
        let ranked = processes.sorted {
            $0.value.watts == $1.value.watts ? $0.key < $1.key : $0.value.watts > $1.value.watts
        }
        let shares = ranked.prefix(3).compactMap { pid, entry -> PowerShare? in
            let watts = entry.watts * scale
            guard watts >= 0.1 else { return nil }
            return PowerShare(pid: pid, label: names[pid] ?? entry.name, watts: watts)
        }
        let remainder = max(0, total - shares.reduce(0) { $0 + $1.watts })
        return shares + [PowerShare(pid: nil, label: "Everything else", watts: remainder)]
    }

    public static func cause(hot: Bool, hasReading: Bool, leaders: ProcessLeaders?,
                             names: [Int32: String] = [:], gpuBusy: Bool = false,
                             past: Bool = false) -> String {
        guard hot else {
            return hasReading ? "Below the heat triggers." : "Waiting for system readings…"
        }
        func name(_ row: ProcessActivity) -> String { names[row.pid] ?? row.name }
        let gpu = gpuBusy ? leaders?.gpu.first : nil
        let cpu = leaders?.cpu.first.flatMap { $0.value >= 30 ? $0 : nil }
        if let gpu, let cpu, gpu.pid != cpu.pid {
            let cores = (cpu.value / 100).formatted(.number.precision(.fractionLength(0...1)))
            return past ? "\(name(gpu)) led GPU activity while \(name(cpu)) used \(cores) CPU cores."
                        : "\(name(gpu)) leads GPU activity while \(name(cpu)) uses \(cores) CPU cores."
        }
        if let gpu { return "\(name(gpu)) \(past ? "led" : "leads") GPU activity." }
        if let cpu {
            let cores = (cpu.value / 100).formatted(.number.precision(.fractionLength(0...1)))
            return "\(name(cpu)) \(past ? "used" : "uses") \(cores) CPU cores."
        }
        if let energy = leaders?.energy.first {
            return "\(name(energy)) \(past ? "led measured" : "leads measured") process energy use."
        }
        return past ? "A heat trigger was crossed. Process activity is unavailable."
                    : "A heat trigger is active. Waiting for process activity…"
    }
}
