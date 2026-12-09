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
    var expanded = false
    var close: () -> Void
    @State private var confirmQuit: CleanProcessRecord?
    @State private var confirmDistribution: CleanSecurityItem?
    @State private var confirmPreference: (CleanPreferenceKey, CleanPreferenceValue)?
    @State private var confirmRestore = false

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    hero
                    if let notice = session.notice { row("Review status", notice, symbol: "exclamationmark.circle") }
                    content
                }
                .padding(PanelTheme.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page)
            footer
        }
        .frame(minWidth: PanelTheme.width, maxWidth: expanded ? .infinity : PanelTheme.width)
        .frame(maxHeight: expanded ? .infinity : PanelTheme.height)
        .background(Palette.background)
        .font(PanelTheme.body)
        .tint(Palette.accent)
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
        PanelHeader(title: page.rawValue) {
            PanelBack(title: page == .overview ? "Clean" : "Back") {
                if page == .overview { close() } else { page = .overview }
            }
        } trailing: {
            EmptyView()
        }
    }

    private var hero: some View {
        HStack(spacing: PanelTheme.gap) {
            VStack(alignment: .leading, spacing: 5) {
                Text(heroTitle).font(PanelTheme.title)
                Text(page.detail).font(PanelTheme.label).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            PanelRing(symbol: page.symbol, active: session.pageInProgress == page)
        }
        .padding(PanelTheme.padding)
        .modifier(PanelCard(hero: true))
    }

    private var heroTitle: String {
        switch page {
        case .overview: return "On-demand reviews"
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
                    .foregroundStyle(Palette.accent)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(destination.rawValue).font(PanelTheme.labelStrong)
            Text(destination.detail).font(PanelTheme.label).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(PanelTheme.padding)
        .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
        .modifier(PanelCard())
        .contentShape(RoundedRectangle(cornerRadius: PanelTheme.radius))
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
                    .font(PanelTheme.detail)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 7)
                } label: {
                    rowContents(item.label, "\(item.scope.rawValue) · \(item.signing.rawValue)", symbol: "app")
                }
                .padding(PanelTheme.padding)
                .modifier(PanelCard())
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
                .padding(PanelTheme.padding)
                .modifier(PanelCard())
            }
            Text("Process measurements can include shared memory. Quitting an app may change pressure and swap after a delay.")
                .font(PanelTheme.detail).foregroundStyle(.secondary)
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
            .padding(PanelTheme.padding)
            .modifier(PanelCard())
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
                Text("Reviewing").font(PanelTheme.body)
                Spacer()
                Button("Cancel") { session.cancelReview() }.keyboardShortcut(.cancelAction)
            } else {
                switch page {
                case .overview:
                    Label("Reviews run on request", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary).font(PanelTheme.detail)
                    Spacer()
                case .updates:
                    Spacer()
                    Button("Open App Store") { NSWorkspace.shared.open(CleanUpdateInventory.appStoreUpdates) }
                        .buttonStyle(.borderedProminent).tint(Palette.accent)
                default:
                    Spacer()
                    Button("Refresh review") { session.refresh(page) }
                        .buttonStyle(.borderedProminent).tint(Palette.accent)
                        .disabled(session.pageInProgress != nil)
                }
            }
        }
        .modifier(PanelFooter())
    }

    private func rowContents(_ title: String, _ detail: String, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.accent)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(PanelTheme.labelStrong)
                Text(detail).font(PanelTheme.label).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func row(_ title: String, _ detail: String, symbol: String) -> some View {
        rowContents(title, detail, symbol: symbol).padding(PanelTheme.padding)
            .modifier(PanelCard())
    }

    private func linkRow(_ title: String, _ detail: String, symbol: String, url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: {
            HStack {
                rowContents(title, detail, symbol: symbol)
                Image(systemName: "arrow.up.right").font(PanelTheme.detail).accessibilityHidden(true)
            }
            .padding(PanelTheme.padding)
            .frame(minHeight: 44)
            .modifier(PanelCard())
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
