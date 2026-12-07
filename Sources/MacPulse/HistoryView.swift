import MacPulseCore
import SwiftUI

struct HistoryView: View {
    @ObservedObject var dashboard: Dashboard
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Heat log").font(.title2.weight(.semibold))
            if dashboard.history.events.isEmpty {
                ContentUnavailableView("No heat events recorded", systemImage: "clock")
            } else {
                List(dashboard.history.events, id: \.id) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(event.start.formatted(date: .abbreviated, time: .shortened)).fontWeight(.semibold)
                        Text("\(dashboard.configuration.temperatureUnit.display([event.peak.cpuC, event.peak.gpuC].compactMap { $0 }.max())) · \(number(event.peak.powerW, suffix: " W"))")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(16).frame(minWidth: 460, minHeight: 300)
    }
}
