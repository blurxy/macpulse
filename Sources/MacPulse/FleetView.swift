import MacPulseCore
import SwiftUI

struct FleetView: View {
    let local: FleetPeerStatus
    let peers: [FleetPeerStatus]
    let temperatureUnit: TemperatureUnit
    let hotAt: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let summaries = ([local] + peers).compactMap(\.summary)
        let scale = max(1, summaries.map(resourceValue).max() ?? 0)

        VStack(alignment: .leading, spacing: PanelTheme.gap) {
            VStack(alignment: .leading, spacing: 3) {
                Text(peers.isEmpty ? "1 machine" : "\(peers.count + 1) machines")
                    .font(PanelTheme.metric).accessibilityAddTraits(.isHeader)
                Text("Tailnet · read-only · coarse numbers only")
                    .foregroundStyle(.secondary)
                if peers.isEmpty {
                    Text("No peers configured. Add them in the fleet config to compare machines.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 3)

            machine(local, isLocal: true)
            ForEach(peers) { machine($0) }

            SectionHeading(title: "Room for the next job") { EmptyView() }
                .padding(.top, PanelTheme.gap)
                .accessibilityAddTraits(.isHeader)
            if let summary = local.summary { resourceRow(local.name, summary: summary, scale: scale) }
            ForEach(peers) { peer in
                if let summary = peer.summary { resourceRow(peer.name, summary: summary, scale: scale) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func machine(_ status: FleetPeerStatus, isLocal: Bool = false) -> some View {
        let tint = Palette.temperature(status.summary?.cpuTemp, hotAt: hotAt, dark: scheme == .dark)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(status.name).fontWeight(.semibold)
                Spacer()
                Text(temperatureLabel(status, isLocal: isLocal))
                    .font(PanelTheme.labelStrong).foregroundStyle(tint)
            }
            if let summary = status.summary {
                VStack(alignment: .leading, spacing: 3) {
                    Text(metrics(summary))
                    if let gpu = summary.gpuTemp {
                        Text("\(isLocal ? "GPU" : "dGPU") \(temperatureUnit.display(gpu))")
                    }
                    let categories = categoryLabels(summary.categories)
                    if !categories.isEmpty { Text(categories.joined(separator: " · ")) }
                }
                .font(PanelTheme.label).foregroundStyle(.secondary)
            }
        }
        .padding(PanelTheme.padding)
        .modifier(PanelCard())
        .accessibilityElement(children: .combine)
    }

    private func temperatureLabel(_ status: FleetPeerStatus, isLocal: Bool) -> String {
        guard let summary = status.summary else {
            return isLocal ? "Waiting for a fresh sample" : "Not reachable"
        }
        return summary.cpuTemp.map { temperatureUnit.display($0) } ?? "Temperature unknown"
    }

    private func metrics(_ summary: FleetSummary) -> String {
        let slots = summary.slotCount == 1 ? "1 slot" : "\(summary.slotCount) slots"
        let cpu = summary.load1m.map { "1 min load \(number($0, digits: 2))" }
            ?? summary.cpuBusy.map { "CPU busy \(number($0, suffix: "%"))" }
            ?? "1 min load —"
        return "\(slots) · disk \(number(summary.diskPercent, suffix: "%")) · \(cpu)"
    }

    private func categoryLabels(_ counts: FleetSummary.Categories) -> [String] {
        var labels: [String] = []
        if counts.gpuModel > 0 { labels.append(counts.gpuModel == 1 ? "1 GPU model" : "\(counts.gpuModel) GPU models") }
        if counts.heavyBuild > 0 { labels.append(counts.heavyBuild == 1 ? "1 heavy build" : "\(counts.heavyBuild) heavy builds") }
        return labels
    }

    private func resourceValue(_ summary: FleetSummary) -> Double {
        summary.freeVRAM ?? summary.freeRAM ?? 0
    }

    private func resourceRow(_ name: String, summary: FleetSummary, scale: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: PanelTheme.gap) {
                Text(name).lineLimit(1).help(name)
                Spacer(minLength: 0)
                Text("RAM \(free(summary.freeRAM)) · VRAM \(free(summary.freeVRAM))")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            GeometryReader { geometry in
                Capsule().fill(Palette.track)
                    .overlay(alignment: .leading) {
                        Capsule().fill(summary.freeVRAM == nil ? Palette.share(1) : Palette.accent)
                            .frame(width: geometry.size.width * resourceValue(summary) / scale)
                    }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .font(PanelTheme.label)
        .accessibilityElement(children: .combine)
    }

    private func free(_ value: Double?) -> String {
        value.map { number($0, suffix: " GiB free", digits: 1) } ?? "—"
    }
}
