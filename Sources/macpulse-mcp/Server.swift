import Dispatch
import Foundation
import MacPulseCore
import MCP

@main
struct MacPulseServer {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.isEmpty || (args.count == 2 && args[0] == "--data-directory" && !args[1].isEmpty) else {
            FileHandle.standardError.write(Data("Usage: macpulse-mcp [--data-directory PATH]\n".utf8))
            exit(64)
        }
        let directory = args.last.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? MacPulseData.directory
        let tools = AgentTools(directory: directory)
        let server = Server(name: "macpulse", version: "1.0.0", capabilities: .init(tools: .init()))
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: AgentTools.definitions) }
        await server.withMethodHandler(CallTool.self) { call in await tools.call(call) }
        do {
            try await server.start(transport: StdioTransport()) { info, _ in
                await tools.setClient(info.name)
            }
            await server.waitUntilCompleted()
        } catch {
            FileHandle.standardError.write(Data("MacPulse MCP: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

actor AgentTools {
    let directory: URL
    let slots: SlotStore
    private let offloadProbe: OffloadProbe
    private var client = "Agent"

    init(directory: URL, offloadProbe: OffloadProbe = OffloadProbe()) {
        self.directory = directory
        slots = SlotStore(directory: directory)
        self.offloadProbe = offloadProbe
    }

    func setClient(_ name: String) {
        let clean = name.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        client = clean.isEmpty ? "Agent" : String(clean.prefix(80))
    }

    static let definitions: [Tool] = [
        tool("mac_status", "Read hardware sensors, free disk space, freshness, detected models, heat event state, slot holders, Fleet peers, and any configured offload target."),
        tool("check_offload", "Read ranked Fleet peer summaries and check any configured SSH offload target and why the Mac currently counts as loaded."),
        tool("why_hot", "Explain the heat event nearest a local time, or the latest recorded event.", properties: [
            "time": ["type": "string", "description": "Local YYYY-MM-DD HH:mm[:ss], HH:mm[:ss] today, or ISO 8601 with an offset."]
        ]),
        tool("claim_slot", "Try to reserve one workload slot. Returns a hold ID or the holder and time left, plus any applicable offload hint.",
             properties: [
                "kind": ["type": "string", "enum": .array(SlotKind.allCases.map { .string($0.rawValue) })],
                "reason": ["type": "string", "minLength": 1, "maxLength": 240],
                "minutes": ["type": "integer", "minimum": 1, "default": 60],
                "pid": ["type": "integer", "minimum": 1, "maximum": .int(Int(Int32.max)),
                        "description": "Optional live process. Its exit makes the slot available."],
                "agent": ["type": "string", "minLength": 1, "maxLength": 80,
                          "description": "Display name. Defaults to the MCP client name."]
             ], required: ["kind", "reason"]),
        tool("release_slot", "Release a slot using its hold ID.", properties: [
            "hold_id": ["type": "string"]
        ], required: ["hold_id"]),
        tool("slot_status", "List current holders, reasons, and seconds remaining."),
        tool("reclaimable_space", "Read aggregate estimates from MacPulse Clean's last on-screen scan.",
             properties: [
                "category": ["type": "string", "enum": .array(CleanCategory.allCases.map { .string($0.rawValue) })],
                "max_age_seconds": ["type": "integer", "minimum": 30, "maximum": 86_400, "default": 1800]
             ], annotations: .init(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)),
        Tool(name: "clean_review", description: "Read aggregate observations already published by the MacPulse Clean app.",
             inputSchema: ["type": "object", "properties": [
                "area": ["type": "string", "enum": .array([.string("storage")] + CleanPhase2Summary.Area.allCases.map { .string($0.rawValue) })],
                "max_age_seconds": ["type": "integer", "minimum": 30, "maximum": 86400, "default": 1800]
             ], "required": ["area"], "additionalProperties": false],
             annotations: .init(readOnlyHint: true, idempotentHint: true, openWorldHint: false))
    ]

    private static func tool(_ name: String, _ description: String, properties: [String: Value] = [:],
                             required: [Value] = [], annotations: Tool.Annotations = nil) -> Tool {
        Tool(name: name, description: description, inputSchema: [
            "type": "object", "properties": .object(properties), "required": .array(required),
            "additionalProperties": false
        ], annotations: annotations)
    }

    func call(_ request: CallTool.Parameters) async -> CallTool.Result {
        do {
            let args = request.arguments ?? [:]
            let output: Value
            switch request.name {
            case "clean_review": output = try cleanReview(args)
            case "mac_status": output = try await macStatus()
            case "check_offload": output = try await checkOffload()
            case "why_hot": output = try whyHot(args)
            case "claim_slot": output = try await claim(args)
            case "release_slot":
                guard let id = args["hold_id"]?.stringValue, id.hasPrefix("hold:") else {
                    throw ToolError("Supply the hold ID returned by claim_slot.")
                }
                let released = try slots.release(id)
                output = ["status": released ? "released" : "not_found", "hold_id": .string(id)]
            case "slot_status": output = ["holders": .array(try slots.status().map { holder($0) })]
            case "reclaimable_space": output = try reclaimableSpace(args)
            default: throw ToolError("Unknown tool.")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let text = String(decoding: try encoder.encode(output), as: UTF8.self)
            return .init(content: [.text(text: text, annotations: nil, _meta: nil)],
                         structuredContent: Optional.some(output), isError: false)
        } catch {
            return .init(content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)], isError: true)
        }
    }

    private func reclaimableSpace(_ args: [String: Value]) throws -> Value {
        guard Set(args.keys).isSubset(of: ["category", "max_age_seconds"]) else {
            throw ToolError("Use only category and max_age_seconds.")
        }
        let category: CleanCategory?
        if let requested = args["category"] {
            guard case .string(let name) = requested, let known = CleanCategory(rawValue: name) else {
                throw ToolError("Choose a category from the tool's category list.")
            }
            category = known
        } else { category = nil }
        let maxAge: Int
        if let requested = args["max_age_seconds"] {
            guard case .int(let seconds) = requested, CleanSummary.ageRange.contains(seconds) else {
                throw ToolError("Enter an integer from 30 to 86400 for max_age_seconds.")
            }
            maxAge = seconds
        } else { maxAge = CleanSummary.defaultAge }
        let result = CleanSummary.read(in: directory, maxAge: maxAge)
        let summary = result.snapshot
        let categories = summary?.categories.filter { category == nil || $0.category == category }
        return [
            "schema_version": .int(CleanSummary.version),
            "status": .string(result.status.rawValue),
            "scanned_at": summary.map { iso($0.scannedAt) } ?? .null,
            "age_seconds": result.age.map(Value.int) ?? .null,
            "coverage": try summary.map { try Value($0.coverage) } ?? .null,
            "free_bytes": summary?.freeBytes.map { .int(Int($0)) } ?? .null,
            "allocated_candidate_bytes_upper_bound": categories.map { rows in
                .int(rows.reduce(0) { total, row in
                    let (sum, overflow) = total.addingReportingOverflow(Int(row.allocatedCandidateBytesUpperBound))
                    return overflow ? Int.max : sum
                })
            } ?? .null,
            "categories": try categories.map { try Value($0) } ?? .null,
            "message": summary == nil ? "Open MacPulse Clean and run a scan to publish estimates." : .null
        ]
    }

    private func cleanReview(_ args: [String: Value]) throws -> Value {
        guard Set(args.keys).isSubset(of: ["area", "max_age_seconds"]), let name = args["area"]?.stringValue else {
            throw ToolError("Supply a supported review area and optional max_age_seconds.")
        }
        if name == "storage" {
            var storageArgs = args
            storageArgs.removeValue(forKey: "area")
            var fields = try reclaimableSpace(storageArgs).objectValue ?? [:]
            fields["area"] = .string(name)
            return .object(fields)
        }
        guard let area = CleanPhase2Summary.Area(rawValue: name) else {
            throw ToolError("Supply a supported review area and optional max_age_seconds.")
        }
        let maxAge: Int
        if let supplied = args["max_age_seconds"] {
            guard case .int(let integer) = supplied, (30...86_400).contains(integer) else {
                throw ToolError("max_age_seconds must be an integer from 30 through 86400.")
            }
            maxAge = integer
        } else {
            maxAge = 1_800
        }
        let result = CleanPhase2Summary.read(area, in: directory, maxAge: maxAge)
        let observation = result.observation
        return [
            "schema_version": .int(CleanPhase2Summary.schemaVersion), "area": .string(area.rawValue),
            "status": .string(result.status.rawValue), "age_seconds": result.ageSeconds.map(Value.int) ?? .null,
            "observed_at": observation.map { iso($0.observedAt) } ?? .null,
            "coverage": observation.map { .string($0.coverage.rawValue) } ?? .null,
            "reviewed_count": observation.map { .int($0.reviewedCount) } ?? .null,
            "flagged_count": observation?.flaggedCount.map(Value.int) ?? .null,
            "pressure_level": observation?.pressureLevel.map(Value.int) ?? .null,
            "guidance": observation == nil ? "Open the relevant review in MacPulse Clean." : .null
        ]
    }

    private func claim(_ args: [String: Value]) async throws -> Value {
        guard let kind = args["kind"]?.stringValue.flatMap(SlotKind.init(rawValue:)),
              let reason = args["reason"]?.stringValue else {
            throw ToolError("Supply kind (gpu_model or heavy_build) and a reason.")
        }
        let minutes = args["minutes"]?.intValue ?? SlotStore.defaultMinutes
        let pid = args["pid"]?.intValue.flatMap(Int32.init(exactly:))
        let agent = args["agent"]?.stringValue ?? client
        guard args["minutes"] == nil || args["minutes"]?.intValue != nil else { throw ToolError("Minutes must be a positive integer.") }
        guard args["pid"] == nil || (pid ?? 0) > 0 else { throw ToolError("PID must be a positive process ID.") }
        guard args["agent"] == nil || args["agent"]?.stringValue != nil else { throw ToolError("Agent must be a name.") }
        let config = try loadConfiguration()
        let deadline = OffloadProbe.deadline()
        var result: [String: Value]
        let slotBusy: Bool
        switch try slots.claim(kind: kind, reason: reason, agent: agent, minutes: minutes,
                             cap: config.slotMaxMinutes, pid: pid) {
        case .held(let hold):
            result = ["status": "held", "hold": holder(hold, includeID: true)]
            slotBusy = config.offload != nil && (try? slots.status().contains { $0.id != hold.id }) == true
        case .busy(let hold):
            result = ["status": "busy", "holder": holder(hold),
                      "message": .string("\(kind.rawValue) is held by \(hold.agent) for \(hold.reason), with \(hold.secondsRemaining(at: .now)) seconds left.")]
            slotBusy = true
        }
        guard let target = config.offload else { return .object(result) }

        let earlyCheck = slotBusy ? Task { await offloadProbe.check(target, deadline: deadline) } : nil
        let readings = await Task.detached { [directory] in
            try? LocalReadings.read(in: directory, deadline: deadline)
        }.value
        let reasons = LocalReadings.loadedReasons(readings, config: config, slotBusy: slotBusy)
        if !reasons.isEmpty {
            let check: OffloadProbe.Check
            if let earlyCheck { check = await earlyCheck.value }
            else { check = await offloadProbe.check(target, deadline: deadline) }
            result["offload"] = offloadSummary(target, check: check, reasons: reasons)
        }
        return .object(result)
    }

    private func holder(_ hold: SlotHold, includeID: Bool = false, at time: Date = .now) -> Value {
        var result: [String: Value] = [
            "kind": .string(hold.kind.rawValue), "agent": .string(hold.agent), "reason": .string(hold.reason),
            "seconds_remaining": .int(hold.secondsRemaining(at: time)),
            "claimed_at": iso(hold.claimedAt), "expires_at": iso(hold.expiresAt)
        ]
        if includeID { result["hold_id"] = .string(hold.id) }
        if let pid = hold.pid { result["pid"] = .int(Int(pid)) }
        return .object(result)
    }

    private func macStatus() async throws -> Value {
        let local = try LocalReadings.read(in: directory)
        let state = local.state
        let sample = local.sample
        let now = Date()
        let reading = sample?.reading
        let hottest = [reading?.temp.cpuTempAvg, reading?.temp.gpuTempAvg].compactMap { $0 }.max()
        let holds = try slots.status()
        var result: [String: Value] = [
            "source": local.running ? "app" : "macmon_one_sample",
            "sample_time": sample.map { iso($0.time) } ?? .null,
            "sample_age_seconds": sample.map { .double(max(0, now.timeIntervalSince($0.time))) } ?? .null,
            "fresh": .bool(state?.isFresh(at: now) ?? (!local.running && sample?.reading != nil)),
            "message": local.message.map(Value.string) ?? .null,
            "hottest_c": numeric(hottest), "hottest_f": numeric(hottest.map(TemperatureUnit.fahrenheit.value)),
            "power_w": numeric(reading?.systemPower),
            "cpu_load_percent": numeric(reading?.cpuUsagePct.map { $0 * 100 }),
            "gpu_load_percent": numeric(reading?.gpuLoad.map { $0 * 100 }),
            "fans": try reading.map { try Value($0.fans) } ?? .null,
            "memory": try reading.map { try Value($0.memory) } ?? .null,
            "thermal_state": .string(String(describing: sample?.thermal ?? LocalReadings.thermal)),
            "heat_event_ongoing": state.map { .bool($0.heatEventOngoing) } ?? .null,
            "models": try state.map { try Value($0.models) } ?? .null,
            "fleet": try Value(state?.fleet?.ranked(at: now) ?? []),
            "holders": .array(holds.map { holder($0) })
        ]
        let config = try? loadConfiguration()
        if let disk = DiskSpace.read() {
            let threshold = config?.diskFreeAlertGB ?? Configuration().diskFreeAlertGB
            result["disk"] = .object([
                "free_bytes": .int(Int(disk.freeBytes)), "total_bytes": .int(Int(disk.totalBytes)),
                "free_gb": .double((disk.freeGB * 10).rounded() / 10), "low_threshold_gb": .double(threshold),
                "low": .bool(disk.isLow(thresholdGB: threshold))
            ])
        }
        if let config, let target = config.offload {
            let reasons = LocalReadings.loadedReasons(local, config: config, slotBusy: !holds.isEmpty, at: now)
            let check = await offloadProbe.check(target)
            result["offload"] = offloadSummary(target, check: check, reasons: reasons)
        }
        return .object(result)
    }

    private func checkOffload() async throws -> Value {
        let config = try loadConfiguration()
        guard let target = config.offload else {
            let state = try? LocalReadings.publishedState(in: directory)
            return ["status": "not_configured", "fleet": try Value(state?.fleet?.ranked() ?? [])]
        }
        async let check = offloadProbe.check(target)
        let local = try? LocalReadings.read(in: directory)
        let reasons = LocalReadings.loadedReasons(local, config: config, slotBusy: (try? slots.status().isEmpty) == false)
        return ["offload": offloadSummary(target, check: await check, reasons: reasons),
                "fleet": try Value(local?.state?.fleet?.ranked() ?? [])]
    }

    private func loadConfiguration() throws -> Configuration {
        try Configuration.load(from: directory.appendingPathComponent("config.json"), createIfMissing: false)
    }

    private func offloadSummary(_ target: OffloadTarget, check: OffloadProbe.Check, reasons: [String]) -> Value {
        var instruction = "Offload portable jobs only (audio or ML Python, Node, ffmpeg, and similar). Never offload Apple-toolchain builds (Xcode, Swift, simulators) or data that must stay on this Mac. Copy inputs with ssh/scp, run on the target, copy outputs back, and report where they landed. Release any local hold if you move the job."
        if target.shell == .pwsh { instruction += " Ship a .ps1 file instead of quoting PowerShell inline." }
        var result: [String: Value] = [
            "name": .string(target.name), "host": .string(target.sshHost), "shell": .string(target.shell.rawValue),
            "reachable": .bool(check.reachable), "checked_at": iso(check.checkedAt),
            "loaded_reasons": .array(reasons.map(Value.string)), "instruction": .string(instruction),
            "remote_load": check.remoteLoad.map {
                .object(["cpuPercent": .double($0.cpuPercent), "memFreeGB": .double($0.memFreeGB)])
            } ?? .null
        ]
        if let reason = check.failureReason { result["failure_reason"] = .string(reason) }
        if let kinds = target.portableKinds { result["portable_kinds"] = .string(kinds) }
        if let notes = target.notes { result["notes"] = .string(notes) }
        return .object(result)
    }

    private func whyHot(_ args: [String: Value]) throws -> Value {
        let time = args["time"]?.stringValue.flatMap { HeatEventLookup.parse($0) }
        guard args["time"] == nil || time != nil else {
            throw ToolError("Use a local date and time (YYYY-MM-DD HH:mm), HH:mm today, or ISO 8601 with an offset.")
        }
        let log = HeatLog(url: directory.appendingPathComponent("heatlog.jsonl"), limit: 2_000_000)
        guard let event = HeatEventLookup.nearest(in: try log.recent(.max), to: time) else {
            return ["status": "no_events", "message": "No heat events have been recorded."]
        }
        let processes = event.topProcesses
        func ranked(_ rows: [ProcessActivity]) -> Value {
            .array(rows.map { ["name": .string(event.modelNames?[$0.pid] ?? $0.name),
                               "pid": .int(Int($0.pid)), "value": .double($0.value)] })
        }
        return [
            "status": "found", "start": iso(event.start), "end": iso(event.end), "ended": .bool(event.ended),
            "duration_seconds": .double(event.end.timeIntervalSince(event.start)),
            "peak_time": event.peakSample.map { iso($0.time) } ?? .null,
            "peak_hottest_c": numeric(event.hottest), "peak_hottest_f": numeric(event.hottest.map(TemperatureUnit.fahrenheit.value)),
            "peak_power_w": numeric(event.peak.powerW), "peak_thermal_state": .string(String(describing: event.peak.thermal)),
            "cause": .string(event.derivedCause),
            "process_sample": event.peakLeaders != nil ? "near_peak" : (event.leaders != nil ? "crossing" : .null),
            "top_processes": [
                "cpu_percent": ranked(processes?.cpu ?? []), "gpu_percent": ranked(processes?.gpu ?? []),
                "energy_w": ranked(processes?.energy ?? [])
            ],
            "agent_holds": event.agentHolds.map { rows in
                .array(rows.map { ["observed_at": iso($0.observedAt), "holder": holder($0.hold, at: $0.observedAt)] })
            } ?? .null
        ]
    }

    private func iso(_ time: Date) -> Value { .string(ISO8601DateFormatter().string(from: time)) }
    private func numeric(_ value: Double?) -> Value { value.map(Value.double) ?? .null }
}

private struct LocalReadings: Sendable {
    let running: Bool
    let state: AgentState?
    let sample: SystemSample?
    let message: String?

    static var thermal: Thermal { Thermal(ProcessInfo.processInfo.thermalState) }

    static func publishedState(in directory: URL) throws -> AgentState? {
        guard try AgentState.monitorIsRunning(in: directory) else { return nil }
        return decodeState(in: directory)
    }

    private static func decodeState(in directory: URL) -> AgentState? {
        try? JSONDecoder().decode(AgentState.self, from: Data(contentsOf: AgentState.url(in: directory)))
    }

    static func read(in directory: URL, deadline: DispatchTime? = nil) throws -> Self {
        if try AgentState.monitorIsRunning(in: directory) {
            let state = decodeState(in: directory)
            return Self(running: true, state: state, sample: state?.sample,
                        message: state == nil ? "Waiting for the monitor to publish its first sample." : nil)
        }
        do {
            return Self(running: false, state: nil, sample: try OneSample.read(deadline: deadline), message: nil)
        } catch {
            return Self(running: false, state: nil, sample: SystemSample(reading: nil, thermal: thermal),
                        message: error.localizedDescription)
        }
    }

    static func loadedReasons(_ local: Self?, config: Configuration, slotBusy: Bool, at now: Date = .now) -> [String] {
        let fresh = local?.state?.isFresh(at: now) ?? (local?.running == false)
        let sample = (fresh ? local?.sample : nil) ?? SystemSample(reading: nil, thermal: thermal)
        return OffloadLoad.reasons(config: config, sample: sample, heatEventOngoing: fresh && local?.state?.heatEventOngoing == true,
                                   slotBusy: slotBusy)
    }
}

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
