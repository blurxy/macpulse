import AppKit
import MacPulseCore

@MainActor
enum MenuDisplay {
    static func rows(
        into menu: NSMenu, target: Monitor, models: [ModelRow], scanning: Bool,
        reading: MacmonReading?, thermal: Thermal, events: [HeatEvent], status: [String], hasArchive: Bool
    ) {
        menu.removeAllItems()
        menu.addItem(.sectionHeader(title: "Local models"))
        if models.isEmpty {
            line(scanning ? "Looking for local models…" : "No local models detected", in: menu)
        }
        for model in models {
            let item = menu.addItem(withTitle: model.model, action: nil, keyEquivalent: "")
            let age = seconds(Date().timeIntervalSince(model.start))
            let gpu = model.gpuShare.map { String(format: "%.1f%%", $0) } ?? "—"
            item.isEnabled = true
            item.subtitle = "\(model.process) (\(model.pid))    \(bytes(model.resident))    GPU share \(gpu)    up \(age)"
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "System"))
        status.forEach { line($0, in: menu) }
        if let reading {
            let cpuLoad = reading.cpuUsagePct.map { $0 * 100 }
            let gpuLoad = reading.gpuLoad.map { $0 * 100 }
            line("CPU \(number(cpuLoad, "%"))  ·  GPU \(number(gpuLoad, "%"))", in: menu)
            line("CPU \(number(reading.temp.cpuTempAvg, " °C"))  ·  GPU \(number(reading.temp.gpuTempAvg, " °C"))", in: menu)
            for (index, fan) in reading.fans.enumerated() {
                let fraction = fan.maxRpm > 0 ? Double(fan.rpm) * 100 / Double(fan.maxRpm) : nil
                line("Fan \(index + 1)   \(fan.rpm) RPM  ·  \(number(fraction, "%")) of max", in: menu)
            }
            let cpu = number(reading.cpuPower, " W", digits: 1)
            let gpu = number(reading.gpuPower, " W", digits: 1)
            let ane = number(reading.anePower, " W", digits: 1)
            let system = number(reading.systemPower, " W", digits: 1)
            line("Power   CPU \(cpu)  ·  GPU \(gpu)  ·  ANE \(ane)  ·  System \(system)", in: menu)
            let memory = reading.memory
            let level = memory.pressureLevel.flatMap { [0: "normal", 1: "warning", 2: "critical"][$0] }
                ?? memory.pressureLevel.map(String.init) ?? "unknown"
            let pressure = number(memory.pressurePercent.map(Double.init), "%")
            line("Memory   \(bytes(memory.ramUsage)) of \(bytes(memory.ramTotal))", in: menu)
            line("Pressure   \(level) (\(pressure))  ·  Swap \(bytes(memory.swapUsage)) of \(bytes(memory.swapTotal))", in: menu)
        } else {
            line("Waiting for system readings…", in: menu)
        }
        line("Thermal state   \(thermal)", in: menu)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Heat log"))
        if events.isEmpty { line("No heat events recorded", in: menu) }
        for event in events {
            let date = event.start.formatted(date: .abbreviated, time: .standard)
            let duration = seconds(event.end.timeIntervalSince(event.start))
            let state = event.ended ? duration : "\(duration), ongoing when last sampled"
            let details = NSMenu()
            details.autoenablesItems = false
            details.minimumWidth = 250
            line("Peak   \(values(event.peak))", in: details)
            line("Duration   \(state)", in: details)
            if let leaders = event.leaders {
                group("CPU", leaders.cpu, "%", in: details)
                group("GPU share", leaders.gpu, "%", in: details)
                group("Energy", leaders.energy, " W", in: details)
                if leaders.energyUnavailable > 0 {
                    line("Energy unknown for \(leaders.energyUnavailable) processes", in: details)
                }
            } else {
                line("Process snapshot unavailable", in: details)
            }
            let item = menu.addItem(withTitle: "\(date)  ·  \(values(event.crossings, crossing: true))",
                                    action: nil, keyEquivalent: "")
            item.subtitle = "Peak \(values(event.peak))  ·  \(state)"
            item.submenu = details
        }

