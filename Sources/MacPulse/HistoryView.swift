import MacPulseCore
import SwiftUI

struct HeatDayStrip: View {
    let day: DateInterval
    var minutes: [MinuteSummary]
    var events: [HeatEvent]
    var selected: UUID?
    var now: Date
    var configuration: Configuration
    var select: (UUID) -> Void

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let gap = width * 60 / day.duration
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5).fill(Palette.track)
                    Canvas { context, size in
                        for minute in minutes where day.contains(minute.time) {
                            let power = (minute.maxPower ?? 0) / configuration.powerW
                            let temperature = (minute.hottest ?? 0) / configuration.temperatureC
                            let pressure = Double(minute.pressure ?? 0) / 100
                            let intensity = max(power, temperature, pressure)
                            let rect = CGRect(x: position(minute.time, width), y: 0,
                                              width: max(0.5, gap), height: size.height)
                            let color: Color = intensity >= 1 ? .red : intensity >= 0.8 ? .orange : .gray
                            context.fill(Path(rect), with: .color(color.opacity(min(0.55, intensity * 0.35))))
                        }
                        for event in events {
                            let from = position(event.start, width)
                            let to = position(event.end, width)
                            context.fill(Path(CGRect(x: from, y: 0, width: max(1, to - from), height: size.height)),
                                         with: .color(.red.opacity(0.36)))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .allowsHitTesting(false)
                    if day.contains(now) {
                        Rectangle().fill(.primary.opacity(0.75)).frame(width: 1, height: 20)
                            .offset(x: position(now, width)).allowsHitTesting(false)
                    }
                    ForEach(events, id: \.id) { event in
                        Button { select(event.id) } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 2).fill(.red).frame(width: 3, height: 18)
                                if selected == event.id {
                                    RoundedRectangle(cornerRadius: 3).strokeBorder(.primary, lineWidth: 1.4)
                                        .frame(width: 10, height: 23)
                                }
                            }.frame(width: 14, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .position(x: position(event.start, width), y: geometry.size.height / 2)
                        .help(event.start.formatted(date: .omitted, time: .shortened))
                        .accessibilityLabel("Replay heat event at \(event.start.formatted(date: .omitted, time: .shortened))")
                    }
                }
            }.frame(height: 17)
            HStack {
                Text("00:00"); Spacer(); Text("06:00"); Spacer(); Text("12:00")
                Spacer(); Text("18:00"); Spacer(); Text("24:00")
            }.font(.system(size: 9)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func position(_ time: Date, _ width: CGFloat) -> CGFloat {
        width * min(1, max(0, time.timeIntervalSince(day.start) / day.duration))
    }
}

