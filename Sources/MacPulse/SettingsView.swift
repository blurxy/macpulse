import MacPulseCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var dashboard: Dashboard
    var change: (Configuration) -> Void
    var login: (Bool) -> Void
    var export: () -> Void
    var openSummary: () -> Void

    private var config: Configuration { dashboard.configuration }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    Button {
                        dashboard.settingsTab = tab
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: tab.icon).font(.system(size: 17))
                            Text(tab.rawValue).font(.system(size: 11, weight: .medium))
                        }
                        .frame(width: 86, height: 46)
                        .foregroundStyle(dashboard.settingsTab == tab ? Color.accentColor : .secondary)
                        .background(dashboard.settingsTab == tab ? Palette.track : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(dashboard.settingsTab == tab ? .isSelected : [])
                }
            }.padding(8).frame(maxWidth: .infinity).background(.bar)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch dashboard.settingsTab {
                    case .general: general
                    case .triggers: triggers
                    case .models: models
                    case .history: history
                    }
                }.padding(17).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 12))
        .frame(minWidth: 470, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Menu bar preview") { EmptyView() }
            HStack {
                Spacer()
                PillPreview(readings: PillReadings(reading: dashboard.live.reading, history: dashboard.live.history,
                                                  count: dashboard.live.models.visible(using: config).count,
                                                  config: config, hot: dashboard.live.activeEvent != nil))
            }
            .padding(9)
            .background(.linearGradient(colors: [.indigo.opacity(0.28), .cyan.opacity(0.16)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 8))
            group {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Menu bar shows")
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                        Toggle("Hottest temp", isOn: binding(\.showTemperature))
                        Toggle("Power", isOn: binding(\.showPower))
                        Toggle("Models running", isOn: binding(\.showModelCount))
                        Toggle("Memory pressure", isOn: binding(\.showMemoryPressure))
                    }.toggleStyle(.checkbox)
                }.padding(10)
                Divider()
                row("Temperature") {
                    Picker("Temperature", selection: binding(\.temperatureUnit)) {
                        ForEach(TemperatureUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 95)
                }
                Divider()
                row("Refresh when closed", detail: "Visible windows refresh about every second") {
                    Picker("Refresh interval", selection: binding(\.sampleIntervalMS)) {
                        if ![2000, 4000, 8000].contains(config.sampleIntervalMS) {
                            Text("\(config.sampleIntervalMS / 1000) s").tag(config.sampleIntervalMS)
                        }
                        Text("2 s").tag(2000)
                        Text("4 s").tag(4000)
                        Text("8 s").tag(8000)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 144)
                }
                Divider()
                row("When it gets hot") {
                    Picker("Alert style", selection: binding(\.alert)) {
                        ForEach(HeatAlert.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.labelsHidden().frame(width: 178)
                }
                Divider()
                row("Launch at login", detail: dashboard.loginStatus) {
                    Toggle("Launch at login", isOn: Binding(get: { config.launchAtLogin ?? false }, set: login))
                        .toggleStyle(.switch).labelsHidden()
                }
            }
        }
    }

    private var triggers: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Record a heat event when…") { EmptyView() }
            group {
                threshold("Temperature reaches", displayed: config.temperatureUnit.display(config.temperatureC),
                          key: \.temperatureC, range: min(45, config.temperatureC)...max(110, config.temperatureC),
                          axis: [45, 80, 110].map { config.temperatureUnit.display($0) })
                Divider()
                threshold("or power reaches", displayed: number(config.powerW, suffix: " W"),
                          key: \.powerW, range: min(5, config.powerW)...max(100, config.powerW),
                          axis: ["5 W", "50 W", "100 W"])
                Divider()
                row("Must last at least", detail: "0 s records every observed spike") {
                    Picker("Minimum duration", selection: binding(\.minimumHeatSeconds)) {
                        ForEach([0.0, 30, 120, 300], id: \.self) { Text(duration($0)).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 196)
                }
                Divider()
                row("or macOS reports “Serious”", detail: "The system’s thermal state can trigger immediately") {
                    Toggle("Use macOS thermal trigger", isOn: binding(\.watchThermal))
                        .toggleStyle(.switch).labelsHidden()
                }
            }
        }
    }

    private func threshold(_ title: String, displayed: String, key: WritableKeyPath<Configuration, Double>,
                           range: ClosedRange<Double>, axis: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                Text(displayed).fontWeight(.semibold).monospacedDigit()
            }
            Slider(value: binding(key), in: range, step: 1) { Text(title) }.labelsHidden()
            HStack {
                Text(axis[0]); Spacer()
                Text(axis[1]); Spacer()
                Text(axis[2])
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }.padding(10)
    }

    private var models: some View {
        let names = Set(dashboard.live.models.map(\.model)).union(config.modelPreferences.keys).sorted()
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeading(title: "Runtimes to watch") { EmptyView() }
            group {
                runtime("mlx_lm", detail: "Local language model servers", key: \.watchMLX)
                Divider()
                runtime("mlx-whisper", detail: "Local speech-to-text models", key: \.watchWhisper)
                Divider()
                runtime("Ollama", detail: "Models loaded by Ollama runners", key: \.watchOllama)
            }
            SectionHeading(title: "Models seen") { Text("Name shown · visibility") }
            group {
                if names.isEmpty {
                    Text("Detected models will appear here.").foregroundStyle(.secondary).padding(10)
                }
                ForEach(names, id: \.self) { name in
                    if name != names.first { Divider() }
                    let model = dashboard.live.models.first { $0.model == name }
                    let runtime = model?.runtime ?? config.modelPreferences[name]?.runtime ?? .other
                    let hidden = config.modelPreferences[name]?.hidden == true
                    row(name, detail: hidden ? "Hidden from the panel and count" : runtime.rawValue) {
                        TextField("Display name", text: Binding(
                            get: { config.modelPreferences[name]?.name ?? "" },
                            set: { text in editModel(name, runtime: runtime) { $0.name = String(text.prefix(100)) } }
                        ), prompt: Text("Display name"))
                        .frame(width: 136)
                        Button {
                            editModel(name, runtime: runtime) { $0.hidden.toggle() }
                        } label: {
                            Image(systemName: hidden ? "eye.slash" : "eye")
                                .foregroundStyle(hidden ? Color.secondary : .accentColor)
                        }.buttonStyle(.plain).help(hidden ? "Show model" : "Hide model")
                        .accessibilityLabel(hidden ? "Show model" : "Hide model")
                    }
                }
            }
        }
    }

    private func runtime(_ title: String, detail: String, key: WritableKeyPath<Configuration, Bool>) -> some View {
        row(title, detail: detail) {
            Toggle(title, isOn: binding(key)).toggleStyle(.switch).labelsHidden()
        }
    }

    private var history: some View {
        group {
            row("Keep the heat log for", detail: "\(dashboard.history.events.count) recorded events") {
                Picker("Retention", selection: binding(\.retentionDays)) {
                    ForEach([7, 30, 90], id: \.self) { Text("\($0) days").tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 185)
            }
            Divider()
            row("Weekly summary", detail: "Mondays at 9:00 · what heated the Mac most") {
                Toggle("Weekly summary", isOn: binding(\.weeklySummary)).toggleStyle(.switch).labelsHidden()
            }
            Divider()
            row("Export everything", detail: "One row per event, with peaks and top processes") {
                Button("Export CSV…", action: export).disabled(true)
            }
        }
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Palette.line) }
    }

    private func row<Content: View>(_ title: String, detail: String? = nil,
                                    @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(2)
                if let detail { Text(detail).foregroundStyle(.secondary).font(.system(size: 10)) }
            }
            Spacer(minLength: 4)
            content()
        }.padding(.horizontal, 10).padding(.vertical, 8)
    }

    private func binding<Value>(_ key: WritableKeyPath<Configuration, Value>) -> Binding<Value> {
        Binding(get: { config[keyPath: key] }, set: { value in
            var next = config
            next[keyPath: key] = value
            change(next)
        })
    }

    private func editModel(_ name: String, runtime: ModelRuntime, _ edit: (inout ModelPreference) -> Void) {
        var next = config
        var preference = next.modelPreferences[name] ?? ModelPreference()
        preference.runtime = runtime
        edit(&preference)
        next.modelPreferences[name] = preference
        change(next)
    }
}
