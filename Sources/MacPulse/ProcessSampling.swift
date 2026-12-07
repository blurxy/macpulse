import Darwin
import Foundation
import IOKit
import MacPulseCore
import ProcessProbe

private final class Strings { var values: [String] = [] }

private let collectString: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = {
    guard let string = $0, let context = $1 else { return }
    if let value = String(validatingCString: string) {
        Unmanaged<Strings>.fromOpaque(context).takeUnretainedValue().values.append(value)
    }
}

private func allPIDs(ownOnly: Bool) -> [pid_t] {
    var count = 0
    guard let pids = mp_pids(ownOnly, &count) else { return [] }
    defer { free(pids) }
    return UnsafeBufferPointer(start: pids, count: count).filter { $0 > 0 }
}

private struct ProcessIdentity: Hashable {
    let pid: pid_t
    let seconds: UInt64
    let microseconds: UInt64

    var start: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(microseconds) / 1_000_000)
    }
}

private struct ProcessDetails {
    let identity: ProcessIdentity
    let name: String
    let resident: UInt64
    let own: Bool

    init?(pid: pid_t) {
        var info = MPProcess()
        guard mp_process(pid, &info) else { return nil }
        identity = ProcessIdentity(pid: pid, seconds: info.start_sec, microseconds: info.start_usec)
        name = withUnsafeBytes(of: info.name) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        resident = info.resident
        own = info.uid == getuid()
    }
}

private struct GPUCounters {
    struct Client: Hashable { let pid: pid_t; let entry: UInt64 }
    let clients: [Client: UInt64]

