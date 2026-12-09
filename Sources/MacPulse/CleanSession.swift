import AppKit
import MacPulseCore
import Quartz
import SwiftUI

@MainActor
final class CleanSession: ObservableObject {
    enum Phase: String, CaseIterable { case idle, scanning, results, review, cleaning, done, error }
    enum Page: Equatable { case overview, map, largeFiles, uninstall, login, maintenance, activity, advanced }
    enum Confirmation: Identifiable {
        case trash, emptyTrash, native, restore(CleanActivity), batchRestore(UUID), service(LaunchItemRecord), maintenance(MaintenanceAction)

        var id: String {
            switch self {
            case .trash: return "trash"
            case .emptyTrash: return "empty-trash"
            case .native: return "native-cleanup"
            case .restore(let item): return "restore-" + item.id.uuidString
            case .batchRestore(let id): return "batch-" + id.uuidString
            case .service(let item): return item.label
            case .maintenance(let maintenance): return maintenance.rawValue
            }
        }

        var title: String {
            switch self {
            case .trash: return "Move selected items to Trash?"
            case .emptyTrash: return "Permanently empty Trash?"
            case .native: return "Run the selected cleanup commands?"
            case .restore, .batchRestore: return "Restore to the original location?"
            case .service(let item): return item.disabled == true ? "Enable this background service?" : "Disable this background service?"
            case .maintenance(let action): return action.title + "?"
            }
        }

        var actionTitle: String {
            switch self {
            case .trash: return "Move to Trash"
            case .emptyTrash: return "Empty Trash"
            case .native: return "Run cleanup"
            case .restore, .batchRestore: return "Restore"
            case .service(let item): return item.disabled == true ? "Enable" : "Disable"
            case .maintenance: return "Continue"
            }
        }
    }

    @Published var showsDiskAccess = false
    @Published var fullDiskAccess = false
    @Published var runningAction: String?
    @Published var panelActive = false
    @Published var phase: Phase = .idle
    @Published var page: Page = .overview
    @Published var snapshot: ScanSnapshot?
    @Published var progress: CleanProgress?
    @Published var scanPaused = false
    @Published var operationProgress: CleanOperationUpdate?
    @Published var operation: CleanOperation?
    @Published var selection: Set<UUID> = []
    @Published var category: CleanCategory?
    @Published var message: String?
    @Published var stale = false
    @Published var disk: DiskSpace?
    @Published var apps: [AppIdentity] = []
    @Published var launchItems: [LaunchItemRecord] = []
    @Published var activity: [CleanActivity] = []
    @Published var uninstall: CleanUninstallReport?
    @Published var maintenance: MaintenanceResult?
    @Published var maintenanceOptions: [MaintenanceAction: MaintenanceAvailability] = [:]
    @Published var hostname = ""
    @Published var confirmation: Confirmation?
    @Published var loadingDetail = false

    var diskDidChange: (() -> Void)?
    let isolated: Bool
    let advanced: CleanAdvancedSession
    private let scanner: CleanScanner
    private let executor: CleanExecutor
    private let inventory: CleanAppInventory
    private let launchControl: CleanLaunchControl
    private let maintenanceRunner: CleanMaintenance
    private let records: CleanRecords
    private let directory: URL
    private var work: Task<Void, Never>?
    private var detail: Task<Void, Never>?
    private var promptedForDiskAccess = false

    init(directory: URL, isolated: Bool) {
        self.directory = directory
        self.isolated = isolated
        scanner = .init(directory: directory)
        let executor = CleanExecutor(directory: directory, isolated: isolated)
        self.executor = executor
        advanced = .init(directory: directory, executor: executor, publishesSummaries: true,
                         processWrites: !isolated && CleanRelease.advancedProcessActionsQualified,
                         preferenceWrites: !isolated && CleanRelease.advancedPreferenceActionsQualified)
        inventory = .init(data: directory)
        launchControl = .init(directory: directory, isolated: isolated)
        maintenanceRunner = .init(directory: directory, isolated: isolated)
        records = .init(directory: directory)
    }

