import AppKit
import MacPulseCore
import SwiftUI

enum SettingsTab: String, CaseIterable {
    case general = "General", triggers = "Heat triggers", models = "Models", history = "History"

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .triggers: return "flame"
        case .models: return "hexagon"
        case .history: return "clock"
        }
    }
}

@MainActor
final class Dashboard: ObservableObject {
    @Published var live = LiveReadings()
    @Published var fleet: FleetSnapshot?
    @Published var fleetDisk: DiskSpace?
    @Published var configuration: Configuration
    @Published var loginStatus: String?
    @Published var configurationError: String?
    @Published var settingsTab = SettingsTab.general
    @Published var replaySelection: UUID?
    @Published var history = HistoryPresentation()

    init(configuration: Configuration) { self.configuration = configuration }
}

struct HistoryPresentation {
    var events: [HeatEvent] = []
    var todayMinutes: [MinuteSummary] = []
    var replayMinutes: [MinuteSummary] = []
    var triggerMinutes: [MinuteSummary] = []
    var logBytes = 0
}

struct LiveReadings {
    var sample: SystemSample?
    var history: [SystemSample] = []
    var models: [ModelRow] = []
    var leaders: ProcessLeaders?
    var activeEvent: HeatEvent?
    var agentHolds: [SlotHold]?
    var loadAverage1m: Double?
    var status: [String] = []
    var reading: MacmonReading? { sample?.reading }
    var time: Date { sample?.time ?? .now }
}

extension MacmonReading {
    var hottest: Double? { [temp.cpuTempAvg, temp.gpuTempAvg].compactMap { $0 }.max() }
    var fanPercent: Double? {
        fans.filter { $0.maxRpm > 0 }.map { Double($0.rpm) / Double($0.maxRpm) * 100 }.max()
    }
}

extension Thermal {
    var label: String { String(describing: self).capitalized }
}

extension Array where Element == ModelRow {
    func visible(using config: Configuration) -> Self {
        filter { config.watches($0.runtime) && config.modelPreferences[$0.model]?.hidden != true }
    }

    func names(using config: Configuration) -> [Int32: String] {
        Dictionary(grouping: self, by: \.pid).mapValues { rows in
            rows.map { config.modelName($0.model) }.joined(separator: ", ")
        }
    }
}

func number(_ value: Double?, suffix: String = "", digits: Int = 0) -> String {
    value.map { $0.formatted(.number.precision(.fractionLength(digits))) + suffix } ?? "—"
}

func duration(_ seconds: TimeInterval) -> String {
    let value = Int(max(0, seconds))
    if value >= 3600 { return "\(value / 3600) h \(value / 60 % 60) min" }
    if value >= 60 { return "\(value / 60) min" }
    return "\(value) s"
}

func bytes(_ count: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory)
}

struct Tag: View {
    var label: String
    var body: some View {
        Text(label).font(PanelTheme.small.weight(.medium))
            .foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Palette.line))
    }
}

struct SectionHeading<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 5) {
            Text(title).fontWeight(.semibold)
            Spacer()
            trailing.font(PanelTheme.detail).foregroundStyle(.secondary)
        }
    }
}

struct AgentsRow: View {
    let rows: [ObservedHold]?
    let empty: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeading(title: "Agents") { EmptyView() }
            if let rows, !rows.isEmpty {
                ForEach(rows) { row in
                    let hold = row.hold
                    let label = "\(hold.agent) · \(hold.reason) · \(duration(hold.expiresAt.timeIntervalSince(row.observedAt))) left"
                    Text(label)
                        .lineLimit(1)
                        .help(label)
                }
            } else {
                Text(rows == nil ? "No slot data" : empty)
            }
        }
        .font(PanelTheme.label)
        .foregroundStyle(.secondary)
    }
}
