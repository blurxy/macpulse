import MacPulseCore
import SwiftUI

struct LivePanel: View {
    @ObservedObject var dashboard: Dashboard
    var openHistory: (UUID?) -> Void
    var openSettings: () -> Void
    var openClean: () -> Void
    var quit: () -> Void
    var resized: (CGFloat) -> Void
    @Environment(\.colorScheme) private var scheme

    private var live: LiveReadings { dashboard.live }
    private var config: Configuration { dashboard.configuration }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    hero
                    section { split }
                    section { rings }
                    section { modelList }
                    section {
                        let time = Date()
                        AgentsRow(rows: live.agentHolds?.map { ObservedHold(hold: $0, observedAt: time) },
                                  empty: "No slots held")
                    }
                    section { today }
                    if !live.status.isEmpty {
                        section {
                            ForEach(live.status, id: \.self) { status in
                                if status.hasPrefix("Disk space low:") {
                                    HStack {
                                        Label(status, systemImage: "internaldrive")
                                        Spacer()
                                        Button("Free space", action: openClean).buttonStyle(.link)
                                    }.foregroundStyle(.secondary)
                                } else {
                                    Text(status).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: PanelHeight.self, value: [.content: geometry.size.height])
                    }
                }
            }
            .defaultScrollAnchor(.top)