    var writesEnabled: Bool { CleanRelease.liveActionsQualified && !isolated }
    var canMoveSelection: Bool { writesEnabled && !stale && !selection.isEmpty }
    var selectedRows: [CleanCandidate] {
        let rows = page == .largeFiles ? snapshot?.largeFiles : uninstall?.matched ?? snapshot?.candidates
        return (rows ?? []).filter { selection.contains($0.id) }
    }

    var usesNativeCleanup: Bool { selectedRows.first?.native != nil }

    func openDiskAccessSettings() {
        promptedForDiskAccess = true
        showsDiskAccess = false
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    func dismissDiskAccess() {
        promptedForDiskAccess = true
        showsDiskAccess = false
    }

    private func updateDiskAccess(_ granted: Bool) {
        fullDiskAccess = granted
        showsDiskAccess = !granted && !promptedForDiskAccess && !isolated
    }

    var selectionBytes: Int64 {
        selectedRows.reduce(0) { $0 + $1.size.exclusive }
    }

    func open() {
        if disk == nil { disk = DiskSpace.read() }
        if let snapshot, Date.now.timeIntervalSince(snapshot.scannedAt) > 300 { stale = true }
        panelActive = true
        let granted = CleanDiskAccess.canListTrash()
        if snapshot != nil, granted != fullDiskAccess { stale = true }
        updateDiskAccess(granted)
    }

    func scan(continuing: Bool = false) {
        guard work == nil else { return }
        page = .overview
        phase = .scanning
        progress = nil
        scanPaused = false
        selection.removeAll()
        category = nil
        uninstall = nil
        message = nil
        operation = nil
        let request = UUID()
        let records = records
        let directory = directory
        let scanner = scanner
        work = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { work = nil }
            do {
                try await Task.detached(priority: .utility) { try records.log(.scanRequested, operation: request) }.value
                let result = try await scanner.scan(continuing: continuing) { [weak self] value in
                    Task { @MainActor in
                        guard self?.phase == .scanning else { return }
                        self?.progress = value
                    }
                }
                try await Task.detached(priority: .utility) {
                    try CleanSummary(snapshot: result).publish(in: directory)
                    try records.log(.scanFinished, operation: request, detail: result.coverage.partial ? "Partial coverage" : "Scan complete")
                }.value
                snapshot = result
                updateDiskAccess(result.fullDiskAccess)
                disk = result.volume.disk
                stale = false
                phase = .results
            } catch is CancellationError {
                try? await Task.detached(priority: .utility) { try records.log(.scanCancelled, operation: request) }.value
                stale = snapshot != nil
                scanPaused = await scanner.hasCheckpoint
                phase = snapshot == nil ? .idle : .results
                message = scanPaused ? "Scan paused. Continue from where you left off." : "Scan cancelled."
            } catch {
                try? await Task.detached(priority: .utility) { try records.log(.scanFailed, operation: request) }.value
                stale = snapshot != nil
                phase = .error
                message = "The scan could not finish. " + error.localizedDescription
            }
        }
    }

    func stop() { work?.cancel() }

    func showReview(_ category: CleanCategory? = nil) {
        guard snapshot != nil else { return }
        self.category = category
        selection.removeAll()
        uninstall = nil
        page = .overview
        phase = .review
    }

    func toggle(_ row: CleanCandidate) {
        guard row.qualifiesForLiveMove, writesEnabled, !stale else { return }
        if let first = selectedRows.first, (first.native != nil) != (row.native != nil) {
            selection.removeAll()
            message = "Trash and permanent cleanup are confirmed separately."
        } else {
            message = nil
        }
        if !selection.insert(row.id).inserted { selection.remove(row.id) }
    }

