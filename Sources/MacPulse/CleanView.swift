import AppKit
import MacPulseCore
import SwiftUI

struct CleanPopover: View {
    @ObservedObject var session: CleanSession
    let live: LivePanel
    let goLive: () -> Void
    let expand: () -> Void

    var body: some View {
        if session.panelActive {
            CleanView(session: session, goLive: goLive, expand: expand)
        } else {
            live
        }
    }
}

struct CleanView: View {
    @ObservedObject var session: CleanSession
    var expanded = false
    var goLive: () -> Void
    var expand: () -> Void
    var renderingFixture = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @AccessibilityFocusState private var warningFocused: Bool

    private var colors: CleanColors { .init(dark: scheme == .dark, highContrast: contrast == .increased, opaque: opaque) }
    private var snapshot: ScanSnapshot? { session.snapshot }
    private var animationDisabled: Bool { reducedMotion || renderingFixture }
    private var onOverview: Bool { session.page == .overview }
    private var isWorking: Bool { onOverview && [.scanning, .cleaning].contains(session.phase) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(colors.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let message = session.message { notice(message, error: session.phase == .error) }
                    if session.loadingDetail && !onOverview { ProgressView().controlSize(.small) }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            if showsFooter {
                Rectangle().fill(colors.line).frame(height: 1)
                footer
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(colors.ink)
        .background(colors.background)
        .onExitCommand {
            if isWorking { session.stop() }
            else if !onOverview || session.phase == .review { session.homePage() }
            else { goLive() }
        }
        .sheet(item: $session.confirmation) { request in
            VStack(alignment: .leading, spacing: 16) {
                Text(request.title).font(.headline)
                ScrollView {
                    Text(session.confirmationText(request))
                        .foregroundStyle(colors.quiet)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(idealHeight: 100, maxHeight: 232)
                HStack {
                    Spacer()
                    Button("Cancel") { session.confirmation = nil }.keyboardShortcut(.cancelAction)
                    Button(request.actionTitle) { session.confirm(request) }
                        .buttonStyle(.borderedProminent).tint(colors.violet)
                }
            }
            .padding(22)
            .frame(width: 380)
            .background(colors.chrome)
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .error { warningFocused = true }
            if !renderingFixture, [.results, .done, .error].contains(phase) {
                let spoken = phase == .results ? "Scan results" : phase == .done ? "Clean operation finished" : "Clean needs attention"
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: spoken, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
    }

    private var header: some View {
        HStack {
            Group {
                if onOverview && session.phase != .review {
                    if !expanded { quietButton("Live", symbol: "chevron.left", action: goLive) }
                } else {
                    quietButton("Back", symbol: "chevron.left") { session.homePage() }
                }
            }
            .frame(width: 76, alignment: .leading)
            Spacer(minLength: 0)
            Label("Clean", systemImage: "sparkle")
                .font(.system(size: 17, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(colors.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Group {
                if !expanded {
                    Button(action: expand) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.quiet)
                    .accessibilityLabel("Open Clean in a larger window")
                    .help("Open Clean in a larger window")
                }
            }
            .frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .background(colors.chrome)
    }

    @ViewBuilder private var content: some View {
        switch session.page {
        case .overview:
            switch session.phase {
            case .idle: idle
            case .scanning: scanning
            case .results: results
            case .review: review
            case .cleaning: cleaning
            case .done: done
            case .error:
                VStack(alignment: .leading, spacing: 14) {
                    statusTile("Clean needs attention", symbol: "exclamationmark.triangle", tint: colors.rose,
                               detail: "Run a fresh scan to refresh storage measurements.")
                    if snapshot != nil { Button("See previous results") { session.phase = .results } }
                    toolLinks
                }
            }
        case .map: storageMap
        case .uninstall: uninstall
        case .login: login
        case .maintenance: maintenance
        case .activity: activity
        }
    }

    private var idle: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Home storage", systemImage: "internaldrive")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(colors.quiet)
                    Text(bytes(session.disk?.freeBytes))
                        .font(.system(size: 31, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                    Text("Available of \(bytes(session.disk?.totalBytes))").font(.system(size: 11)).foregroundStyle(colors.quiet)
                    Text("Find what is using your space. Review every item before moving it.")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                CleanScanOrb(colors: colors, reducedMotion: animationDisabled) { session.scan() }
            }
            .padding(18)
            .frame(minHeight: 168)
            .modifier(HeroSurface(colors: colors))
            heading("Scan includes")
            categoryGrid(preview: true)
            toolLinks
        }
    }

    private var scanning: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                CleanStorageRing(colors: colors, total: nil, free: nil, mapped: 0, candidate: 0,
                                 animated: !animationDisabled)
                    .frame(width: 100, height: 100)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scanning storage").font(.system(size: 20, weight: .semibold))
                    Text(session.progress?.category.title ?? "Reading disk metadata")
                        .foregroundStyle(colors.quiet)
                    Text("\((session.progress?.entries ?? 0).formatted()) entries checked")
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 158, alignment: .leading)
            .padding(15)
            .modifier(HeroSurface(colors: colors))
            if animationDisabled { ProgressView().controlSize(.small).accessibilityLabel("Scan in progress") }
            Text("MacPulse is looking at local caches, apps and model stores.").foregroundStyle(colors.quiet)
            if let issue = session.progress?.latestIssue { notice(issue.detail, error: false) }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 9) {
            resultsHero
            if session.stale { notice("Previous scan. Scan again before selecting items.", error: false) }
            if let snapshot, snapshot.coverage.partial {
                notice(snapshot.canContinue ? "Partial map. Continue scanning for wider coverage." :
                    "Partial coverage. The storage map lists the areas MacPulse could not inspect.", error: false)
            }
            HStack {
                heading("By category")
                Spacer(minLength: 5)
                quietButton("Storage map", symbol: "chart.pie") { session.browse(.map) }
            }
            categoryGrid(preview: false)
            Label("Trash continues using disk space until you empty it in Finder.",
                  systemImage: "trash")
                .font(.system(size: 11)).foregroundStyle(colors.quiet)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 3)
            toolLinks
        }
    }

    private var resultsHero: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Label("Home storage", systemImage: "internaldrive")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(colors.quiet)
                Text(bytes(snapshot?.candidateBytes))
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .tracking(-1.4)
                    .lineLimit(1)
                    .minimumScaleFactor(0.74)
                    .accessibilityLabel("\(bytes(snapshot?.candidateBytes)) potentially reclaimable")
                Text("Potentially reclaimable").font(.system(size: 13, weight: .semibold))
                Text("\(bytes(snapshot?.volume.disk?.freeBytes)) available now")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(colors.teal)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CleanStorageRing(colors: colors, total: snapshot?.volume.disk?.totalBytes, free: snapshot?.volume.disk?.freeBytes,
                             mapped: snapshot?.volume.mappedBytes ?? 0, candidate: snapshot?.candidateBytes ?? 0)
                .frame(width: 90, height: 90)
        }
        .padding(16)
        .frame(minHeight: 148)
        .modifier(HeroSurface(colors: colors))
    }

    private func categoryGrid(preview: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(CleanCategory.allCases) { category in
                let card = categoryCard(category, preview: preview)
                if preview { card }
                else {
                    Button { session.showReview(category) } label: { card }
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private func categoryCard(_ category: CleanCategory, preview: Bool) -> some View {
        let rows = snapshot?.candidates.filter { $0.category == category } ?? []
        let measured = snapshot?.map.filter { $0.category == category }
            .reduce(0) { $0 + $1.size.allocated }
        let review = rows.filter(\.selectable).count
        return VStack(alignment: .leading, spacing: 5) {
            Text(category.title).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.ink).accessibilityAddTraits(.isHeader)
            if !preview {
                Text(bytes((measured ?? 0) > 0 ? measured : 0))
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(colors.ink)
            }
            Text(preview ? category.scope : review == 0 ? "Mapped · \(rows.count) kept" : "Mapped · \(review) to review")
                .font(.system(size: 11)).foregroundStyle(colors.quiet).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: preview ? 65 : 74, alignment: .leading)
        .padding(.leading, 10).padding(.trailing, preview ? 48 : 53)
        .padding(.vertical, 7)
        .background(alignment: .trailing) { CleanCategoryArt(category: category, colors: colors).padding(.trailing, -9) }
        .background(colors.panel)
        .background(alignment: .trailing) { colors.accent(category) }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(LinearGradient(colors: [colors.accent(category).opacity(0.85), colors.line, colors.line],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var review: some View {
        let rows = snapshot?.candidates.filter { session.category == nil || $0.category == session.category } ?? []
        return VStack(alignment: .leading, spacing: 10) {
            heading(session.category?.title ?? "Review items")
            if !session.writesEnabled, !renderingFixture { notice(CleanRelease.qualificationMessage, error: false) }
            if session.stale { notice("Run a fresh scan before selecting items.", error: false) }
            if let mount = snapshot?.volume.mountPoint {
                Text("Home volume · \(mount)").font(.system(size: 11)).foregroundStyle(colors.quiet)
            }
            if let slots = snapshot?.slotKinds {
                Text(slots.isEmpty ? "No model or build slot held at scan time" :
                    "Active slots · \(slots.map { $0 == .gpuModel ? "Model" : "Build" }.sorted().joined(separator: ", "))")
                    .font(.system(size: 11)).foregroundStyle(colors.quiet)
            }
            if rows.isEmpty { Text("There are no items in this category.").foregroundStyle(colors.quiet) }
            ForEach(rows.sorted { ($0.selectable ? 1 : 0) > ($1.selectable ? 1 : 0) }) { row in candidate(row) }
        }
    }

    private func candidate(_ row: CleanCandidate) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(row.originalPaths, id: \.self) { path in
                    Text(displayPath(path)).textSelection(.enabled).font(.system(size: 11, design: .monospaced))
                }
                Text("\(bytes(row.size.allocated)) allocated · \(bytes(row.size.logical)) logical").font(.system(size: 11))
                if let date = row.modified { Text("Modified \(date.formatted(date: .abbreviated, time: .shortened))").font(.system(size: 11)) }
                Text(row.evidence)
                Text(row.effect)
                if row.selectable { Text("Restore works while the item stays in Trash and its original path is available.") }
                HStack {
                    quietButton("Reveal", symbol: "folder") { session.reveal(row.url) }
                    quietButton("Preview", symbol: "eye") { session.preview(row.url) }
                    if let handoff = row.handoff {
                        Button(handoff.title) { session.handoff(handoff, at: row.url) }.buttonStyle(.link)
                    }
                }
            }
            .foregroundStyle(colors.quiet)
            .padding(.top, 6)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(row.title).fontWeight(.semibold).lineLimit(2)
                    Spacer(minLength: 6)
                    Text(bytes(row.size.allocated)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                }
                Label(row.risk.label + " · " + row.owner, systemImage: riskIcon(row.risk))
                    .font(.system(size: 11)).foregroundStyle(riskColor(row.risk))
                if row.selectable {
                    Toggle("Select \(row.title)", isOn: Binding(
                        get: { session.selection.contains(row.id) },
                        set: { _ in session.toggle(row) }
                    )).toggleStyle(.checkbox).disabled(session.stale)
                }
            }
        }
        .padding(11)
        .modifier(CardSurface(colors: colors))
    }

    private var cleaning: some View {
        let progress = session.operationProgress
        return VStack(alignment: .leading, spacing: 14) {
            statusTile("Moving to Trash", symbol: "trash.fill", tint: colors.violet,
                       detail: progress?.current ?? "Checking the reviewed selection")
            if let progress, progress.count > 0 {
                ProgressView(value: Double(progress.processed), total: Double(progress.count))
                Text("\(progress.processed) of \(progress.count) processed · \(bytes(progress.bytes)) moved")
                    .foregroundStyle(colors.quiet).monospacedDigit()
            } else { ProgressView().controlSize(.small) }
        }
    }

    private var done: some View {
        let operation = session.operation
        return VStack(alignment: .leading, spacing: 12) {
            statusTile("Trash operation finished", symbol: "checkmark.circle.fill", tint: colors.teal,
                       detail: "\(operation?.moved ?? 0) moved · \(operation?.skipped ?? 0) skipped · \(operation?.failed ?? 0) failed")
            metric("Moved to Trash", value: bytes(operation?.bytesTrashed), symbol: "trash")
            metric("Free space change", value: signedBytes(operation?.freeChange), symbol: "internaldrive")
            Text("Trash still uses disk space. Other activity and snapshots can affect the measured change.")
                .foregroundStyle(colors.quiet)
            ForEach(Array((operation?.messages ?? []).enumerated()), id: \.offset) { _, message in notice(message, error: false) }
            if let operation, operation.moved > 0 {
                if session.writesEnabled {
                    Button("Restore this batch") { session.confirmation = .batchRestore(operation.id) }
                }
                Button("Open Trash in Finder") { session.openTrash() }
                Text("Emptying Trash in Finder removes the option to restore these and any other items in Trash.")
                    .font(.system(size: 11)).foregroundStyle(colors.quiet)
            }
        }
    }

    private var storageMap: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Storage map")
            if let volume = snapshot?.volume {
                metric("Available now", value: bytes(volume.disk?.freeBytes), symbol: "internaldrive")
                metric("Visible allocation", value: bytes(volume.mappedBytes), symbol: "chart.pie")
                metric("Unattributed space", value: bytes(volume.unattributedBytes), symbol: "eye.slash")
                metadataLine("Home volume capacity", bytes(volume.disk?.totalBytes))
                metadataLine("Shared container capacity", bytes(volume.containerBytes))
                metadataLine("Potentially available beyond current free", bytes(volume.potentiallyAvailableBytes))
                metadataLine("Visible APFS snapshots", volume.snapshotCount?.formatted() ?? "Unavailable")
                metadataLine("Visible Time Machine snapshots", volume.timeMachineSnapshotCount?.formatted() ?? "Unavailable")
                Text("App data, caches, models, build files, virtual disks and snapshots can contribute to System Data. The remainder includes protected files, filesystem metadata and unmeasured allocation.")
                    .foregroundStyle(colors.quiet)
                Text("This map uses measured locations and differs from the System Data grouping in macOS Settings.")
                    .font(.system(size: 11)).foregroundStyle(colors.quiet)
                ForEach(snapshot?.map ?? []) { row in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(displayPath(row.url)).textSelection(.enabled)
                            Text("\(bytes(row.size.logical)) logical · \(row.entries.formatted()) entries")
                            if row.partial { Text("Partial measurement") }
                            quietButton("Reveal", symbol: "folder") { session.reveal(row.url) }
                        }.font(.system(size: 11)).foregroundStyle(colors.quiet)
                    } label: { metadataLine(row.title, bytes(row.size.allocated)) }
                }
                if let issues = snapshot?.issues, !issues.isEmpty {
                    heading("Coverage")
                    ForEach(issues) { issue in
                        Text(issue.location + "\n" + issue.detail).font(.system(size: 11)).foregroundStyle(colors.quiet)
                    }
                }
            } else { Text("Scan storage to see the map.").foregroundStyle(colors.quiet) }
        }
    }

    private var uninstall: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading(session.uninstall?.app.name ?? "Uninstall apps")
            if let report = session.uninstall {
                quietButton("All apps", symbol: "chevron.left") { session.uninstall = nil; session.selection.removeAll() }
                if !session.writesEnabled { notice(CleanRelease.qualificationMessage, error: false) }
                if !report.matched.isEmpty { heading("Matched items") }
                ForEach(report.matched) { row in candidate(row) }
                ForEach(report.kept, id: \.self) { notice($0, error: false) }
                ForEach(report.external, id: \.self) { notice($0, error: false) }
                ForEach(report.unavailable, id: \.self) { notice("Unavailable · \($0)", error: false) }
                quietButton("Show app in Finder", symbol: "folder") { session.handoff(.vendor, at: report.app.url) }
            } else {
                Text("Choose an app to see its verified leftovers and the data each item contains.").foregroundStyle(colors.quiet)
                ForEach(session.apps) { app in
                    Button { session.inspect(app) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(app.name).fontWeight(.semibold)
                                Text(app.identifier).font(.system(size: 11)).foregroundStyle(colors.quiet)
                            }
                            Spacer()
                            Image(systemName: app.managed ? "lock" : "chevron.right")
                                .foregroundStyle(colors.violet)
                        }.padding(9).modifier(CardSurface(colors: colors))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var login: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading("Login items & background services")
            quietButton("Open Login Items & Extensions", symbol: "gearshape") { session.handoff(.loginItems) }
            if !session.writesEnabled { notice(CleanRelease.qualificationMessage, error: false) }
            ForEach(session.launchItems) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.label).fontWeight(.semibold).textSelection(.enabled)
                    Text([item.scope, item.systemManaged ? "System managed" : nil,
                          item.loaded.map { $0 ? "Loaded" : "Unloaded" },
                          item.disabled.map { $0 ? "Disabled" : "Enabled" }].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(colors.quiet)
                    if let owner = item.owner { Text(owner).font(.system(size: 11)).foregroundStyle(colors.quiet) }
                    if item.controllable {
                        Button(item.disabled == true ? "Enable" : "Disable") { session.confirmation = .service(item) }
                            .disabled(!session.writesEnabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(CardSurface(colors: colors))
            }
        }
    }

    private var maintenance: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading("Maintenance")
            if let result = session.maintenance {
                statusTile(result.outcome.rawValue.capitalized, symbol: "chart.line.uptrend.xyaxis",
                           tint: colors.violet, detail: "Measured over \(result.elapsed.formatted(.number.precision(.fractionLength(1)))) seconds")
                measurement(result.before, title: "Before")
                measurement(result.after, title: "After")
                if let changed = result.observationsChanged { Text(changed ? "Observed values changed." : "Observed values stayed the same.") }
            }
            ForEach(MaintenanceAction.allCases) { action in
                if [.dns, .spotlight, .launchServices, .periodicReview].contains(action) ||
                    session.maintenanceOptions[action]?.enabled == true {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(action.title).fontWeight(.semibold)
                        Text(action.effect).font(.system(size: 11)).foregroundStyle(colors.quiet)
                        if action == .dns, session.maintenanceOptions[action]?.enabled == true {
                            TextField("Optional hostname to measure", text: $session.hostname)
                        }
                        HStack {
                            Button(action == .periodicReview ? "Measure" : "Review action") {
                                session.confirmation = .maintenance(action)
                            }
                            .disabled(session.maintenanceOptions[action]?.enabled != true || session.loadingDetail)
                            if action == .spotlight {
                                Button("Spotlight guidance") { session.handoff(.spotlight) }.buttonStyle(.link)
                            }
                        }
                        if let reason = session.maintenanceOptions[action]?.reason,
                           session.maintenanceOptions[action]?.enabled == false {
                            Text(reason).font(.system(size: 11)).foregroundStyle(colors.quiet)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(CardSurface(colors: colors))
                }
            }
        }
    }

    private func measurement(_ reading: MaintenanceMeasurement, title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            heading(title)
            Text(reading.detail).foregroundStyle(colors.quiet)
            metadataLine("Available", bytes(reading.freeBytes))
            metadataLine("CPU", reading.cpuPercent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "Unavailable")
            metadataLine("Samples", reading.sampleCount.formatted())
            if let count = reading.count { metadataLine("Count", count.formatted()) }
            if let metric = reading.metric { metadataLine("Measurement", metric.formatted(.number.precision(.fractionLength(2)))) }
        }
        .padding(8)
        .modifier(CardSurface(colors: colors))
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Clean activity")
            if session.activity.isEmpty && !session.loadingDetail {
                Text("Scans, reviewed moves and restores will appear here.").foregroundStyle(colors.quiet)
            }
            ForEach(session.activity) { event in
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.name).fontWeight(.semibold)
                    Text(event.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11)).foregroundStyle(colors.quiet)
                    if !event.detail.isEmpty { Text(event.detail).foregroundStyle(colors.quiet) }
                    if event.canRestore {
                        Button("Restore") { session.confirmation = .restore(event) }.disabled(!session.writesEnabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(CardSurface(colors: colors))
            }
        }
    }

    private var toolLinks: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], alignment: .leading, spacing: 0) {
            quietButton("Uninstall apps", symbol: "square.stack.3d.up") { session.browse(.uninstall) }
            quietButton("Login items", symbol: "rectangle.portrait.and.arrow.right") { session.browse(.login) }
            quietButton("Maintenance", symbol: "wrench.and.screwdriver") { session.browse(.maintenance) }
            quietButton("Activity", symbol: "clock.arrow.circlepath") { session.browse(.activity) }
        }
    }

    private var showsFooter: Bool {
        (onOverview && session.phase != .idle) || (session.page == .uninstall && session.uninstall != nil)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if !onOverview || session.phase == .review {
                    Text("\(session.selection.count) selected").fontWeight(.semibold)
                    Text(bytes(session.selectionBytes)).foregroundStyle(colors.quiet)
                } else if session.phase == .results {
                    Text("\(snapshot?.candidates.filter(\.selectable).count ?? 0) items to review").fontWeight(.semibold)
                    if let time = snapshot?.scannedAt { Text("Scanned \(time.formatted(date: .omitted, time: .shortened))").foregroundStyle(colors.quiet) }
                } else if isWorking {
                    Text(session.phase == .scanning ? "Reading storage" : "Selection confirmed").fontWeight(.semibold)
                }
            }
            .font(.system(size: 11))
            Spacer(minLength: 0)
            if !onOverview || session.phase == .review {
                primary("Move to Trash", symbol: "trash") { session.confirmation = .trash }
                    .disabled(session.selection.isEmpty || !session.writesEnabled || session.stale)
            } else {
                switch session.phase {
                case .scanning: primary("Cancel", symbol: "xmark") { session.stop() }
                case .cleaning: primary("Stop", symbol: "stop") { session.stop() }
                case .results:
                    if snapshot?.canContinue == true {
                        Button("Continue") { session.scan(continuing: true) }.buttonStyle(.link)
                    } else {
                        Button("Scan again") { session.scan() }.buttonStyle(.link)
                    }
                    primary("Review items", symbol: "arrow.right") { session.showReview() }
                case .done, .error: primary("Scan again", symbol: "arrow.clockwise") { session.scan() }
                default: EmptyView()
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(minHeight: 60)
        .background(colors.chrome)
    }

    private func primary(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 13)
            .frame(minHeight: 44)
            .foregroundStyle(.white)
            .background(colors.action, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.30)) }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(CleanPrimaryStyle())
    }

    private func quietButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.violet)
                .frame(minHeight: 35)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func notice(_ text: String, error: Bool) -> some View {
        Label(text, systemImage: error ? "exclamationmark.triangle.fill" : "info.circle")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(error ? colors.rose : colors.amber)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background((error ? colors.rose : colors.amber).opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityFocused($warningFocused)
    }

    private func statusTile(_ title: String, symbol: String, tint: Color, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 29, weight: .medium)).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 18, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(colors.quiet)
            }
            Spacer(minLength: 0)
        }
        .padding(15)
        .frame(minHeight: 104)
        .modifier(HeroSurface(colors: colors))
    }

    private func metric(_ label: String, value: String, symbol: String) -> some View {
        HStack {
            Label(label, systemImage: symbol).font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 6)
            Text(value).monospacedDigit().fontWeight(.semibold)
        }
        .padding(10).modifier(CardSurface(colors: colors))
    }

    private func metadataLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer(minLength: 7)
            Text(value).monospacedDigit().foregroundStyle(colors.quiet)
        }.font(.system(size: 12))
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func riskIcon(_ risk: CleanRisk) -> String {
        switch risk {
        case .safe: return "checkmark.shield"
        case .inspect: return "exclamationmark.circle"
        case .keep: return "lock"
        }
    }

    private func riskColor(_ risk: CleanRisk) -> Color {
        switch risk {
        case .safe: return colors.teal
        case .inspect: return colors.amber
        case .keep: return colors.quiet
        }
    }
}

private struct CleanPrimaryStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
        configuration.label.opacity(enabled ? (configuration.isPressed ? 0.82 : 1) : 0.47)
    }
}

private struct HeroSurface: ViewModifier {
    let colors: CleanColors
    func body(content: Content) -> some View {
        content
            .background(alignment: .trailing) {
                CleanCircuit(color: colors.violet.opacity(colors.opaque ? 0.28 : 0.66)).frame(width: 205)
            }
            .background(alignment: .trailing) {
                RadialGradient(colors: [colors.violet.opacity(colors.opaque ? 0.12 : 0.32), .clear],
                               center: .trailing, startRadius: 0, endRadius: 225)
            }
            .background(colors.hero)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(LinearGradient(colors: [colors.violet, colors.line, colors.teal.opacity(0.66)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            }
    }
}

private struct CardSurface: ViewModifier {
    let colors: CleanColors
    func body(content: Content) -> some View {
        content.background(colors.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(colors.line) }
    }
}

private func bytes(_ value: Int64?) -> String {
    value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) } ?? "Unavailable"
}

private func signedBytes(_ value: Int64?) -> String {
    guard let value else { return "Unavailable" }
    return (value > 0 ? "+" : value < 0 ? "−" : "") + bytes(abs(value))
}
