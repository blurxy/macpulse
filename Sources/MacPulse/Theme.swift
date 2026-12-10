import AppKit
import SwiftUI

enum Palette {
    static let card = Color.primary.opacity(0.045)
    static let line = Color.primary.opacity(0.11)
    static let track = Color.primary.opacity(0.13)
    static let pillFill = 0.10
    static let hotPill = NSColor(srgbRed: 0.68, green: 0.17, blue: 0.15, alpha: 1)

    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? NSColor(srgbRed: 0.42, green: 0.83, blue: 0.88, alpha: 1)
                    : NSColor(srgbRed: 0.02, green: 0.40, blue: 0.48, alpha: 1)
    })

    static let chrome = Color(nsColor: .windowBackgroundColor)
    static let background = Color(nsColor: .controlBackgroundColor)
    static let shares: [Color] = [accent, .indigo, .orange]

    static func share(_ index: Int, other: Bool = false) -> Color {
        other ? .gray : shares[index % shares.count]
    }

    static func warning(dark: Bool) -> Color {
        dark ? Color(red: 1, green: 0.77, blue: 0.43) : Color(red: 0.48, green: 0.29, blue: 0.05)
    }

    static func danger(dark: Bool) -> Color {
        dark ? Color(red: 1, green: 0.54, blue: 0.52) : Color(red: 0.68, green: 0.17, blue: 0.15)
    }

    static func temperature(_ celsius: Double?, hotAt: Double, dark: Bool) -> Color {
        guard let celsius else { return .secondary }
        if celsius >= hotAt { return danger(dark: dark) }
        if celsius >= 70 { return warning(dark: dark) }
        return accent
    }
}

enum PanelTheme {
    static let width: CGFloat = 380
    static let height: CGFloat = 590
    static let inset: CGFloat = 14
    static let padding: CGFloat = 10
    static let gap: CGFloat = 8
    static let radius: CGFloat = 10
    static let barHeight: CGFloat = 48
    static let number = Font.system(size: 30, weight: .semibold, design: .rounded)
    static let metric = Font.system(size: 22, weight: .semibold, design: .rounded)
    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 12)
    static let label = Font.system(size: 11)
    static let labelStrong = Font.system(size: 11, weight: .semibold)
    static let detail = Font.system(size: 10)
    static let small = Font.system(size: 9)
}

struct PanelCard: ViewModifier {
    var hero = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: PanelTheme.radius)
        content
            .background {
                outline.fill(Palette.card)
                if hero, !opaque {
                    outline.fill(LinearGradient(colors: [Palette.accent.opacity(0.14), .clear],
                                                startPoint: .topTrailing, endPoint: .bottomLeading))
                }
            }
            .overlay { outline.strokeBorder(contrast == .increased ? .secondary : Palette.line) }
    }
}

struct PanelHeader<Leading: View, Trailing: View>: View {
    let title: String
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ZStack {
            Label(title, systemImage: "waveform.path")
                .font(PanelTheme.title)
                .labelStyle(PanelTitleLabelStyle())
                .accessibilityAddTraits(.isHeader)
            HStack {
                leading()
                Spacer(minLength: 0)
                trailing()
            }
        }
        .padding(.horizontal, PanelTheme.inset)
        .frame(height: PanelTheme.barHeight)
        .background(Palette.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }
    }
}

private struct PanelTitleLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.foregroundStyle(Palette.accent).accessibilityHidden(true)
            configuration.title
        }
    }
}

struct PanelBack: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "chevron.left")
                .font(PanelTheme.labelStrong)
                .foregroundStyle(Palette.accent)
                .frame(minHeight: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct PanelFooter: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, PanelTheme.inset)
            .frame(minHeight: PanelTheme.barHeight)
            .background(Palette.chrome)
            .overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
    }
}

struct PanelBadge: View {
    let label: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(label, systemImage: symbol)
            .font(PanelTheme.labelStrong)
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(tint.opacity(Palette.pillFill), in: Capsule())
    }
}

struct PanelRing: View {
    let symbol: String
    var progress: Double? = nil
    var active = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().strokeBorder(Palette.track, lineWidth: 4)
            if active, !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                    let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    arc(0.27).rotationEffect(.degrees(turn * 360))
                }
            } else if let progress {
                arc(min(1, max(0, progress)))
            } else {
                arc(0.27)
            }
            Image(systemName: symbol).font(.system(size: 22, weight: .medium))
                .foregroundStyle(Palette.accent)
        }
        .frame(width: 55, height: 55)
        .accessibilityHidden(true)
    }

    private func arc(_ progress: Double) -> some View {
        Circle().trim(from: 0, to: progress)
            .stroke(Palette.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .padding(2)
    }
}
