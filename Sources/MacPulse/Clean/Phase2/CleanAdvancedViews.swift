import AppKit
import MacPulseCore
import SwiftUI

enum CleanAdvancedPage: String, CaseIterable, Identifiable {
    case overview = "Advanced tools"
    case security = "Security Review"
    case memory = "Memory"
    case browsers = "Browser privacy"
    case updates = "App updates"
    case preferences = "Finder & Dock"
    case diagnostics = "Diagnostics"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .overview: return "sparkles"
        case .security: return "checkmark.shield"
        case .memory: return "memorychip"
        case .browsers: return "globe"
        case .updates: return "arrow.triangle.2.circlepath"
        case .preferences: return "switch.2"
        case .diagnostics: return "waveform.path.ecg"
        }
    }

    var detail: String {
        switch self {
        case .overview: return "Inspect security, memory and storage from one place."
        case .security: return "Apple protection updates, signing and startup items."
        case .memory: return "Current pressure, swap and the heaviest processes."
        case .browsers: return "Profile coverage and browser-owned privacy controls."
        case .updates: return "Check the original update source for each app."
        case .preferences: return "Review two reversible system preferences."
        case .diagnostics: return "Disk, battery, local listeners and installed packages."
        }
    }
}

/// The Phase 1 host retains the session and supplies its Clean back action.
@MainActor
struct CleanAdvancedViews: View {
    @ObservedObject var session: CleanAdvancedSession
    @State var page: CleanAdvancedPage = .overview
    var close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmQuit: CleanProcessRecord?
    @State private var confirmDistribution: CleanSecurityItem?
    @State private var confirmPreference: (CleanPreferenceKey, CleanPreferenceValue)?
    @State private var confirmRestore = false

