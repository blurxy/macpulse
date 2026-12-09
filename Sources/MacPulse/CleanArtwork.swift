import MacPulseCore
import SwiftUI

struct CleanColors {
    let dark: Bool
    let highContrast: Bool
    let opaque: Bool

    var background: Color { color(0x151525, 0xf6f4fc) }
    var chrome: Color { color(0x19182b, 0xfcfbff) }
    var panel: Color { color(0x20223a, 0xffffff) }
    var line: Color { highContrast ? quiet : color(0x49446b, 0xc8bfdf) }
    var ink: Color { color(0xf6f4ff, 0x201a32) }
    var quiet: Color { color(0xc2bcd9, 0x514966) }
    var violet: Color { color(0xc9a5ff, 0x6334b8) }
    var teal: Color { color(0x6adccf, 0x006e66) }
    var amber: Color { color(0xffcd8c, 0x784300) }
    var rose: Color { color(0xffa5b5, 0x9e2344) }
    var track: Color { color(0x494467, 0xc7c1da) }
    var mapped: Color { color(0x9584cf, 0x705ab8) }
    var action: LinearGradient {
        LinearGradient(colors: [color(0x713fc8, 0x6335bc), color(0x4939ad, 0x403496)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var hero: LinearGradient {
        LinearGradient(stops: [
            .init(color: color(0x452577, 0xe9d7ff), location: 0),
            .init(color: color(0x2b2153, 0xe7e0ff), location: 0.52),
            .init(color: color(0x16355b, 0xd1ecff), location: 1)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func accent(_ category: CleanCategory) -> Color {
        switch category {
        case .aiModels: return violet
        case .developer: return teal
        case .appLeftovers: return color(0x91b5ff, 0x315bb1)
        case .systemData: return color(0xffbd84, 0x8c4400)
        }
    }

    func color(_ darkValue: UInt32, _ lightValue: UInt32) -> Color {
        Color(rgb: dark ? darkValue : lightValue)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xff) / 255, green: Double((rgb >> 8) & 0xff) / 255,
                  blue: Double(rgb & 0xff) / 255)
    }
}

extension CleanCategory {
    var symbol: String {
        switch self {
        case .aiModels: return "cpu"
        case .developer: return "chevron.left.forwardslash.chevron.right"
        case .appLeftovers: return "square.stack.3d.up"
        case .systemData: return "gearshape.2"
        }
    }
}

struct CleanCircuit: View {
    let color: Color

    var body: some View {
        Canvas { graphic, size in
            let traces: [[(CGFloat, CGFloat)]] = [
                [(0.02, 0.18), (0.31, 0.18), (0.46, 0.34), (0.71, 0.34), (0.83, 0.18), (0.98, 0.18)],
                [(0.18, 0.02), (0.43, 0.02), (0.55, 0.15), (0.72, 0.15), (0.81, 0.04)],
                [(0.17, 0.83), (0.37, 0.83), (0.52, 0.64), (0.81, 0.64), (0.97, 0.79)],
                [(0.38, 0.99), (0.49, 0.89), (0.68, 0.89), (0.78, 0.98)],
                [(0.02, 0.55), (0.18, 0.55), (0.31, 0.66), (0.45, 0.66)]
            ]
            for points in traces {
                let anchors = points.map { CGPoint(x: size.width * $0.0, y: size.height * $0.1) }
                let path = Path { path in path.addLines(anchors) }
                graphic.stroke(path, with: .color(color.opacity(0.7)), lineWidth: 0.7)
                for endpoint in [anchors.first, anchors.last].compactMap({ $0 }) {
                    let circle = Path(ellipseIn: CGRect(x: endpoint.x - 2.5, y: endpoint.y - 2.5, width: 5, height: 5))
                    graphic.stroke(circle, with: .color(color), lineWidth: 0.9)
                }
            }
            var dots = Path()
            for row in 0..<5 {
                for col in 0..<8 {
                    let x = size.width * (0.50 + CGFloat(col) * 0.066)
                    let y = size.height * (0.32 + CGFloat(row) * 0.1)
                    dots.addEllipse(in: .init(x: x, y: y, width: 1.4, height: 1.4))
                }
            }
            graphic.fill(dots, with: .color(color.opacity(0.5)))
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct CleanCategoryArt: View {
    let category: CleanCategory
    let colors: CleanColors

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [colors.accent(category).opacity(0.48), .clear],
                                     center: .center, startRadius: 5, endRadius: 45))
            CleanCircuit(color: colors.accent(category).opacity(0.60))
                .rotationEffect(.degrees(-12))
            RoundedRectangle(cornerRadius: 13)
                .fill(LinearGradient(colors: [colors.accent(category).opacity(0.28), colors.panel.opacity(0.84)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(colors.accent(category).opacity(0.75)) }
                .frame(width: 39, height: 39)
                .rotationEffect(.degrees(-13))
                .shadow(color: colors.accent(category).opacity(colors.opaque ? 0 : 0.40), radius: 11)
            Image(systemName: category.symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(colors.accent(category))
                .rotationEffect(.degrees(-13))
        }
        .frame(width: 80, height: 68)
        .accessibilityHidden(true)
    }
}

struct CleanStorageRing: View {
    let colors: CleanColors
    let total: Int64?
    let free: Int64?
    let mapped: Int64
    let candidate: Int64
    var animated = false

    var body: some View {
        ZStack {
            Circle().stroke(colors.track, lineWidth: 8)
            if let total, total > 0, let free {
                let available = fraction(free, total: total)
                let mapped = min(1 - available, fraction(mapped, total: total))
                let reclaim = min(mapped, fraction(candidate, total: total))
                ring(0, 1 - available, colors.color(0x7563a7, 0x9587b8))
                ring(max(0, 1 - available - mapped), 1 - available, colors.mapped)
                ring(max(0, 1 - available - reclaim), 1 - available, colors.violet)
                ring(1 - available, 1, colors.teal)
            }
            if animated {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                    let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35) / 1.35
                    Circle().trim(from: 0, to: 0.36)
                        .stroke(AngularGradient(colors: [colors.violet.opacity(0.14), colors.violet, colors.teal, colors.teal],
                                                center: .center),
                                style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(turn * 360))
                        .shadow(color: colors.violet.opacity(0.55), radius: 7)
                }
            }
            Circle().strokeBorder(colors.ink.opacity(0.12)).padding(11)
            Image(systemName: "internaldrive")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(colors.ink)
        }
        .padding(5)
        .background(Circle().fill(RadialGradient(colors: [colors.violet.opacity(0.22), .clear],
                                                center: .center, startRadius: 8, endRadius: 58)))
        .accessibilityHidden(true)
    }

    private func fraction(_ bytes: Int64, total: Int64) -> Double {
        max(0, min(1, Double(bytes) / Double(total)))
    }

    private func ring(_ from: Double, _ to: Double, _ color: Color) -> some View {
        Circle().trim(from: from, to: to).stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .butt))
            .rotationEffect(.degrees(-90))
    }
}

struct CleanScanOrb: View {
    let colors: CleanColors
    let reducedMotion: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if reducedMotion || colors.opaque {
                    orb
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 24)) { context in
                        let cycle = context.date.timeIntervalSinceReferenceDate / 2.8 * .pi * 2
                        orb.scaleEffect(0.995 + sin(cycle) * 0.035)
                    }
                }
                VStack(spacing: 5) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 29, weight: .medium))
                    Text("Scan").font(.system(size: 15, weight: .bold))
                }
                .foregroundStyle(.white)
            }
            .frame(width: 112, height: 112)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Scan storage")
        .keyboardShortcut(.defaultAction)
    }

    private var orb: some View {
        ZStack {
            Circle().fill(.white.opacity(0.14)).padding(-8)
            Circle().fill(colors.action)
            Circle().fill(RadialGradient(colors: [.white.opacity(0.35), .clear],
                                        center: .topLeading, startRadius: 0, endRadius: 107))
            Circle().strokeBorder(.white.opacity(0.66), lineWidth: 1)
            Circle().strokeBorder(.white.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [2, 4])).padding(5)
        }
        .shadow(color: colors.violet.opacity(colors.opaque ? 0 : 0.55), radius: 18, x: 0, y: 5)
    }
}
