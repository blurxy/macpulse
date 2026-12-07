import AppKit
import MacPulseCore
import SwiftUI

struct PillReadings: Equatable {
    var temperature: String?
    var power: String?
    var models: Int?
    var pressure: Int?
    var showPressure = true
    var trace: [Double] = []
    var hot = false

    init(reading: MacmonReading?, history: [SystemSample], count: Int, config: Configuration, hot: Bool) {
        temperature = config.showTemperature ? config.temperatureUnit.display(reading?.hottest) : nil
        power = config.showPower ? number(reading?.systemPower, suffix: " W") : nil
        models = config.showModelCount ? count : nil
        pressure = reading?.memory.pressureLevel
        showPressure = config.showMemoryPressure
        let since = (history.last?.time ?? .now).addingTimeInterval(-120)
        trace = history.suffix(125).filter { $0.time >= since }.compactMap { $0.reading?.systemPower }
        self.hot = hot && config.alert != .silent
    }

    var accessibilityText: String {
        var fields = ["MacPulse"]
        if hot { fields.append("Hot") }
        if let temperature { fields.append(temperature) }
        if let power { fields.append(power) }
        if let models { fields.append("\(models) local models") }
        if showPressure {
            fields.append("Memory pressure \(pressure.flatMap { [0: "normal", 1: "warning", 2: "critical"][$0] } ?? "unknown")")
        }
        return fields.joined(separator: ", ")
    }
}

@MainActor
final class StatusPill: NSView {
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private var content: PillReadings?
    private let hexagon = NSImage(systemSymbolName: "hexagon", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }

    func update(_ next: PillReadings, open: Bool) -> CGFloat {
        if content != next || isOpen != open {
            content = next
            isOpen = open
            needsDisplay = true
        }
        let widths = [next.temperature, next.power, next.models.map(String.init)].compactMap { $0 }.map(textWidth)
        return ceil(16 + 20 + widths.reduce(0, +) + CGFloat(widths.count) * 7
                    + (next.models != nil ? 13 : 0) + (next.showPressure ? 20 : 0))
    }

    private var isOpen = false

    private func textWidth(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let foreground: NSColor = content.hot ? .white : .labelColor
        let background = content.hot ? NSColor.systemRed.blended(withFraction: 0.27, of: .black) ?? .systemRed
            : foreground.withAlphaComponent(isOpen ? 0.18 : 0.075)
        let pill = bounds.insetBy(dx: 1, dy: max(1, (bounds.height - 20) / 2))
        background.setFill()
        NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7).fill()
        var x = pill.minX + 7
        let center = pill.midY
        let series = content.trace
        foreground.setStroke()
        let trace = NSBezierPath()
        trace.lineWidth = 1.25
        trace.lineJoinStyle = .round
        trace.lineCapStyle = .round
        let low = min(5, series.min() ?? 5)
        let range = max(35, (series.max() ?? 0) - low)
        if series.count < 2 {
            trace.move(to: .init(x: x, y: center + 3))
            trace.line(to: .init(x: x + 19, y: center + 3))
        } else {
            for (index, value) in series.enumerated() {
                let point = CGPoint(x: x + 19 * Double(index) / Double(series.count - 1),
                                    y: center + 5 - min(1, max(0, (value - low) / range)) * 10)
                if index == 0 { trace.move(to: point) } else { trace.line(to: point) }
            }
        }
        trace.stroke()
        x += 20
        func drawText(_ text: String) {
            (text as NSString).draw(at: .init(x: x, y: center - font.ascender / 2 + font.descender / 2),
                                     withAttributes: [.font: font, .foregroundColor: foreground])
            x += textWidth(text)
        }
        if let temperature = content.temperature { x += 7; drawText(temperature) }
        if let watts = content.power { x += 7; drawText(watts) }
        if let models = content.models {
            x += 7
            hexagon?.withSymbolConfiguration(.init(paletteColors: [foreground]))?
                .draw(in: NSRect(x: x, y: center - 5, width: 10, height: 10))
            x += 13
            drawText(String(models))
        }
        if content.showPressure {
            x += 7
            let level = content.pressure
            let color: NSColor = content.hot ? .white : level == 2 ? .systemRed : level == 1 ? .systemOrange : .systemGreen
            for index in 0..<3 {
                let height = CGFloat(4 + index * 3)
                color.withAlphaComponent(level.map { index <= $0 ? 1 : 0.23 } ?? 0.25).setFill()
                NSBezierPath(roundedRect: .init(x: x + CGFloat(index) * 4, y: center + 5 - height,
                                                width: 2.5, height: height), xRadius: 0.8, yRadius: 0.8).fill()
            }
        }
    }
}

struct PillPreview: View {
    let readings: PillReadings

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform.path").font(.system(size: 12))
            if let temp = readings.temperature { Text(temp) }
            if let watts = readings.power { Text(watts) }
            if let models = readings.models { Label(String(models), systemImage: "hexagon") }
            if readings.showPressure {
                HStack(alignment: .bottom, spacing: 1.5) {
                    ForEach(0..<3) { index in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(readings.hot ? Color.white : readings.pressure == 2 ? .red :
                                  readings.pressure == 1 ? .orange : .green)
                            .opacity(index <= (readings.pressure ?? -1) ? 1 : 0.25)
                            .frame(width: 2.5, height: CGFloat(4 + index * 3))
                    }
                }
            }
        }
        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
        .padding(.horizontal, 8).padding(.vertical, 4)
        .foregroundStyle(readings.hot ? Color.white : .primary)
        .background(readings.hot ? Color.red : Palette.track, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .ignore).accessibilityLabel(readings.accessibilityText)
    }
}