    private var palette: CleanAdvancedPalette { .init(dark: scheme == .dark, increasedContrast: contrast == .increased) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    hero
                    if let notice = session.notice { row("Review status", notice, symbol: "exclamationmark.circle") }
                    content
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page)
            footer
        }
        .frame(width: 380)
        .frame(maxHeight: 590)
        .background(palette.background)
        .foregroundStyle(palette.text)
        .font(.body)
        .alert("Quit \(confirmQuit?.name ?? "app")?", isPresented: presented({ confirmQuit = nil }, get: { confirmQuit != nil })) {
            Button("Quit app", role: .destructive) {
                if let item = confirmQuit { Task { await session.quit(item) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(CleanProcessControl.quit.confirmation)
        }
        .alert("Check app distribution?", isPresented: presented({ confirmDistribution = nil }, get: { confirmDistribution != nil })) {
            Button("Check signature policy") {
                if let item = confirmDistribution { session.verify(item) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("macOS may contact Apple to assess \(confirmDistribution?.label ?? "this app"). The app stays closed if it is currently closed.")
        }
        .alert("Change this preference?", isPresented: presented({ confirmPreference = nil }, get: { confirmPreference != nil })) {
            Button("Apply change") {
                if let (key, prior) = confirmPreference { Task { await session.change(key, prior: prior, enabled: prior != .on) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("MacPulse records the original value for Restore. Finder or Dock might apply the setting after the next sign-in.")
        }
        .alert("Restore the original preference?", isPresented: $confirmRestore) {
            Button("Restore") { Task { await session.restorePreference() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restore applies only if the preference still matches the value MacPulse set.")
        }
    }

    private func presented(_ clear: @escaping () -> Void, get: @escaping () -> Bool) -> Binding<Bool> {
        Binding(get: get, set: { visible in if !visible { clear() } })
    }

    private var header: some View {
        HStack {
            Button {
                if page == .overview { close() } else { page = .overview }
            } label: {
                Label(page == .overview ? "Clean" : "Advanced", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(page.rawValue).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Image(systemName: page.symbol).foregroundStyle(palette.accent).accessibilityHidden(true)
                .frame(width: 28)
        }
        .padding(.horizontal, 14)
        .background(palette.bar)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
    }

    private var hero: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(heroTitle).font(.system(size: 26, weight: .semibold, design: .rounded))
                    .fixedSize(horizontal: false, vertical: true)
                Text(page.detail).font(.callout).foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CleanAdvancedRing(symbol: page.symbol, active: session.pageInProgress == page,
                              animated: !reduceMotion, palette: palette)
                .accessibilityHidden(true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 122)
        .background {
            RoundedRectangle(cornerRadius: 16).fill(palette.hero)
            CleanCircuitArt().stroke(palette.accent.opacity(0.19), lineWidth: 1)
                .frame(width: 216)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.border) }
    }

    private var heroTitle: String {
        switch page {
        case .overview: return "MacPulse Clean"
        case .security:
            return session.security.map { "\($0.items.count) items reviewed" } ?? "Protection on this Mac"
        case .memory:
            return session.memory.map { pressure($0.pressure) } ?? "Memory pressure"
        case .browsers: return "Browser data"
        case .updates: return "Update sources"
        case .preferences: return "System preferences"
        case .diagnostics: return "System measurements"
        }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .overview:
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 8) {
                ForEach(CleanAdvancedPage.allCases.filter { $0 != .overview }) { destination in
                    Button { page = destination } label: { tile(destination) }.buttonStyle(.plain)
                }
            }
        case .security: securityContent
        case .memory: memoryContent
        case .browsers: browserContent
        case .updates: updatesContent
        case .preferences: preferencesContent
        case .diagnostics: diagnosticsContent
        }
    }

    private func tile(_ destination: CleanAdvancedPage) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Image(systemName: destination.symbol).font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.accent)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.secondary)
            }
            Text(destination.rawValue).font(.system(size: 13, weight: .semibold))
            Text(destination.detail).font(.system(size: 11)).foregroundStyle(palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 12).fill(palette.card)
            RadialGradient(colors: [palette.accent.opacity(0.15), .clear], center: .topTrailing,
                           startRadius: 2, endRadius: 95)
            CleanCircuitArt().stroke(palette.accent.opacity(0.14), lineWidth: 1)
                .frame(width: 78, height: 60)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border) }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var securityContent: some View {
        if let review = session.security {
            product("XProtect", review.xprotect)
            product("XProtect Remediator", review.remediator)
            row("Review scope", review.partial ? "Some local evidence was unavailable." :
                "macOS build \(review.osBuild ?? "unavailable"). Installed versions and observed evidence are shown below.",
                symbol: "info.circle")
            ForEach(review.items.sorted { securityRank($0) < securityRank($1) }) { item in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        if let team = item.team { Text("Signing team \(team)") }
                        Text(item.quarantinePresent.map { $0 ? "Quarantine attribute present" : "Quarantine attribute absent" }
                             ?? "Quarantine attribute unavailable")
                        Text((session.assessment[item.id] ?? item.notarization).rawValue)
                        if !item.requestedCapabilities.isEmpty {
                            Text("Requested entitlements: \(item.requestedCapabilities.joined(separator: ", "))")
                            Text("Actual permissions appear in Privacy & Security.")
                        }
                        if item.scope == .app, item.location != nil {
                            Button("Check distribution policy…") { confirmDistribution = item }
                                .disabled(session.pageInProgress != nil)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(palette.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 7)
                } label: {
                    rowContents(item.label, "\(item.scope.rawValue) · \(item.signing.rawValue)", symbol: "app")
                }
                .padding(9)
                .background(palette.card, in: RoundedRectangle(cornerRadius: 10))
            }
        } else {
            row("Apple protection and installed apps", "Review local definitions, receipts and startup items on demand.",
                symbol: "shield.lefthalf.filled")
        }
        linkRow("Software Update", "Check for macOS and Apple security updates.", symbol: "gearshape",
                url: URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!)
        linkRow("Login Items & Extensions", "Manage startup items in System Settings.", symbol: "rectangle.portrait.and.arrow.right",
                url: URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
    }

    private func securityRank(_ item: CleanSecurityItem) -> Int {
        switch item.signing {
        case .invalid, .unsigned: return 0
        case .adHoc, .unknown: return 1
        case .developer, .apple: return 2
        }
    }

    private func product(_ title: String, _ product: CleanSecurityProduct) -> some View {
        let version = product.commandVersion ?? product.bundleVersion
        let evidence = product.lastEvidence?.formatted(.dateTime.month(.abbreviated).day().year())
        var fields: [String] = [version.map { "Version \($0)" } ?? "Installed version unavailable"]
        if let evidence { fields.append("Evidence \(evidence)") }
        if let receipt = product.receiptVersion { fields.append("Receipt \(receipt)") }
        return row(title, fields.joined(separator: " · "), symbol: "checkmark.shield")
    }

    @ViewBuilder private var memoryContent: some View {
        if let memory = session.memory {
            let swap = memory.swapBytes.flatMap { Int64(exactly: $0) }
            row("Swap in use", displayBytes(swap), symbol: "internaldrive")
            if memory.hasActiveSlot != false {
                row("Workload protection", memory.hasActiveSlot == true ? "A workload slot is active. App quitting is paused." :
                    "Workload slot status is unavailable.", symbol: "lock.shield")
            }
            ForEach(memory.processes) { process in
                HStack {
                    rowContents(process.name, "\(displayBytes(Int64(exactly: process.bytes))) · \(process.memoryKind.rawValue)",
                                symbol: "memorychip")
                    if session.processActions != nil, process.isUserApplication, !process.isExcluded, memory.hasActiveSlot == false {
                        Button("Quit…") { confirmQuit = process }
                            .accessibilityLabel("Quit \(process.name)")
                    }
                }
                .padding(9)
                .background(palette.card, in: RoundedRectangle(cornerRadius: 10))
            }
            Text("Process measurements can include shared memory. Quitting an app may change pressure and swap after a delay.")
                .font(.caption).foregroundStyle(palette.secondary)
        } else {
            row("Measure current conditions", "Refresh to see process footprints and available swap readings.", symbol: "gauge.with.dots.needle.50percent")
        }
    }

    @ViewBuilder private var browserContent: some View {
        ForEach(CleanBrowser.allCases) { browser in
            let preview = session.browsers?.first(where: { $0.browser == browser })
            let detail = preview.map { value in
                let profiles = value.profileCount == 1 ? "1 profile" : "\(value.profileCount) profiles"
                return [profiles, "Cache \(displayBytes(value.cacheBytes))", "History \(displayBytes(value.historyBytes))",
                        value.partial ? "Partial coverage" : "Size preview"].joined(separator: " · ")
            } ?? "Refresh to measure accessible profile metadata."
            row(browser.title, detail, symbol: "globe")
        }
        row("Clear browser data", "Use each browser’s privacy settings to choose what to clear. Profile cleanup inside MacPulse requires a verified offline lock.",
            symbol: "lock.shield")
        linkRow("Chrome privacy help", "Find the Delete browsing data control.", symbol: "arrow.up.right",
                url: URL(string: "https://support.google.com/chrome/answer/2392709")!)
        linkRow("Firefox privacy help", "Find the Clear Recent History control.", symbol: "arrow.up.right",
                url: URL(string: "https://support.mozilla.org/kb/delete-browsing-search-download-history-firefox")!)
        linkRow("Safari privacy help", "Find the Clear History control.", symbol: "arrow.up.right",
                url: URL(string: "https://support.apple.com/guide/safari/clear-your-browsing-history-sfri47acf5d6/mac")!)
    }

    private var updatesContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            linkRow("App Store Updates", "Review apps installed through the App Store.",
                    symbol: "app.badge", url: CleanUpdateInventory.appStoreUpdates)
            row("Direct downloads", "Use the app’s Check for Updates menu or its approved vendor feed.",
                symbol: "arrow.triangle.2.circlepath")
            row("Homebrew apps and tools", "Use the installed tool’s update channel and keep any version pins.",
                symbol: "shippingbox")
        }
    }

    @ViewBuilder private var preferencesContent: some View {
        ForEach(CleanPreferenceKey.allCases) { key in
            let value = session.preferences[key]
            HStack {
                rowContents(key.title, value.map(preferenceLabel) ?? "Read when requested", symbol: key == .dockAutohide ? "dock.rectangle" : "folder")
                if let value, session.preferenceActions != nil {
                    Button(value == .on ? "Turn off…" : "Turn on…") { confirmPreference = (key, value) }
                }
            }
            .padding(10)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 10))
        }
        if session.undoPreference != nil {
            Button("Restore original preference…") { confirmRestore = true }
                .buttonStyle(.bordered)
        }
        linkRow("Desktop & Dock settings", "Review controls provided by macOS.", symbol: "gearshape",
                url: URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension")!)
    }

    @ViewBuilder private var diagnosticsContent: some View {
        if let disk = session.disk {
            row("Startup disk", "\(displayBytes(disk.space?.freeBytes)) available · SMART \(disk.smartStatus ?? "unavailable")",
                symbol: "internaldrive")
            row("Snapshots", "APFS \(show(disk.snapshotCount)) · Time Machine \(show(disk.timeMachineSnapshotCount))",
                symbol: "clock.arrow.circlepath")
        }
        if let battery = session.battery {
            row("Battery", battery.percent.map { "\($0)% · " + (battery.charging == true ? "Charging" : "Charge state available") }
                ?? "Unavailable", symbol: "battery.75percent")
        }
        if let discovery = session.discovery {
            row("Installed packages", "Receipts \(show(discovery.installerReceipts)) · Homebrew \(show(discovery.brewInstallations)) · Extensions \(show(discovery.systemExtensions))",
                symbol: "shippingbox")
        }
        if let ports = session.ports {
            row("Local listeners", "\(ports.count) observed", symbol: "network")
        }
        row("Disk verification and repair", "Choose the volume in Disk Utility and review First Aid before running it.",
            symbol: "wrench.and.screwdriver")
        linkRow("Open Disk Utility", "View mounted storage and volume controls.", symbol: "internaldrive",
                url: URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app"))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if session.pageInProgress == page {
                ProgressView().controlSize(.small).accessibilityLabel("Review in progress")
                Text("Reviewing").font(.callout)
                Spacer()
                Button("Cancel") { session.cancelReview() }.keyboardShortcut(.cancelAction)
            } else {
                switch page {
                case .overview:
                    Label("Reviews run on request", systemImage: "checkmark.circle")
                        .foregroundStyle(palette.secondary).font(.caption)
                    Spacer()
                case .updates:
                    Spacer()
                    Button("Open App Store") { NSWorkspace.shared.open(CleanUpdateInventory.appStoreUpdates) }
                        .buttonStyle(.borderedProminent).tint(palette.action)
                default:
                    Spacer()
                    Button("Refresh review") { session.refresh(page) }
                        .buttonStyle(.borderedProminent).tint(palette.action)
                        .disabled(session.pageInProgress != nil)
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 14)
        .padding(.vertical, 3)
        .background(palette.bar)
        .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 1) }
    }

    private func rowContents(_ title: String, _ detail: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(palette.accent)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 11)).foregroundStyle(palette.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ title: String, _ detail: String, symbol: String) -> some View {
        rowContents(title, detail, symbol: symbol).padding(10)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border) }
    }

    private func linkRow(_ title: String, _ detail: String, symbol: String, url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack {
                rowContents(title, detail, symbol: symbol)
                Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
            }
            .padding(10)
            .frame(minHeight: 44)
            .background(palette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.border) }
        }
        .buttonStyle(.plain)
    }

    private func displayBytes(_ value: Int64?) -> String {
        value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .memory) } ?? "Unavailable"
    }

    private func show(_ value: Int?) -> String { value.map(String.init) ?? "unavailable" }

    private func preferenceLabel(_ value: CleanPreferenceValue) -> String {
        switch value {
        case .absent: return "Uses the system default"
        case .off: return "Off"
        case .on: return "On"
        }
    }

    private func pressure(_ level: Int?) -> String {
        switch level {
        case 0: return "Normal pressure"
        case 1: return "Elevated pressure"
        case 2, 4: return "High pressure"
        default: return "Pressure unavailable"
        }
    }
}