    func browse(_ requested: Page) {
        page = requested
        detail?.cancel()
        if requested == .advanced || requested == .largeFiles {
            loadingDetail = false
            selection.removeAll()
            return
        }
        loadingDetail = true
        let inventory = inventory
        let records = records
        let executor = executor
        let runner = maintenanceRunner
        detail = Task { [weak self] in
            switch requested {
            case .uninstall:
                let rows = await Task.detached(priority: .utility) { inventory.apps() }.value
                if !Task.isCancelled { self?.apps = rows }
            case .login:
                let rows = await Task.detached(priority: .utility) { inventory.launchItems() }.value
                if !Task.isCancelled { self?.launchItems = rows }
            case .activity:
                try? await executor.recoverIfNeeded()
                let result = await Task.detached(priority: .utility) { Result { try records.activity() } }.value
                if !Task.isCancelled, let self {
                    do { activity = try result.get() }
                    catch { message = error.localizedDescription }
                }
            case .maintenance:
                var options: [MaintenanceAction: MaintenanceAvailability] = [:]
                for action in MaintenanceAction.allCases { options[action] = await runner.availability(action) }
                if !Task.isCancelled { self?.maintenanceOptions = options }
            default: break
            }
            if !Task.isCancelled { self?.loadingDetail = false }
        }
    }