struct HistoryView: View {
    @ObservedObject var dashboard: Dashboard
    let openSummary: () -> Void
    let loadDay: (Date) -> Void
    @State private var day: Date = .now
    private var calendar: Calendar { HeatWeek.calendar }
    private var config: Configuration { dashboard.configuration }
    private var allEvents: [HeatEvent] { dashboard.history.events }
    private var today: Date { calendar.startOfDay(for: .now) }
    private var dayBounds: DateInterval { calendar.dateInterval(of: .day, for: day) ?? DateInterval(start: today, duration: 86_400) }
    private var events: [HeatEvent] { allEvents.filter { $0.start < dayBounds.end && $0.end >= dayBounds.start } }
    private var selection: HeatEvent? {
        events.first { $0.id == dashboard.replaySelection } ?? events.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(dayBounds.start <= (calendar.date(byAdding: .day, value: -config.retentionDays + 1, to: today) ?? today))
                        .accessibilityLabel("Previous day")
                    Text((calendar.isDateInToday(day) ? "Today, " : "") + day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                        .fontWeight(.semibold)
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(dayBounds.start >= today).accessibilityLabel("Next day")
                    Spacer()
                    Text("\(events.count) \(events.count == 1 ? "event" : "events")").foregroundStyle(.secondary)
                    Button("Weekly calendar", action: openSummary)
                }
                HeatDayStrip(day: dayBounds, minutes: dashboard.history.replayMinutes, events: events,
                             selected: selection?.id, now: .now, configuration: config) {
                    dashboard.replaySelection = $0
                }
                if events.count > 1 {
                    Picker("Event", selection: Binding(
                        get: { selection?.id }, set: { dashboard.replaySelection = $0 }
                    )) {
                        ForEach(events, id: \.id) {
                            Text($0.start.formatted(date: .omitted, time: .shortened)).tag(Optional($0.id))
                        }
                    }.labelsHidden().frame(width: 130)
                }
                if let selection {
                    eventDetail(selection)
                } else {
                    ContentUnavailableView("No heat events this day", systemImage: "clock")
                        .frame(maxWidth: .infinity, minHeight: 300)
                }
            }.padding(18)
        }
        .font(.system(size: 12)).monospacedDigit()
        .frame(minWidth: 690, minHeight: 470)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: syncDay)
        .onChange(of: dashboard.replaySelection) { _, _ in syncDay() }
        .onChange(of: allEvents.map(\.id)) { _, _ in syncDay() }
        .onChange(of: day) { _, next in loadDay(next) }
    }

    private func syncDay() {
        if let selected = allEvents.first(where: { $0.id == dashboard.replaySelection }),
           !dayBounds.contains(selected.start) {
            day = selected.start
        }
        loadDay(day)
    }

    private func move(_ days: Int) {
        guard let next = calendar.date(byAdding: .day, value: days, to: dayBounds.start) else { return }
        day = next
        dashboard.replaySelection = nil
    }

    private func eventDetail(_ event: HeatEvent) -> some View {
        let cause = Attribution.cause(hot: true, hasReading: true, leaders: event.topProcesses,
                                      names: event.modelNames ?? [:], gpuBusy: (event.peakSample?.gpuLoad ?? 0) >= 0.20 ||
                                         (event.topProcesses?.gpu.first.map { event.modelNames?[$0.pid] != nil } ?? false),
                                      past: true)
        let highlights = highlights(event)
        let points = event.series
        let thresholds = event.triggers ?? RecordedTriggers(config)
        let bound = event.start...max(event.start, event.end)
        return VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline) {
                Text("At \((event.peakSample?.time ?? event.start).formatted(date: .omitted, time: .shortened)), \(cause.prefix(1).lowercased() + cause.dropFirst())")
                    .font(.system(size: 18, weight: .semibold))
                Spacer(minLength: 1)
                Tag(label: "derived")
            }
            HStack(spacing: 6) {
                fact(event.start.formatted(date: .omitted, time: .shortened) + "–" +
                     event.end.formatted(date: .omitted, time: .shortened) + " · " +
                     duration(event.end.timeIntervalSince(event.start)))
                fact("Peak \(config.temperatureUnit.display(event.hottest))")
                fact("Peak \(number(event.peak.powerW, suffix: " W"))")
                if let fan = points.compactMap(\.fanPercent).max() { fact("Fans \(number(fan, suffix: "%"))") }
                fact("Thermal \(event.peak.thermal.label)")
                if !event.ended { fact("Last seen hot") }
            }
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    chart("Hottest temp · trigger \(config.temperatureUnit.display(thresholds.temperatureC))",
                          points: points.map { TracePoint(time: $0.time, value: $0.hottest.map(config.temperatureUnit.value)) },
                          threshold: config.temperatureUnit.value(thresholds.temperatureC), highlights: highlights, bound: bound)
                    chart("Power · trigger \(number(thresholds.powerW, suffix: " W"))",
                          points: points.map { TracePoint(time: $0.time, value: $0.power) },
                          threshold: thresholds.powerW, highlights: highlights, bound: bound)
                    ForEach(Array(highlights.enumerated()), id: \.offset) { index, moment in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            marker(index + 1)
                            Text(moment.time.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
                            Text(moment.label)
                        }.font(.system(size: 11))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeading(title: event.peakLeaders != nil ? "Top processes near peak" : "Top processes at crossing") {
                        Tag(label: "recorded")
                    }
                    processList(event)
                }.frame(width: 214, alignment: .leading)
            }
        }
    }

    private func fact(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 4).background(Palette.card, in: RoundedRectangle(cornerRadius: 5))
    }

    private func chart(_ label: String, points: [TracePoint], threshold: Double,
                       highlights: [Moment], bound: ClosedRange<Date>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let start = points.first?.time ?? bound.lowerBound
                let end = points.last?.time ?? bound.upperBound
                let length = max(1, end.timeIntervalSince(start))
                ZStack(alignment: .topLeading) {
                    Trace(points: points, threshold: threshold, dot: false, moments: highlights.map(\.time),
                          hotRange: bound, maximumGap: 75)
                    ForEach(Array(highlights.enumerated()), id: \.offset) { index, item in
                        marker(index + 1).position(x: min(geometry.size.width - 8,
                                                         max(8, geometry.size.width * item.time.timeIntervalSince(start) / length)),
                                                     y: 8 + CGFloat(index % 2) * 15)
                    }
                }
            }
            .frame(height: 66).padding(4).background(Palette.card, in: RoundedRectangle(cornerRadius: 6))
            if let first = points.first?.time, let last = points.last?.time {
                HStack {
                    Text(first.formatted(date: .omitted, time: .shortened))
                    Spacer()
                    Text(last.formatted(date: .omitted, time: .shortened))
                }.font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

    private func marker(_ index: Int) -> some View {
        Text(String(index)).font(.system(size: 9, weight: .semibold))
            .frame(width: 14, height: 14)
            .background(.regularMaterial, in: Circle())
            .overlay { Circle().strokeBorder(Palette.track) }
    }

    private func processList(_ event: HeatEvent) -> some View {
        let all = event.topProcesses
        let ranked = (all?.energy ?? []) + (all?.cpu ?? []) + (all?.gpu ?? [])
        var seen: Set<Int32> = []
        let rows = Array(ranked.filter { seen.insert($0.pid).inserted }.prefix(4))
        return VStack(alignment: .leading, spacing: 9) {
            if rows.isEmpty { Text("Process activity unavailable").foregroundStyle(.secondary) }
            ForEach(Array(rows.enumerated()), id: \.element.pid) { index, row in
                let energy = all?.energy.first { $0.pid == row.pid }?.value
                let maximum = all?.energy.first?.value ?? 1
                let cpu = all?.cpu.first { $0.pid == row.pid }?.value
                let gpu = all?.gpu.first { $0.pid == row.pid }?.value
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(event.modelNames?[row.pid] ?? row.name).fontWeight(.semibold).lineLimit(1)
                            .help(event.modelNames?[row.pid] ?? row.name)
                        Spacer()
                        Text(number(energy, suffix: " W", digits: 1)).foregroundStyle(.secondary)
                    }
                    if let energy {
                        ProgressView(value: min(1, energy / max(0.001, maximum)))
                            .progressViewStyle(.linear).tint(Palette.share(index))
                            .accessibilityLabel("Process CPU energy rate")
                    }
                    Text("CPU \(number(cpu, suffix: "%")) · GPU share \(number(gpu, suffix: "%"))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }.padding(8).background(Palette.card, in: RoundedRectangle(cornerRadius: 7))
            }
            if let peak = event.peakSample {
                Text("At peak · CPU \(number(peak.cpuPower, suffix: " W")) · GPU \(number(peak.gpuPower, suffix: " W")) · ANE \(number(peak.anePower, suffix: " W"))")
                Text("Memory pressure \(number(peak.pressure.map(Double.init), suffix: "%")) · swap \(peak.swapBytes.map(bytes) ?? "—")")
            }
        }.font(.system(size: 11))
    }

    private struct Moment {
        let time: Date
        let label: String
    }

    private func highlights(_ event: HeatEvent) -> [Moment] {
        var moments = [Moment(time: event.start, label: "Heat trigger crossed")]
        if let early = event.series.last(where: { $0.time < event.start.addingTimeInterval(-25) }) {
            moments.append(Moment(time: early.time, label: "Lead-up · \(config.temperatureUnit.display(early.hottest)) · \(number(early.power, suffix: " W"))"))
        }
        if let peak = event.peakSample {
            moments.append(Moment(time: peak.time, label: "Peak load sample · \(config.temperatureUnit.display(peak.hottest)) · \(number(peak.power, suffix: " W"))"))
        }
        if event.ended { moments.append(Moment(time: event.end, label: "Readings returned below the trigger")) }
        return moments.sorted { $0.time < $1.time }
    }
}