private struct CleanAdvancedPalette {
    let dark: Bool
    let increasedContrast: Bool

    var background: Color { dark ? rgb(0x151525) : rgb(0xf6f4fc) }
    var bar: Color { dark ? rgb(0x19182b) : rgb(0xfcfbff) }
    var card: Color { dark ? rgb(0x20223a) : .white }
    var border: Color {
        if increasedContrast { return dark ? rgb(0x8a84a9) : rgb(0x736885) }
        return dark ? rgb(0x383752) : rgb(0xd9d5ea)
    }
    var text: Color { dark ? rgb(0xf6f4ff) : rgb(0x201a32) }
    var secondary: Color { dark ? rgb(0xc2bcd9) : rgb(0x514966) }
    var accent: Color { dark ? rgb(0xc9a5ff) : rgb(0x6334b8) }
    var teal: Color { dark ? rgb(0x6adcce) : rgb(0x007d72) }
    var action: Color { dark ? rgb(0x6745c7) : rgb(0x5130ac) }

    var hero: LinearGradient {
        LinearGradient(colors: dark ? [rgb(0x322657), rgb(0x1b2543)] : [rgb(0xe5d9ff), rgb(0xe0eeff)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
}

private struct CleanCircuitArt: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for index in 0..<5 {
            let y = rect.height * (0.15 + CGFloat(index) * 0.18)
            let offset = CGFloat(index % 3) * rect.width * 0.15
            path.move(to: CGPoint(x: rect.maxX, y: y))
            path.addLine(to: CGPoint(x: rect.width * 0.62 - offset, y: y))
            path.addLine(to: CGPoint(x: rect.width * 0.50 - offset, y: y + rect.height * 0.14))
            let end = CGPoint(x: rect.width * 0.30 - offset, y: y + rect.height * 0.14)
            path.addLine(to: end)
            path.addEllipse(in: CGRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4))
        }
        return path
    }
}

private struct CleanAdvancedRing: View {
    let symbol: String
    let active: Bool
    let animated: Bool
    let palette: CleanAdvancedPalette

    var body: some View {
        Group {
            if active && animated {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    ring(angle: context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35) * 360 / 1.35)
                }
            } else {
                ring(angle: -45)
            }
        }
        .frame(width: 86, height: 86)
    }

    private func ring(angle: Double) -> some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [palette.accent.opacity(0.29), .clear], center: .center,
                                         startRadius: 10, endRadius: 47))
            Circle().strokeBorder(palette.accent.opacity(0.20), lineWidth: 6)
            Circle().trim(from: 0, to: active ? 0.26 : 0.71)
                .stroke(AngularGradient(colors: [palette.teal, palette.accent, palette.teal], center: .center),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(angle))
                .padding(4)
                .shadow(color: palette.accent.opacity(0.56), radius: 6)
            Image(systemName: symbol).font(.system(size: 28, weight: .semibold)).foregroundStyle(palette.accent)
        }
    }
}