    static func capture() -> Self? {
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"),
                                           &accelerators) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(accelerators) }

        // AGX user clients are unregistered. Walk the accelerator's attached clients.
        var clients: [Client: UInt64] = [:]
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(children) }
            while case let entry = IOIteratorNext(children), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard let counter = read(entry) else { continue }
                clients[counter.0] = counter.1
            }
        }
        return clients.isEmpty ? nil : Self(clients: clients)
    }

    private static func read(_ entry: io_registry_entry_t) -> (Client, UInt64)? {
        guard let creator = IORegistryEntryCreateCFProperty(
            entry, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String,
            creator.hasPrefix("pid "),
            let pid = creator.dropFirst(4).split(separator: ",").first.flatMap({ pid_t($0) }),
            let usage = IORegistryEntryCreateCFProperty(
                entry, "AppUsage" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [[String: Any]] else { return nil }
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS else { return nil }
        let total = usage.reduce(0) { sum, item in
            sum + ((item["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0)
        }
        return (Client(pid: pid, entry: id), total)
    }

    func shares(since baseline: Self?) -> [pid_t: Double]? {
        guard let baseline else { return nil }
        var deltas: [pid_t: Double] = [:]
        for (client, now) in clients {
            let before = baseline.clients[client] ?? 0
            guard now >= before else { continue }
            deltas[client.pid, default: 0] += Double(now - before)
        }
        let total = deltas.values.reduce(0, +)
        return total > 0 ? deltas.mapValues { 100 * $0 / total } : [:]
    }
}

struct ModelRow: Sendable {
    let model: String
    let process: String
    let runtime: ModelRuntime
    let pid: pid_t
    let resident: UInt64
    let gpuShare: Double?
    let start: Date
}

actor ModelScanner {
    private struct CachedArguments {
        let model: String?
        let runtime: ModelRuntime
        let relevant: Bool
        let blob: String?
        let ollamaRunner: Bool
        let mlxPort: UInt16?
    }

    private let endpoints = ModelEndpoints()
    private var loadedOllama: Set<String> = []
    private var advertisedMLX: [ProcessIdentity: Set<String>] = [:]
    private var arguments: [ProcessIdentity: CachedArguments] = [:]
    private var inspected: [ProcessIdentity: (models: [String], libraries: Bool)] = [:]
    private var lastFiles: TimeInterval?
    private var blobs: [String: String] = [:]
    private let ollamaRoot: URL
    private let homePath: String

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        homePath = home.path
        let customPath = ProcessInfo.processInfo.environment["OLLAMA_MODELS"]
        ollamaRoot = customPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".ollama/models", isDirectory: true)
    }

    // The controller keeps one background scan in flight, including the bounded loopback requests.
    func scan(files: Bool, every interval: TimeInterval, gpuShares: [pid_t: Double]?,
              configuration: Configuration) async -> [ModelRow] {
        let now = ProcessInfo.processInfo.systemUptime
        let refreshFiles = files || (lastFiles.map { now - $0 >= interval } ?? true)
        let pids = Set(allPIDs(ownOnly: true)).union(gpuShares.map { Array($0.keys) } ?? [])
        let processes = pids.compactMap(ProcessDetails.init)
        let active = Set(processes.map(\.identity))
        let commands = processes.map { process in
            let argv = arguments[process.identity] ?? readArguments(process)
            arguments[process.identity] = argv
            return (process, argv)
        }

        if refreshFiles {
            lastFiles = now
            let hasOllama = configuration.watchOllama && processes.contains { $0.name.localizedCaseInsensitiveContains("ollama") }
            loadedOllama = hasOllama ? await endpoints.ollamaModels() : []
            blobs = hasOllama ? ModelNames.ollamaModels(in: ollamaRoot, preferred: loadedOllama) : [:]
        }
        let runnerCount = commands.filter { $0.1.ollamaRunner }.count
        let singleOllama = loadedOllama.count == 1 && runnerCount == 1 ? loadedOllama.first : nil

        var rows: [ModelRow] = []
        for (process, argv) in commands {
            let identity = process.identity
            let pid = identity.pid
            guard configuration.watches(argv.runtime) else { continue }
            let gpuShare = gpuShares.map { $0[pid, default: 0] }
            let manifest = argv.blob.flatMap { ModelNames.ollamaModel(from: $0, blobs: blobs) }
            let argumentModel = (argv.ollamaRunner ? singleOllama : nil) ?? argv.model ?? manifest

            if argumentModel == nil, process.own, argv.relevant || (gpuShare ?? 0) > 0,
               refreshFiles || inspected[identity] == nil {
                inspected[identity] = inspectFiles(pid)
            }
            let paths = inspected[identity]
            let pathModels = paths?.models ?? []
            if argumentModel == nil, let port = argv.mlxPort, refreshFiles || advertisedMLX[identity] == nil {
                advertisedMLX[identity] = await endpoints.mlxModels(port: port)
            }
            let advertised = advertisedMLX[identity] ?? []
            let confirmed = pathModels.filter { advertised.contains($0) }
            var names = confirmed.isEmpty ? pathModels : confirmed
            if names.isEmpty, (gpuShare ?? 0) > 0, advertised.count == 1 {
                names = advertised.sorted()
            }
            let model = argumentModel ?? (names.isEmpty ? nil : names.joined(separator: ", "))
            let unknown = paths?.libraries == true && (gpuShare ?? 0) > 0
            guard let label = model ?? (unknown ? "MLX process, model unknown" : nil) else { continue }
            let display = label.replacingOccurrences(of: homePath + "/", with: "~/")
                .components(separatedBy: .newlines).joined(separator: " ")
            let runtime = argv.runtime == .other
                ? ModelRuntime.detect(process: process.name, arguments: [], model: label) : argv.runtime
            guard configuration.watches(runtime) else { continue }
            rows.append(ModelRow(model: display, process: process.name, runtime: runtime, pid: pid, resident: process.resident,
                                 gpuShare: gpuShare, start: identity.start))
        }
        arguments = arguments.filter { active.contains($0.key) }
        inspected = inspected.filter { active.contains($0.key) }
        advertisedMLX = advertisedMLX.filter { active.contains($0.key) }
        return rows.sorted { ($0.model.localizedLowercase, $0.pid) < ($1.model.localizedLowercase, $1.pid) }
    }

    private func readArguments(_ process: ProcessDetails) -> CachedArguments {
        let strings = Strings()
        if process.own {
            mp_arguments(process.identity.pid, collectString, Unmanaged.passUnretained(strings).toOpaque())
        }
        let arguments = strings.values
        let runtime = ["python", "mlx", "whisper", "ollama", "llama"]
        let relevant = runtime.contains { process.name.localizedCaseInsensitiveContains($0) }
        let blob = arguments.first { $0.contains("/blobs/sha256-") }
        return CachedArguments(model: ModelNames.fromArguments(arguments, process: process.name),
                               runtime: ModelRuntime.detect(process: process.name, arguments: arguments),
                               relevant: relevant, blob: blob,
                               ollamaRunner: process.name.localizedCaseInsensitiveContains("ollama") &&
                                   (arguments.contains("runner") || blob != nil),
                               mlxPort: ModelEndpoints.mlxPort(in: arguments))
    }

    private func inspectFiles(_ pid: pid_t) -> (models: [String], libraries: Bool) {
        let strings = Strings()
        mp_file_paths(pid, collectString, Unmanaged.passUnretained(strings).toOpaque())
        var models: Set<String> = []
        var libraries = false
        for path in Set(strings.values) {
            if let model = ModelNames.fromPath(path) ?? ModelNames.ollamaModel(from: path, blobs: blobs) {
                models.insert(model)
            }
            let lower = path.lowercased()
            if lower.contains("/mlx/") || lower.contains("libmlx") || lower.contains("/metal.framework/") {
                libraries = true
            }
        }
        return (models.sorted(), libraries)
    }
}

struct ActivitySnapshot {
    private struct Counter {
        let process: ProcessDetails
        let usage: MPUsage?
    }

    // Darwin's rusage CPU totals are Mach ticks on Apple Silicon.
    private static let nanosecondsPerTick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom)
    }()

    private let time = ProcessInfo.processInfo.systemUptime
    private let gpu = GPUCounters.capture()
    private let counters: [pid_t: Counter]

    init() {
        var results: [pid_t: Counter] = [:]
        for pid in allPIDs(ownOnly: false) {
            guard let process = ProcessDetails(pid: pid) else { continue }
            var usage = MPUsage()
            let available = mp_usage(pid, process.own, &usage)
            results[pid] = Counter(process: process, usage: available ? usage : nil)
        }
        counters = results
    }

    func gpuShares(since start: Self) -> [pid_t: Double]? {
        gpu?.shares(since: start.gpu)
    }

    func leaders(since start: Self) -> ProcessLeaders {
        let duration = max(0.001, time - start.time)
        var cpu: [ProcessActivity] = []
        var energy: [ProcessActivity] = []
        var unknownEnergy = 0
        let gpuRows = (gpu?.shares(since: start.gpu) ?? [:]).map { pid, value in
            ProcessActivity(pid: pid, name: counters[pid]?.process.name ?? "Process", value: value)
        }
        for (pid, result) in counters {
            guard let before = start.counters[pid], before.process.identity == result.process.identity,
                  let first = before.usage, let last = result.usage,
                  first.start_abstime == last.start_abstime else {
                unknownEnergy += 1
                continue
            }
            if last.cpu_ticks >= first.cpu_ticks {
                let cpuNS = Double(last.cpu_ticks - first.cpu_ticks) * Self.nanosecondsPerTick
                cpu.append(ProcessActivity(pid: pid, name: result.process.name, value: cpuNS / (duration * 10_000_000)))
            }
            if first.has_energy, last.has_energy, last.energy_nj >= first.energy_nj {
                energy.append(ProcessActivity(pid: pid, name: result.process.name,
                                              value: Double(last.energy_nj - first.energy_nj) / (duration * 1e9)))
            } else {
                unknownEnergy += 1
            }
        }

        func top(_ rows: [ProcessActivity]) -> [ProcessActivity] {
            Array(rows.filter { $0.value > 0 }.sorted {
                $0.value == $1.value ? $0.pid < $1.pid : $0.value > $1.value
            }.prefix(5))
        }
        return ProcessLeaders(windowSeconds: duration, cpu: top(cpu), gpu: top(gpuRows),
                              energy: top(energy), energyUnavailable: unknownEnergy)
    }
}