struct WeeklyView: View {
    @ObservedObject var dashboard: Dashboard
    let openEvent: (UUID) -> Void
    @State private var date: Date = .now
    private var calendar: Calendar { HeatWeek.calendar }

    var body: some View {
        let week = HeatWeek(containing: date, events: dashboard.history.events)
        let lastDay = week.interval.end.addingTimeInterval(-1)
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .disabled(week.interval.start < (calendar.date(byAdding: .day, value: -dashboard.configuration.retentionDays, to: .now) ?? .now))
                        .accessibilityLabel("Previous week")
                    Text("\(week.interval.start.formatted(.dateTime.day().month(.abbreviated))) to \(lastDay.formatted(.dateTime.day().month(.abbreviated)))")
                        .font(.title3.weight(.semibold))
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .disabled(week.interval.end > .now).accessibilityLabel("Next week")
                    Spacer()
                    Tag(label: "derived from the heat log")
                }
                Text(summary(week)).font(.system(size: 17, weight: .semibold))
                HStack(alignment: .top, spacing: 20) {
                    calendarGrid(week)
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeading(title: "Top processes") { EmptyView() }
                        if week.leaders.isEmpty { Text("No process snapshots").foregroundStyle(.secondary) }
                        ForEach(Array(week.leaders.prefix(4)), id: \.name) { entry in
                            HStack {
                                Text(entry.name).lineLimit(1)
                                Spacer()
                                Text(duration(entry.seconds)).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        SectionHeading(title: "Heat events") { EmptyView() }
                        if week.events.isEmpty { Text("No events this week").foregroundStyle(.secondary) }
                        ForEach(Array(week.events.prefix(5)), id: \.id) { event in
                            Button { openEvent(event.id) } label: {
                                HStack {
                                    Text(event.start.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }
                            }.buttonStyle(.plain)
                        }
                    }.frame(width: 165)
                }
            }.padding(18)
        }
        .font(.system(size: 12)).monospacedDigit()
        .frame(minWidth: 680, minHeight: 320)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func calendarGrid(_ week: HeatWeek) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeading(title: "When it was hot") { Text("Hot time in each hour") }
            ForEach(0..<7) { day in
                HStack(spacing: 3) {
                    Text(calendar.shortWeekdaySymbols[(day + 1) % 7])
                        .font(.system(size: 10)).frame(width: 27, alignment: .leading)
                    ForEach(0..<24) { hour in
                        let seconds = week.hours[day][hour]
                        RoundedRectangle(cornerRadius: 2)
                            .fill(cellColor(seconds)).frame(maxWidth: .infinity).frame(height: 13)
                            .help(String(format: "%02d:00 · %@", hour, duration(seconds)))
                            .accessibilityLabel("\(calendar.shortWeekdaySymbols[(day + 1) % 7]) \(hour):00, \(duration(seconds)) hot")
                    }
                }
            }
            HStack {
                Text("00"); Spacer(); Text("06"); Spacer(); Text("12"); Spacer(); Text("18"); Spacer(); Text("24")
            }.font(.system(size: 9)).foregroundStyle(.secondary).padding(.leading, 29)
            HStack(spacing: 4) {
                Text("Less")
                ForEach([0.0, 45, 180, 310, 440], id: \.self) { seconds in
                    RoundedRectangle(cornerRadius: 2).fill(cellColor(seconds)).frame(width: 12, height: 9)
                }
                Text("More · up to 7+ min")
            }.font(.system(size: 9)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func cellColor(_ seconds: Double) -> Color {
        guard seconds > 0 else { return Palette.track }
        if seconds < 120 { return .red.opacity(0.30) }
        if seconds < 240 { return .red.opacity(0.52) }
        if seconds < 420 { return .red.opacity(0.76) }
        return .red
    }

    private func summary(_ week: HeatWeek) -> String {
        var text = "Hot for \(duration(week.totalSeconds)) across \(week.events.count) \(week.events.count == 1 ? "event" : "events")."
        if let hour = week.busiestHour { text += " Busiest hour · " + String(format: "%02d:00", hour) + "." }
        if let lead = week.leaders.first { text += " \(lead.name) led \(duration(lead.seconds)) of heat events." }
        return text
    }

    private func move(_ weeks: Int) {
        if let next = calendar.date(byAdding: .weekOfYear, value: weeks, to: date) { date = next }
    }
}
