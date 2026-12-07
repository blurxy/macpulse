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

private actor AgentTools {
    let directory: URL
    let slots: SlotStore
    private var client = "Agent"

    init(directory: URL) {
        self.directory = directory
        slots = SlotStore(directory: directory)
    }

    func setClient(_ name: String) {
        let clean = name.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        client = clean.isEmpty ? "Agent" : String(clean.prefix(80))
    }

    static let definitions: [Tool] = [
        tool("mac_status", "Read hardware sensors, freshness, detected models, heat event state and current slot holders."),
        tool("why_hot", "Explain the heat event nearest a local time, or the latest recorded event.", properties: [
            "time": ["type": "string", "description": "Local YYYY-MM-DD HH:mm[:ss], HH:mm[:ss] today, or ISO 8601 with an offset."]
        ]),
        tool("claim_slot", "Try to reserve one workload slot immediately. Returns a hold ID or the holder and time left.",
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
        tool("slot_status", "List current holders, reasons, and seconds remaining.")
    ]

    private static func tool(_ name: String, _ description: String, properties: [String: Value] = [:],
                             required: [Value] = []) -> Tool {
        Tool(name: name, description: description, inputSchema: [
            "type": "object", "properties": .object(properties), "required": .array(required),
            "additionalProperties": false
        ])
    }

    func call(_ request: CallTool.Parameters) -> CallTool.Result {
        do {
            let args = request.arguments ?? [:]
            let output: Value
            switch request.name {
            case "mac_status": output = try macStatus()
            case "why_hot": output = try whyHot(args)
            case "claim_slot": output = try claim(args)
            case "release_slot":
                guard let id = args["hold_id"]?.stringValue, id.hasPrefix("hold:") else {
                    throw ToolError("Supply the hold ID returned by claim_slot.")
                }
                let released = try slots.release(id)
                output = ["status": released ? "released" : "not_found", "hold_id": .string(id)]
            case "slot_status": output = ["holders": .array(try slots.status().map { holder($0) })]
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

    private func claim(_ args: [String: Value]) throws -> Value {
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
        let config = try Configuration.load(from: directory.appendingPathComponent("config.json"), createIfMissing: false)
        switch try slots.claim(kind: kind, reason: reason, agent: agent, minutes: minutes,
                             cap: config.slotMaxMinutes, pid: pid) {
        case .held(let hold): return ["status": "held", "hold": holder(hold, includeID: true)]
        case .busy(let hold):
            return ["status": "busy", "holder": holder(hold),
                    "message": .string("\(kind.rawValue) is held by \(hold.agent) for \(hold.reason), with \(hold.secondsRemaining(at: .now)) seconds left.")]
        }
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

    private func macStatus() throws -> Value {
        let running = try AgentState.monitorIsRunning(in: directory)
        let state: AgentState?
        let sample: SystemSample?
        var message: String?
        if running {
            state = try? JSONDecoder().decode(AgentState.self, from: Data(contentsOf: AgentState.url(in: directory)))
            sample = state?.sample
            if state == nil { message = "Waiting for the monitor to publish its first sample." }
        } else {
            state = nil
            do { sample = try OneSample.read() }
            catch {
                sample = SystemSample(reading: nil, thermal: Thermal(ProcessInfo.processInfo.thermalState))
                message = error.localizedDescription
            }
        }
        let now = Date()
        let reading = sample?.reading
        let hottest = [reading?.temp.cpuTempAvg, reading?.temp.gpuTempAvg].compactMap { $0 }.max()
        return [
            "source": running ? "app" : "macmon_one_sample",
            "sample_time": sample.map { iso($0.time) } ?? .null,
            "sample_age_seconds": sample.map { .double(max(0, now.timeIntervalSince($0.time))) } ?? .null,
            "fresh": .bool(state?.isFresh(at: now) ?? (!running && sample?.reading != nil)),
            "message": message.map(Value.string) ?? .null,
            "hottest_c": numeric(hottest), "hottest_f": numeric(hottest.map(TemperatureUnit.fahrenheit.value)),
            "power_w": numeric(reading?.systemPower),
            "cpu_load_percent": numeric(reading?.cpuUsagePct.map { $0 * 100 }),
            "gpu_load_percent": numeric(reading?.gpuLoad.map { $0 * 100 }),
            "fans": try reading.map { try Value($0.fans) } ?? .null,
            "memory": try reading.map { try Value($0.memory) } ?? .null,
            "thermal_state": .string(String(describing: sample?.thermal ?? Thermal(ProcessInfo.processInfo.thermalState))),
            "heat_event_ongoing": state.map { .bool($0.heatEventOngoing) } ?? .null,
            "models": try state.map { try Value($0.models) } ?? .null,
            "holders": .array(try slots.status().map { holder($0) })
        ]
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

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
