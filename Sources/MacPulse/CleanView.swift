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
    var fixtureReviewHome: URL? = nil

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @AccessibilityFocusState private var warningFocused: Bool

    private var warning: Color { Palette.warning(dark: scheme == .dark) }
    private var danger: Color { Palette.danger(dark: scheme == .dark) }
    private var snapshot: ScanSnapshot? { session.snapshot }
    private var animationDisabled: Bool { reducedMotion || renderingFixture }
    private var onOverview: Bool { session.page == .overview }
    private var isWorking: Bool { onOverview && [.scanning, .cleaning].contains(session.phase) }

    var body: some View {
        if session.page == .advanced {
            CleanAdvancedViews(session: session.advanced, expanded: expanded, close: { session.homePage() })
        } else {
            cleanScreen
        }
    }

    private var cleanScreen: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let message = session.message { notice(message, error: session.phase == .error) }
                    if onOverview && session.showsDiskAccess && !isWorking { diskAccessCard }
                    if session.loadingDetail && !onOverview { ProgressView().controlSize(.small) }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(PanelTheme.inset)
            }
            if showsFooter { footer }
        }
        .font(PanelTheme.body)
        .background(Palette.background)
        .tint(Palette.accent)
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
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(idealHeight: 100, maxHeight: 232)
                HStack {
                    Spacer()
                    Button("Cancel") { session.confirmation = nil }.keyboardShortcut(.cancelAction)
                    Button(request.actionTitle) { session.confirm(request) }
                        .buttonStyle(.borderedProminent).tint(request.id == "empty-trash" || request.id == "native-cleanup" ? danger : Palette.accent)
                }
            }
            .padding(22)
            .frame(width: 380)
            .background(Palette.chrome)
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
        PanelHeader(title: "Clean") {
            if onOverview && session.phase != .review {
                if !expanded { PanelBack(title: "Live", action: goLive) }
            } else {
                PanelBack(title: "Back") { session.homePage() }
            }
        } trailing: {
            if !expanded {
                Button(action: expand) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Open Clean in a larger window")
                .help("Open Clean in a larger window")
            }
        }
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
                    statusTile("Clean needs attention", symbol: "exclamationmark.triangle", tint: danger,
                               detail: "Run a fresh scan to refresh storage measurements.")
                    if snapshot != nil { Button("See previous results") { session.phase = .results } }
                    toolLinks
                }
            }
        case .map: storageMap
        case .largeFiles: largeFiles
        case .uninstall: uninstall
        case .login: login
        case .maintenance: maintenance
        case .activity: activity
        case .advanced: EmptyView()
        }
    }

    private var idle: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Home storage", systemImage: "internaldrive")
                        .font(PanelTheme.labelStrong).foregroundStyle(.secondary)
                    Text(bytes(session.disk?.freeBytes))
                        .font(PanelTheme.number)
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                    Text("Available of \(bytes(session.disk?.totalBytes))").font(PanelTheme.label).foregroundStyle(.secondary)
                    Text("Find what is using your space. Review every item before moving it.")
                        .font(PanelTheme.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                PanelRing(symbol: "internaldrive")
            }
            .padding(PanelTheme.padding)
            .modifier(PanelCard(hero: true))
            heading("Scan includes")
            categoryGrid(preview: true)
            toolLinks
        }
    }

    private var scanning: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                PanelRing(symbol: "internaldrive", active: !animationDisabled)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scanning storage").font(PanelTheme.title)
                    Text(session.progress?.area ?? "Reading disk metadata")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Text("\(bytes(session.progress?.mappedBytes ?? 0)) mapped")
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .padding(15)
            .modifier(PanelCard(hero: true))
            if animationDisabled { ProgressView().controlSize(.small).accessibilityLabel("Scan in progress") }
            if let issue = session.progress?.latestIssue { notice(issue.detail, error: false) }
        }
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: PanelTheme.gap) {
            resultsHero
            trashCard
            quietButton("Large files", symbol: "doc.text.magnifyingglass") { session.browse(.largeFiles) }
            quietButton("Advanced tools", symbol: "slider.horizontal.3") { session.browse(.advanced) }
            if session.stale { notice("Previous scan. Scan again before selecting items.", error: false) }
            if let snapshot, !session.scanPaused {
                if snapshot.canContinue {
                    notice("Partial map. Continue scanning for wider coverage.", error: false)
                } else if snapshot.coverage.partial {
                    notice("Scan complete. See the storage map for unreadable areas.", error: false)
                }
            }
            HStack {
                heading("By category")
                Spacer(minLength: 5)
                quietButton("Storage map", symbol: "chart.pie") { session.browse(.map) }
            }
            categoryGrid(preview: false)
            toolLinks
        }
    }

    private var resultsHero: some View {
        let eligible = snapshot?.candidateBytes ?? 0
        let headline = bytes(eligible)
        let caption = "Potentially reclaimable"
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Label(snapshot?.fullDiskAccess == true ? "Data volume" : "Storage", systemImage: "internaldrive")
                    .font(PanelTheme.labelStrong).foregroundStyle(.secondary)
                Text(headline)
                    .font(PanelTheme.number)
                    .monospacedDigit()
                    .tracking(-1.4)
                    .lineLimit(1)
                    .minimumScaleFactor(0.74)
                    .accessibilityLabel(headline + ", " + caption)
                Text(caption).font(.system(size: 13, weight: .semibold))
                Text("\(bytes(snapshot?.volume.disk?.freeBytes)) available now")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            let total = snapshot?.volume.disk?.totalBytes ?? 0
            let free = snapshot?.volume.disk?.freeBytes ?? 0
            PanelRing(symbol: "internaldrive", progress: total > 0 ? Double(free) / Double(total) : 0)
        }
        .padding(PanelTheme.padding)
        .modifier(PanelCard(hero: true))
    }

    private var diskAccessCard: some View {
        VStack(alignment: .leading, spacing: PanelTheme.gap) {
            Label("Full Disk Access", systemImage: "lock.shield").font(PanelTheme.labelStrong)
            Text("Allow MacPulse in System Settings to map the Data volume and measure Trash.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                quietButton("Open System Settings", symbol: "gear") { session.openDiskAccessSettings() }
                Spacer()
                Button("Later") { session.dismissDiskAccess() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }.padding(PanelTheme.padding).modifier(PanelCard())
    }

    private var trashCard: some View {
        HStack {
            Label(session.fullDiskAccess ? "Trash: " + (snapshot?.trashBytes.map { bytes($0) } ?? "Size unavailable") :
                  "Grant Full Disk Access to measure Trash", systemImage: "trash")
                .font(PanelTheme.labelStrong)
            Spacer()
            if session.fullDiskAccess {
                quietButton("Empty Trash", symbol: "trash.slash") { session.confirmation = .emptyTrash }
                    .disabled(!session.writesEnabled || session.stale || snapshot?.trashBytes == 0)
            } else {
                Button("Disk Access") { session.openDiskAccessSettings() }.buttonStyle(.link)
            }
        }.padding(PanelTheme.padding).modifier(PanelCard())
    }

    private var largeFiles: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Large files")
            Text("Largest files and folders over 500 MB. Select only the items you want to move to Trash.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if session.stale { notice("Run a fresh scan before selecting items.", error: false) }
            if snapshot?.largeFiles.isEmpty != false {
                Text("No large files found in the areas scanned.").foregroundStyle(.secondary)
            }
            ForEach(snapshot?.largeFiles ?? []) { row in candidate(row, large: true) }
        }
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
        let measured = snapshot?.detailedMappedBytes(in: category)
        let review = rows.filter(\.selectable).count
        return VStack(alignment: .leading, spacing: 5) {
            Label(category.title, systemImage: category.symbol)
                .font(PanelTheme.labelStrong)
                .lineLimit(1)
            if !preview {
                Text(bytes(measured ?? 0))
                    .font(PanelTheme.metric)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }
            Text(preview ? category.scope : review == 0 ? "\(rows.count) kept" : "\(review) to review")
                .font(PanelTheme.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: preview ? 38 : 53, alignment: .leading)
        .padding(PanelTheme.padding)
        .modifier(PanelCard())
        .contentShape(RoundedRectangle(cornerRadius: PanelTheme.radius))
        .accessibilityElement(children: .combine)
    }

    private var review: some View {
        let rows = snapshot?.candidates.filter { session.category == nil || $0.category == session.category } ?? []
        return VStack(alignment: .leading, spacing: 10) {
            heading(session.category?.title ?? "Review items")
            if !session.writesEnabled, !renderingFixture { notice(CleanRelease.qualificationMessage, error: false) }
            if session.stale { notice("Run a fresh scan before selecting items.", error: false) }
            if let mount = snapshot?.volume.mountPoint {
                Text("Home volume · \(mount)").font(PanelTheme.label).foregroundStyle(.secondary)
            }
            if let slots = snapshot?.slotKinds {
                Text(slots.isEmpty ? "No model or build slot held at scan time" :
                    "Active slots · \(slots.map { $0 == .gpuModel ? "Model" : "Build" }.sorted().joined(separator: ", "))")
                    .font(PanelTheme.label).foregroundStyle(.secondary)
            }
            if rows.isEmpty { Text("There are no items in this category.").foregroundStyle(.secondary) }
            ForEach(rows.sorted { ($0.selectable ? 1 : 0) > ($1.selectable ? 1 : 0) }) { row in candidate(row) }
        }
    }

    private func candidate(_ row: CleanCandidate, large: Bool = false) -> some View {
        let title = row.handoff == .huggingFace && row.title.hasPrefix("models--")
            ? row.title.components(separatedBy: "--").last ?? row.title : row.title
        let details = VStack(alignment: .leading, spacing: 6) {
            ForEach(row.originalPaths, id: \.self) { path in
                let fixturePath = fixtureReviewHome.map { $0.path + "/" }
                let display = fixturePath.flatMap { path.path.hasPrefix($0) ? "~/" + path.path.dropFirst($0.count) : nil }
                Text(display ?? displayPath(path)).textSelection(.enabled).font(.system(size: 11, design: .monospaced))
            }
            Text("\(bytes(row.size.allocated)) allocated · \(bytes(row.size.logical)) logical").font(PanelTheme.label)
            if let date = row.modified { Text("Modified \(date.formatted(date: .abbreviated, time: .shortened))").font(PanelTheme.label) }
            if row.sharedBytes > 0 { Text("\(bytes(row.sharedBytes)) in the shared blob store").font(PanelTheme.label) }
            Text(row.evidence)
            Text(row.effect)
            if row.selectable && row.native == nil { Text("Restore works while the item stays in Trash and its original path is available.") }
            HStack {
                quietButton("Reveal", symbol: "folder") { session.reveal(row.url) }
                quietButton("Preview", symbol: "eye") { session.preview(row.url) }
                if let handoff = row.handoff {
                    Button(handoff.title) { session.handoff(handoff, at: row.url) }.buttonStyle(.link)
                }
            }
        }
        .foregroundStyle(.secondary)
        .padding(.top, 6)
        let label = VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).fontWeight(.semibold).lineLimit(2)
                Spacer(minLength: 6)
                Text(bytes(row.size.allocated)).font(PanelTheme.labelStrong).monospacedDigit()
            }
            if large {
                Text(row.lastOpened.map { "Last opened " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "Last opened unavailable")
                    .font(PanelTheme.label).foregroundStyle(.secondary)
                if !row.selectable { Text("View only").font(PanelTheme.label).foregroundStyle(.secondary) }
            } else {
                PanelBadge(label: row.risk.label + " · " + row.owner, symbol: riskIcon(row.risk),
                           tint: riskColor(row.risk))
            }
            if row.selectable && (renderingFixture || row.qualifiesForLiveMove) {
                Toggle("Select \(title)", isOn: Binding(
                    get: { session.selection.contains(row.id) },
                    set: { _ in session.toggle(row) }
                )).toggleStyle(.checkbox).disabled(session.stale || (!renderingFixture && !session.writesEnabled))
            }
        }
        return Group {
            if fixtureReviewHome != nil && row.selectable {
                DisclosureGroup(isExpanded: .constant(true)) { details } label: { label }
            } else {
                DisclosureGroup { details } label: { label }
            }
        }
        .padding(PanelTheme.padding)
        .modifier(PanelCard())
    }

    private var cleaning: some View {
        let progress = session.operationProgress
        return VStack(alignment: .leading, spacing: 14) {
            statusTile(session.runningAction ?? "Moving to Trash", symbol: "trash.fill", tint: Palette.accent,
                       detail: progress?.current ?? "Checking the reviewed selection")
            if let progress, progress.count > 0 {
                ProgressView(value: Double(progress.processed), total: Double(progress.count))
                Text("\(progress.processed) of \(progress.count) processed · \(bytes(progress.bytes)) moved")
                    .foregroundStyle(.secondary).monospacedDigit()
            } else { ProgressView().controlSize(.small) }
        }
    }

    private var done: some View {
        let operation = session.operation
        return VStack(alignment: .leading, spacing: 12) {
            statusTile("Trash operation finished", symbol: "checkmark.circle.fill", tint: Palette.accent,
                       detail: "\(operation?.moved ?? 0) moved · \(operation?.skipped ?? 0) skipped · \(operation?.failed ?? 0) failed")
            metric("Moved to Trash", value: bytes(operation?.bytesTrashed), symbol: "trash")
            metric("Free space change", value: signedBytes(operation?.freeChange), symbol: "internaldrive")
            Text("Trash still uses disk space. Other activity and snapshots can affect the measured change.")
                .foregroundStyle(.secondary)
            ForEach(Array((operation?.messages ?? []).enumerated()), id: \.offset) { _, message in notice(message, error: false) }
            if let operation, operation.moved > 0 {
                if session.writesEnabled {
                    Button("Restore this batch") { session.confirmation = .batchRestore(operation.id) }
                }
                Button("Open Trash in Finder") { session.openTrash() }
                Text("Emptying Trash in Finder removes the option to restore these and any other items in Trash.")
                    .font(PanelTheme.label).foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
                Text("This map uses measured locations and differs from the System Data grouping in macOS Settings.")
                    .font(PanelTheme.label).foregroundStyle(.secondary)
                ForEach(snapshot?.map ?? []) { row in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(displayPath(row.url)).textSelection(.enabled)
                            Text("\(bytes(row.size.logical)) logical · \(row.entries.formatted()) entries")
                            if row.partial { Text("Partial measurement") }
                            quietButton("Reveal", symbol: "folder") { session.reveal(row.url) }
                        }.font(PanelTheme.label).foregroundStyle(.secondary)
                    } label: { metadataLine(row.title, bytes(row.size.allocated)) }
                }
                if let snapshot {
                    heading("Scan coverage")
                    Text(snapshot.canContinue || session.scanPaused ? "Paused" : "Complete")
                        .font(PanelTheme.labelStrong)
                    ForEach(snapshot.issues) { issue in
                        Text(issue.location + "\n" + issue.detail).font(PanelTheme.label).foregroundStyle(.secondary)
                    }
                }
            } else { Text("Scan storage to see the map.").foregroundStyle(.secondary) }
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
                Text("Choose an app to see its verified leftovers and the data each item contains.").foregroundStyle(.secondary)
                ForEach(session.apps) { app in
                    Button { session.inspect(app) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(app.name).fontWeight(.semibold)
                                Text(app.identifier).font(PanelTheme.label).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: app.managed ? "lock" : "chevron.right")
                                .foregroundStyle(Palette.accent)
                        }.padding(9).modifier(PanelCard())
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
                        .font(PanelTheme.label).foregroundStyle(.secondary)
                    if let owner = item.owner { Text(owner).font(PanelTheme.label).foregroundStyle(.secondary) }
                    if item.controllable {
                        Button(item.disabled == true ? "Enable" : "Disable") { session.confirmation = .service(item) }
                            .disabled(!session.writesEnabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(PanelCard())
            }
        }
    }

    private var maintenance: some View {
        VStack(alignment: .leading, spacing: 9) {
            heading("Maintenance")
            if let result = session.maintenance {
                statusTile(result.outcome.rawValue.capitalized, symbol: "chart.line.uptrend.xyaxis",
                           tint: Palette.accent, detail: "Measured over \(result.elapsed.formatted(.number.precision(.fractionLength(1)))) seconds")
                measurement(result.before, title: "Before")
                measurement(result.after, title: "After")
                if let changed = result.observationsChanged { Text(changed ? "Observed values changed." : "Observed values stayed the same.") }
            }
            ForEach(MaintenanceAction.allCases) { action in
                if [.dns, .spotlight, .launchServices, .periodicReview].contains(action) ||
                    session.maintenanceOptions[action]?.enabled == true {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(action.title).fontWeight(.semibold)
                        Text(action.effect).font(PanelTheme.label).foregroundStyle(.secondary)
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
                            Text(reason).font(PanelTheme.label).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(PanelCard())
                }
            }
        }
    }

    private func measurement(_ reading: MaintenanceMeasurement, title: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            heading(title)
            Text(reading.detail).foregroundStyle(.secondary)
            metadataLine("Available", bytes(reading.freeBytes))
            metadataLine("CPU", reading.cpuPercent.map { $0.formatted(.number.precision(.fractionLength(1))) + "%" } ?? "Unavailable")
            metadataLine("Samples", reading.sampleCount.formatted())
            if let count = reading.count { metadataLine("Count", count.formatted()) }
            if let metric = reading.metric { metadataLine("Measurement", metric.formatted(.number.precision(.fractionLength(2)))) }
        }
        .padding(8)
        .modifier(PanelCard())
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("Clean activity")
            if session.activity.isEmpty && !session.loadingDetail {
                Text("Scans, reviewed moves and restores will appear here.").foregroundStyle(.secondary)
            }
            ForEach(session.activity) { event in
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.name).fontWeight(.semibold)
                    Text(event.date.formatted(date: .abbreviated, time: .shortened))
                        .font(PanelTheme.label).foregroundStyle(.secondary)
                    if !event.detail.isEmpty { Text(event.detail).foregroundStyle(.secondary) }
                    if event.canRestore {
                        Button("Restore") { session.confirmation = .restore(event) }.disabled(!session.writesEnabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(9).modifier(PanelCard())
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
        onOverview || session.page == .largeFiles || (session.page == .uninstall && session.uninstall != nil)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if !onOverview || session.phase == .review {
                    Text("\(session.selection.count) selected").fontWeight(.semibold)
                    Text(bytes(session.selectionBytes)).foregroundStyle(.secondary)
                } else if session.phase == .results {
                    Text("\(snapshot?.candidates.filter(\.selectable).count ?? 0) items to review").fontWeight(.semibold)
                    if let time = snapshot?.scannedAt { Text("Scanned \(time.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary) }
                } else if session.phase == .idle {
                    Text("Scan runs on request").foregroundStyle(.secondary)
                } else if isWorking {
                    Text(session.phase == .scanning ? "Reading storage" : "Selection confirmed").fontWeight(.semibold)
                }
            }
            .font(PanelTheme.label)
            Spacer(minLength: 0)
            if !onOverview || session.phase == .review {
                primary(session.usesNativeCleanup ? "Run cleanup" : "Move to Trash",
                        symbol: session.usesNativeCleanup ? "gearshape" : "trash") {
                    session.confirmation = session.usesNativeCleanup ? .native : .trash
                }
                .disabled(!session.canMoveSelection)
            } else {
                switch session.phase {
                case .idle:
                    if session.scanPaused {
                        primary("Continue", symbol: "play") { session.scan(continuing: true) }
                    } else {
                        primary("Scan storage", symbol: "magnifyingglass") { session.scan() }
                            .keyboardShortcut(.defaultAction)
                    }
                case .scanning: primary("Cancel", symbol: "xmark") { session.stop() }
                case .cleaning: primary("Stop", symbol: "stop") { session.stop() }
                case .results:
                    if session.scanPaused || snapshot?.canContinue == true {
                        Button("Continue") { session.scan(continuing: true) }
                            .buttonStyle(.plain).foregroundStyle(Palette.accent)
                    } else {
                        Button("Scan again") { session.scan() }
                            .buttonStyle(.plain).foregroundStyle(Palette.accent)
                    }
                    primary("Review items", symbol: "arrow.right") { session.showReview() }
                case .done, .error: primary("Scan again", symbol: "arrow.clockwise") { session.scan() }
                default: EmptyView()
                }
            }
        }
        .modifier(PanelFooter())
    }

    private func primary(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(PanelTheme.labelStrong)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
    }

    private func quietButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .frame(minHeight: 35)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func notice(_ text: String, error: Bool) -> some View {
        Label(text, systemImage: error ? "exclamationmark.triangle.fill" : "info.circle")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(error ? danger : warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background((error ? danger : warning).opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityFocused($warningFocused)
    }

    private func statusTile(_ title: String, symbol: String, tint: Color, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 29, weight: .medium)).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(PanelTheme.title)
                Text(detail).font(PanelTheme.body).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(15)
        .frame(minHeight: 68)
        .modifier(PanelCard(hero: true))
    }

    private func metric(_ label: String, value: String, symbol: String) -> some View {
        HStack {
            Label(label, systemImage: symbol).font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 6)
            Text(value).monospacedDigit().fontWeight(.semibold)
        }
        .padding(10).modifier(PanelCard())
    }

    private func metadataLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer(minLength: 7)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }.font(PanelTheme.body)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(PanelTheme.title).accessibilityAddTraits(.isHeader)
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
        case .safe: return Palette.accent
        case .inspect: return warning
        case .keep: return Color.secondary
        }
    }
}

private func bytes(_ value: Int64?) -> String {
    value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .decimal) } ?? "Unavailable"
}

private func signedBytes(_ value: Int64?) -> String {
    guard let value else { return "Unavailable" }
    return (value > 0 ? "+" : value < 0 ? "−" : "") + bytes(abs(value))
}