            HStack {
                Button { openHistory(nil) } label: { Label("Heat log", systemImage: "list.bullet") }
                Spacer()
                Button(action: openClean) { Label("Clean", systemImage: "sparkle") }
                Spacer()
                Button(action: openSettings) { Label("Settings…", systemImage: "gearshape") }
                Spacer()
                Button(action: quit) { Label("Quit", systemImage: "power") }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .padding(.horizontal, 15).padding(.vertical, 11)
            .overlay(alignment: .top) { Divider() }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: PanelHeight.self, value: [.footer: geometry.size.height])
                }
            }
        }
        .onPreferenceChange(PanelHeight.self) { sizes in
            guard let content = sizes[.content], let footer = sizes[.footer] else { return }
            resized(content + footer)
        }
        .font(.system(size: 12)).monospacedDigit()
        .frame(width: 380)
        .background(.regularMaterial)
    }

    private var hero: some View {
        let hot = live.activeEvent != nil
        let thermal = live.sample?.thermal
        let reading = live.reading
        let chip = hot ? Color.red : Color.green
        let cpu = reading?.temp.cpuTempAvg
        let gpu = reading?.temp.gpuTempAvg
        let sensor = (gpu ?? -.infinity) > (cpu ?? -.infinity) ? "GPU" : "CPU"
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(hot ? "Hot for \(duration(live.time.timeIntervalSince(live.activeEvent?.start ?? live.time)))"
                      : reading == nil ? "Starting" : "Cool", systemImage: hot ? "flame.fill" : "checkmark.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .foregroundStyle(hot ? (scheme == .dark ? Color(red: 1, green: 0.43, blue: 0.39) : .red)
                                     : scheme == .dark ? .green : Color(red: 0.13, green: 0.47, blue: 0.23))
                    .background(chip.opacity(0.14), in: Capsule())
                Spacer()
                Text("macOS thermal state · \(thermal?.label ?? "—")")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Attribution.cause(hot: hot, hasReading: reading != nil,
                                       leaders: live.leaders ?? live.activeEvent?.leaders,
                                       names: live.models.visible(using: config).names(using: config),
                                       gpuBusy: (reading?.gpuLoad ?? 0) >= 0.20))
                    .font(.system(size: 15, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if hot { Tag(label: "derived") }
            }
            HStack(spacing: 8) {
                tile("Hottest · \(reading?.hottest == nil ? "—" : sensor)", value: config.temperatureUnit.display(reading?.hottest),
                     threshold: "trigger " + config.temperatureUnit.display(config.temperatureC),
                     points: recentSeries { $0.hottest }, limit: config.temperatureC)
                tile("Power", value: number(reading?.systemPower, suffix: " W"),
                     threshold: "trigger " + number(config.powerW, suffix: " W"),
                     points: recentSeries { $0.heatPower }, limit: config.powerW)
            }
        }
        .padding(14)
        .background(alignment: .top) {
            if hot { LinearGradient(colors: [.red.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom) }
        }
    }

    private func recentSeries(_ value: (MacmonReading) -> Double?) -> [TracePoint] {
        live.history.filter { live.time.timeIntervalSince($0.time) <= 120 }.map {
            TracePoint(time: $0.time, value: $0.reading.flatMap(value))
        }
    }

    private func tile(_ title: String, value: String, threshold: String, points: [TracePoint], limit: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title).fontWeight(.medium)
                Spacer(minLength: 0)
                Text(threshold).foregroundStyle(.secondary)
            }
            .lineLimit(1).font(.system(size: 10))
            Text(value).font(.system(size: 30, weight: .semibold, design: .rounded))
                .contentTransition(.identity)
            Trace(points: points, threshold: limit, dot: true)
                .frame(height: 37)
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.line) }
    }

    private var split: some View {
        let reading = live.reading
        let total = reading?.systemPower ?? 0
        let names = live.models.visible(using: config).names(using: config)
        let shares = Attribution.watts(total: total, gpuWatts: reading?.gpuPower, leaders: live.leaders, names: names)
        return VStack(alignment: .leading, spacing: 7) {
            SectionHeading(title: total > 0 ? "Where the \(number(total, suffix: " W")) goes" : "Power breakdown") {
                Tag(label: "estimated")
            }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ForEach(Array(shares.enumerated()), id: \.element.id) { index, share in
                        Rectangle().fill(Palette.share(index, other: share.pid == nil))
                            .frame(width: total > 0 ? geometry.size.width * share.watts / total : 0)
                    }
                }
            }
            .frame(height: 9)
            .background(Palette.track).clipShape(Capsule())
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 15), GridItem(.flexible())], spacing: 4) {
                ForEach(Array(shares.enumerated()), id: \.element.id) { index, share in
                    HStack(spacing: 4) {
                        Circle().fill(Palette.share(index, other: share.pid == nil)).frame(width: 6, height: 6)
                        Text(share.label).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(number(share.watts, suffix: " W", digits: 1)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11)).help(share.label)
                }
            }
            if let reading {
                let accounted = (reading.cpuPower ?? 0) + (reading.gpuPower ?? 0) + (reading.anePower ?? 0)
                Text("Sensors · CPU \(number(reading.cpuPower, suffix: " W")) · GPU \(number(reading.gpuPower, suffix: " W")) · ANE \(number(reading.anePower, suffix: " W")) · remainder \(number(reading.systemPower.map { max(0, $0 - accounted) }, suffix: " W"))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    private var rings: some View {
        let reading = live.reading
        let pressure = reading?.memory.pressureLevel
        return HStack(alignment: .top, spacing: 7) {
            ring("CPU", value: reading?.cpuUsagePct.map { $0 * 100 },
                 detail: config.temperatureUnit.display(reading?.temp.cpuTempAvg))
            ring("GPU", value: reading?.gpuLoad.map { $0 * 100 },
                 detail: config.temperatureUnit.display(reading?.temp.gpuTempAvg))
            ring("Fans", value: reading?.fanPercent,
                 detail: reading?.fans.isEmpty == false
                 ? reading?.fans.prefix(2).map { "\($0.rpm.formatted()) rpm" }.joined(separator: "\n") ?? "—"
                 : "Unavailable")
            ring("Pressure", value: reading?.memory.pressurePercent.map(Double.init),
                 detail: reading.map { "\(bytes($0.memory.ramUsage)) of \(bytes($0.memory.ramTotal))\nswap \(bytes($0.memory.swapUsage))" } ?? "—",
                 color: pressure == 2 ? .red : pressure == 1 ? .orange : .primary)
        }
    }

    private func ring(_ title: String, value: Double?, detail: String, color: Color = .primary) -> some View {
        VStack(spacing: 3) {
            ZStack {
                Circle().strokeBorder(Palette.track, lineWidth: 2.5)
                Circle().trim(from: 0, to: min(1, max(0, (value ?? 0) / 100)))
                    .stroke(color.opacity(0.85), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(1.25)
                Text(number(value, suffix: "%")).font(.system(size: 10, weight: .semibold))
            }.frame(width: 37, height: 37)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
            Text(detail).font(.system(size: 9)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }

    private var modelList: some View {
        let models = live.models.visible(using: config)
        return VStack(alignment: .leading, spacing: 8) {
            SectionHeading(title: "Local models · \(models.count)") { Text("GPU share") }
            if models.isEmpty { Text("No local models detected").foregroundStyle(.secondary) }
            ForEach(Array(models.prefix(5).enumerated()), id: \.offset) { index, model in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(config.modelName(model.model)).fontWeight(.semibold).lineLimit(1)
                            .help(model.model)
                        Spacer()
                        Text(number(model.gpuShare, suffix: "%")).fontWeight(.semibold)
                    }
                    HStack {
                        Text(model.runtime.rawValue)
                        Spacer()
                        Text("\(bytes(model.resident)) · up \(duration(live.time.timeIntervalSince(model.start)))")
                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                    GeometryReader { geometry in
                        Capsule().fill(Palette.track)
                            .overlay(alignment: .leading) {
                                Capsule().fill(Palette.share(index))
                                    .frame(width: geometry.size.width * min(1, max(0, (model.gpuShare ?? 0) / 100)))
                            }
                    }
                    .frame(height: 4).accessibilityHidden(true)
                }
            }
        }
    }

    private var today: some View {
        let day = HeatWeek.calendar.dateInterval(of: .day, for: live.time) ?? DateInterval(start: live.time, duration: 86_400)
        let events = dashboard.history.events.filter { $0.start < day.end && $0.end >= day.start }
        let hot = events.reduce(0.0) {
            $0 + max(0, min($1.end, day.end).timeIntervalSince(max($1.start, day.start)))
        }
        return VStack(alignment: .leading, spacing: 7) {
            SectionHeading(title: "Today") {
                Text("Hot \(duration(hot)) · \(events.count) \(events.count == 1 ? "event" : "events")")
                Tag(label: "derived")
            }
            HeatDayStrip(day: day, minutes: dashboard.history.todayMinutes, events: events,
                         selected: nil, now: live.time, configuration: config) { openHistory($0) }
            ForEach(Array(events.prefix(2)), id: \.id) { event in
                Button { openHistory(event.id) } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Text(event.start.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(config.temperatureUnit.display(event.hottest)) · \(number(event.peak.powerW, suffix: " W"))")
                                .fontWeight(.semibold)
                            if !event.topNames.isEmpty {
                                Text(event.topNames.joined(separator: ", ")).font(.system(size: 10))
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private func section<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .overlay(alignment: .top) { Divider().opacity(0.7) }
    }
}

private struct PanelHeight: PreferenceKey {
    enum Part { case content, footer }
    static let defaultValue: [Part: CGFloat] = [:]

    static func reduce(value: inout [Part: CGFloat], nextValue: () -> [Part: CGFloat]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

struct TracePoint {
    let time: Date
    let value: Double?
}

struct Trace: View {
    let points: [TracePoint]
    let threshold: Double
    var dot = false
    var moments: [Date] = []
    var hotRange: ClosedRange<Date>?
    var maximumGap: TimeInterval = 15

    var body: some View {
        Canvas { context, size in
            let values = points.compactMap(\.value)
            guard let first = points.first?.time, let last = points.last?.time, !values.isEmpty else { return }
            let low = min(values.min() ?? threshold, threshold)
            let high = max(values.max() ?? threshold, threshold)
            let padding = max(2, (high - low) * 0.12)
            let range = high - low + 2 * padding
            let elapsed = max(1, last.timeIntervalSince(first))
            func x(_ time: Date) -> CGFloat { 2 + (size.width - 4) * time.timeIntervalSince(first) / elapsed }
            func y(_ value: Double) -> CGFloat { size.height * (high + padding - value) / range }
            if let hotRange {
                let start = max(first, hotRange.lowerBound)
                let end = min(last, hotRange.upperBound)
                if end >= start {
                    context.fill(Path(CGRect(x: x(start), y: 0, width: max(1, x(end) - x(start)), height: size.height)),
                                 with: .color(.red.opacity(0.12)))
                }
            }
            for moment in moments where moment >= first && moment <= last {
                var line = Path()
                line.move(to: CGPoint(x: x(moment), y: 0))
                line.addLine(to: CGPoint(x: x(moment), y: size.height))
                context.stroke(line, with: .color(.primary.opacity(0.16)), lineWidth: 1)
            }
            var trigger = Path()
            trigger.move(to: CGPoint(x: 0, y: y(threshold)))
            trigger.addLine(to: CGPoint(x: size.width, y: y(threshold)))
            context.stroke(trigger, with: .color(.red.opacity(0.65)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            var line = Path()
            var prior: Date?
            for point in points {
                guard let value = point.value else { prior = nil; continue }
                let position = CGPoint(x: x(point.time), y: y(value))
                if let prior, point.time.timeIntervalSince(prior) <= maximumGap {
                    line.addLine(to: position)
                } else {
                    line.move(to: position)
                }
                prior = point.time
            }
            let weight = StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
            context.stroke(line, with: .color(.primary.opacity(0.8)), style: weight)
            var above = context
            above.clip(to: Path(CGRect(x: 0, y: 0, width: size.width, height: y(threshold))))
            above.stroke(line, with: .color(.red), style: weight)
            if dot, let tail = points.last, let value = tail.value {
                context.fill(Path(ellipseIn: CGRect(x: x(tail.time) - 2, y: y(value) - 2, width: 4, height: 4)),
                             with: .color(value >= threshold ? .red : .primary))
            }
        }
    }
}