        menu.addItem(.separator())
        action("Open log", #selector(Monitor.openLog), target, in: menu)
        if hasArchive { action("Open previous log", #selector(Monitor.openArchive), target, in: menu) }
        action("Reveal config", #selector(Monitor.revealConfig), target, in: menu)
        action("Quit MacPulse", #selector(Monitor.quit), target, shortcut: "q", in: menu)
    }

    static func update(_ menu: NSMenu, using desired: NSMenu) {
        // Keep the existing items during AppKit tracking so a live refresh preserves open submenus.
        let wantedItems = desired.items
        for (index, wanted) in wantedItems.enumerated() {
            let current = index < menu.numberOfItems ? menu.item(at: index) : nil
            if let current,
               current.isSeparatorItem == wanted.isSeparatorItem,
               current.isSectionHeader == wanted.isSectionHeader,
               current.action == wanted.action,
               (current.submenu == nil) == (wanted.submenu == nil) {
                if !current.isSeparatorItem {
                    if current.title != wanted.title { current.title = wanted.title }
                    if current.isEnabled != wanted.isEnabled { current.isEnabled = wanted.isEnabled }
                    if current.subtitle != wanted.subtitle { current.subtitle = wanted.subtitle }
                    if let children = current.submenu, let next = wanted.submenu {
                        update(children, using: next)
                    }
                }
            } else {
                if current != nil { menu.removeItem(at: index) }
                desired.removeItem(wanted)
                menu.insertItem(wanted, at: index)
            }
        }
        let count = menu.numberOfItems
        // The scratch menu may have lost items that moved into the live menu.
        let renderedCount = wantedItems.count
        if count > renderedCount {
            for index in (renderedCount..<count).reversed() { menu.removeItem(at: index) }
        }
    }

    static func dump(_ menu: NSMenu, depth: Int = 0) -> String {
        let indent = String(repeating: "  ", count: depth)
        return menu.items.map { item in
            if item.isSeparatorItem { return indent + "—\n" }
            let subtitle = item.subtitle.map { indent + "  " + $0 + "\n" } ?? ""
            let children = item.submenu.map { dump($0, depth: depth + 1) } ?? ""
            return indent + item.title + "\n" + subtitle + children
        }.joined()
    }

    static func title(_ reading: MacmonReading?, models: Int, thermal: Thermal) -> NSAttributedString {
        let temp = [reading?.temp.cpuTempAvg, reading?.temp.gpuTempAvg].compactMap { $0 }.max()
        let warning = thermal >= .serious ? "▲ " : ""
        let display = reading == nil && models == 0 ? "MacPulse" :
            "\(number(temp, "°")) \(number(reading?.systemPower, "W")) ◆\(models)"
        return NSAttributedString(string: warning + display, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        ])
    }

    private static func group(_ title: String, _ rows: [ProcessActivity], _ unit: String, in menu: NSMenu) {
        menu.addItem(.sectionHeader(title: title))
        if rows.isEmpty { line("No activity measured", in: menu) }
        for row in rows.prefix(3) {
            line("\(row.name) (\(row.pid))  ·  \(number(row.value, unit, digits: unit == " W" ? 2 : 1))", in: menu)
        }
    }

    private static func values(_ sample: HeatValues, crossing: Bool = false) -> String {
        var fields: [String] = []
        if let cpu = sample.cpuC { fields.append("CPU \(number(cpu, " °C"))") }
        if let gpu = sample.gpuC { fields.append("GPU \(number(gpu, " °C"))") }
        if let watts = sample.powerW { fields.append("power \(number(watts, " W", digits: crossing ? 1 : 0))") }
        if !crossing || sample.thermal >= .fair { fields.append("thermal \(sample.thermal)") }
        return fields.joined(separator: " · ")
    }

    private static func line(_ title: String, in menu: NSMenu) {
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = true
    }

    private static func action(
        _ title: String, _ selector: Selector, _ target: Monitor, shortcut: String = "", in menu: NSMenu
    ) {
        menu.addItem(withTitle: title, action: selector, keyEquivalent: shortcut).target = target
    }

    private static func number(_ value: Double?, _ unit: String, digits: Int = 0) -> String {
        value.map { String(format: "%.*f", digits, $0) + unit } ?? "—"
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .memory)
    }

    private static func seconds(_ value: TimeInterval) -> String {
        let total = Int(max(0, value))
        if total >= 3600 { return "\(total / 3600)h \(total / 60 % 60)m" }
        if total >= 60 { return "\(total / 60)m \(total % 60)s" }
        return "\(total)s"
    }
}