    func inspect(_ app: AppIdentity) {
        detail?.cancel()
        loadingDetail = true
        selection.removeAll()
        let inventory = inventory
        detail = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try inventory.uninstall(app) } }.value
            guard let self, !Task.isCancelled else { return }
            defer { loadingDetail = false }
            do { uninstall = try result.get() }
            catch { message = error.localizedDescription }
        }
    }

    func homePage() {
        if page == .advanced { advanced.cancelReview() }
        detail?.cancel()
        page = .overview
        loadingDetail = false
        uninstall = nil
        selection.removeAll()
        category = nil
        if phase == .review { phase = .results }
    }

    func confirmationText(_ item: Confirmation) -> String {
        switch item {
        case .trash:
            let paths = selectedRows.flatMap(\.originalPaths).map(displayPath)
            return paths.joined(separator: "\n") + "\n\nTrash continues using space until you empty it."
        case .emptyTrash:
            return "Permanently deletes all items currently in your home Trash, including items moved there outside MacPulse. You cannot restore these items afterward."
        case .native:
            return selectedRows.map { $0.title + "\n" + $0.effect }.joined(separator: "\n\n")
        case .restore(let item): return "Restore \(item.name) if its original location is still available."
        case .batchRestore: return "Restore this batch where original locations remain available."
        case .service(let item): return item.label + "\nBackground updates or sync may be interrupted."
        case .maintenance(let action):
            return action.effect + (action.needsAdmin ? " macOS will ask for administrator approval." : "")
        }
    }

    func confirm(_ item: Confirmation) {
        confirmation = nil
        switch item {
        case .trash: move()
        case .emptyTrash: performPermanent(emptyTrash: true)
        case .native: performPermanent(emptyTrash: false)
        case .restore(let record): restore(item: record.id)
        case .batchRestore(let transaction): restore(transaction: transaction)
        case .service(let service):
            let control = launchControl
            work = Task { [weak self] in
                guard let self else { return }
                defer { work = nil }
                do {
                    _ = try await control.setDisabled(service.disabled != true, item: service, confirmed: true)
                    browse(.login)
                } catch { message = error.localizedDescription }
            }
        case .maintenance(let action):
            guard work == nil else { return }
            let runner = maintenanceRunner
            let host = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = snapshot?.candidates.filter(\.selectable).count
            loadingDetail = true
            work = Task { [weak self] in
                guard let self else { return }
                defer { work = nil; loadingDetail = false }
                do {
                    maintenance = try await runner.run(action, confirmed: true, hostname: host.isEmpty ? nil : host,
                                                       cacheReviewCount: count)
                    diskDidChange?()
                } catch { message = error.localizedDescription }
            }
        }
    }

    private func performPermanent(emptyTrash: Bool) {
        guard writesEnabled, work == nil, !stale, let snapshot else { return }
        let selected = selection
        let confirmedAt = Date.now
        let executor = executor
        let label = emptyTrash ? "Emptying Trash" : "Running cleanup"
        runningAction = label
        page = .overview
        phase = .cleaning
        operationProgress = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { work = nil; runningAction = nil }
            do {
                if emptyTrash {
                    let count = try await executor.emptyTrash(confirmedAt: confirmedAt)
                    message = "Permanently removed \(count) items from Trash."
                } else {
                    message = try await executor.runNative(snapshot, selected: selected, confirmedAt: confirmedAt).joined(separator: "\n")
                }
                self.snapshot = snapshot.removing(selected, disk: DiskSpace.read())
                phase = .results
            } catch {
                message = error.localizedDescription
                phase = .error
            }
            stale = true
            selection.removeAll()
            disk = DiskSpace.read()
            diskDidChange?()
        }
    }

    private func move() {
        guard writesEnabled, work == nil, !stale else { return }
        let reviewed = uninstall.map {
            ScanSnapshot(coverage: .init(), volume: .init(disk: disk), candidates: $0.matched)
        } ?? snapshot
        guard let reviewed, let selection = try? ReviewedSelection(snapshot: reviewed, selected: selection) else {
            message = "This review expired. Scan again to refresh the selection."
            return
        }
        page = .overview
        phase = .cleaning
        operationProgress = nil
        let executor = executor
        let directory = directory
        work = Task { [weak self] in
            guard let self else { return }
            defer { work = nil }
            do {
                let result = try await executor.move(selection) { [weak self] progress in
                    Task { @MainActor in self?.operationProgress = progress }
                }
                operation = result
                if let snapshot {
                    let updated = snapshot.removing(result.affectedCandidates, disk: DiskSpace.read())
                    try await Task.detached(priority: .utility) { try CleanSummary(snapshot: updated).publish(in: directory) }.value
                    self.snapshot = updated
                }
                self.selection.removeAll()
                uninstall = nil
                disk = DiskSpace.read()
                diskDidChange?()
                phase = .done
            } catch {
                phase = .error
                message = "The reviewed operation could not finish. " + error.localizedDescription
            }
        }
    }

    private func restore(item: UUID? = nil, transaction: UUID? = nil) {
        guard writesEnabled, work == nil else { return }
        let executor = executor
        work = Task { [weak self] in
            guard let self else { return }
            defer { work = nil }
            do {
                let result = try await executor.restore(item: item, transaction: transaction)
                message = "Restored \(result.restored) · Needs attention \(result.refused)"
                if let first = result.messages.first { message = (message ?? "") + "\n" + first }
                diskDidChange?()
                stale = snapshot != nil
                browse(.activity)
            } catch { message = error.localizedDescription }
        }
    }

    func reveal(_ url: URL) {
        recordHandoff("Finder reveal")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func preview(_ url: URL) {
        recordHandoff("Quick Look")
        CleanQuickLook.shared.show(url)
    }

    func openTrash() {
        recordHandoff("Finder Trash")
        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"))
    }

    func handoff(_ action: CleanHandoff, at url: URL? = nil) {
        recordHandoff(action.rawValue)
        let target: String?
        switch action {
        case .docker: target = "/Applications/Docker.app"
        case .xcode: target = "/Applications/Xcode.app"
        case .lmStudio: target = "/Applications/LM Studio.app"
        case .loginItems:
            if let settings = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
               NSWorkspace.shared.open(settings) { return }
            target = "/System/Applications/System Settings.app"
        case .vendor:
            if let url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            target = nil
        case .simulators: target = "https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components"
        case .ollama: target = "https://docs.ollama.com/faq"
        case .huggingFace: target = "https://huggingface.co/docs/huggingface_hub/en/guides/manage-cache"
        case .pnpm: target = "https://pnpm.io/cli/store"
        case .homebrew: target = "https://docs.brew.sh/Manpage"
        case .uv: target = "https://docs.astral.sh/uv/concepts/cache/"
        case .spotlight: target = "https://support.apple.com/en-us/102321"
        }
        if let target, let url = target.hasPrefix("/") ? URL(fileURLWithPath: target) : URL(string: target) {
            if !NSWorkspace.shared.open(url) { message = "The requested control could not be opened." }
        }
    }

    private func recordHandoff(_ detail: String) {
        let records = records
        Task.detached(priority: .utility) { try? records.log(.handoff, operation: UUID(), detail: detail) }
    }
}

@MainActor
private final class CleanQuickLook: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = CleanQuickLook()
    private var current: URL?

    func show(_ url: URL) {
        current = url
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { current == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        current.map { $0 as NSURL }
    }
}

func displayPath(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
}
