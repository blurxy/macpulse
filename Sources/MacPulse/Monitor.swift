import AppKit
import Darwin
import MacPulseCore
import ServiceManagement
import SwiftUI
import UserNotifications

@MainActor
final class Monitor: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    static let agentLabel = "app.macpulse.monitor"
    static var agentFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    private let directory: URL
    private let configURL: URL
    private let isolated: Bool
    private let legacyAgent: Bool
    private let dumpURL: URL?
    private let dashboard: Dashboard
    private let log: HeatLog
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let pill = StatusPill()
    private let popover = NSPopover()
    private var windows: [Surface: NSWindow] = [:]
    private let snapshotQueue = DispatchQueue(label: "MacPulse.activity", qos: .utility)
    private let scanner = ModelScanner()
    private var configuration: Configuration
    private var tracker: HeatTracker
    private var history: [SystemSample] = []
    private var events: [HeatEvent] = []
    private var helpers: [DispatchSourceSignal] = []
    private var discoveryTimer: Timer?
    private var activityTimer: Timer?
    private var sensorTimer: Timer?
    private var thermalObserver: NSObjectProtocol?
    private var modelScanPending = false
    private var modelScanRequested = false
    private var lastModels: [ModelRow] = []
    private var latestLeaders: ProcessLeaders?
    private var gpuShares: [pid_t: Double]?
    private var activity: ActivitySnapshot?
    private var activityPending = false
    private var activityGeneration = 0
    private var highFrequency = false
    private var lastSample: SystemSample?
    private var thermal = Thermal(ProcessInfo.processInfo.thermalState)
    private var macmonStatus: String? = "Starting macmon…"
    private var configStatus: String?
    private var logStatus: String?
    private var lockFD: Int32 = -1
    private var signalExit: Int32?
    private var appearanceOverride: NSAppearance?

    private lazy var macmon = Macmon(interval: configuration.sampleIntervalMS, onReading: { [weak self] in
        self?.accept($0)
    }, onStatus: { [weak self] in
        self?.macmonStatus = $0
    })

    private enum Surface: String { case settings, history }
    private var interval: Int { highFrequency ? 1000 : configuration.sampleIntervalMS }
    private var proofControl: URL? { isolated ? directory.appendingPathComponent(".proof-command") : nil }

    init(directory: URL, isolated: Bool, dumpURL: URL?) {
        self.directory = directory
        self.isolated = isolated
        self.dumpURL = dumpURL
        let legacy = !isolated && FileManager.default.fileExists(atPath: Self.agentFile.path)
        legacyAgent = legacy
        let configURL = directory.appendingPathComponent("config.json")
        self.configURL = configURL
        var loaded: Configuration
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            loaded = try Configuration.load(from: configURL)
        } catch {
            loaded = Configuration()
            configStatus = "Could not read config. Using defaults."
        }
        if loaded.launchAtLogin == nil {
            loaded.launchAtLogin = legacy || (!isolated && [.enabled, .requiresApproval].contains(SMAppService.mainApp.status))
        }
        configuration = loaded
        tracker = HeatTracker(config: loaded)
        dashboard = Dashboard(configuration: loaded)
        log = HeatLog(url: directory.appendingPathComponent("heatlog.jsonl"), limit: loaded.logBytes)
        super.init()
        lockFD = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            NSApp.terminate(nil)
            return
        }
        do { events = try log.recent() }
        catch { logStatus = "Could not read the heat log." }
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.addSubview(pill)
            pill.frame = button.bounds
            pill.autoresizingMask = [.width, .height]
        }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        UNUserNotificationCenter.current().delegate = self
        updateLoginStatus()
        render()
        installSignals()
        macmon.start()
        scanModels(files: true)
        discoveryTimer = timer(configuration.modelScanSeconds) { [weak self] in self?.scanModels(files: true) }
        resetSensorTimer()
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.receive(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        discoveryTimer?.invalidate()
        activityTimer?.invalidate()
        sensorTimer?.invalidate()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        macmon.stop()
        if lockFD >= 0 { close(lockFD) }
        if let signalExit { exit(signalExit) }
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil) }
        else { showPopover() }
    }

    private func showPopover() {
        guard !popover.isShown, let button = item.button else { return }
        popover.appearance = appearanceOverride
        popover.contentViewController = NSHostingController(rootView: LivePanel(
            dashboard: dashboard, openHistory: { [weak self] in self?.showHistory($0) },
            openSettings: { [weak self] in self?.showSettings() },
            quit: { NSApp.terminate(nil) }
        ))
        popover.contentSize = NSSize(width: 380, height: 491)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updateCadence()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        updateCadence()
    }

    private func showSettings(_ tab: SettingsTab? = nil) {
        if let tab { dashboard.settingsTab = tab }
        updateLoginStatus()
        showWindow(.settings, title: "MacPulse Settings", size: NSSize(width: 485, height: 446)) {
            SettingsView(dashboard: dashboard, change: { [weak self] in self?.apply($0) },
                         login: { [weak self] in self?.setLogin($0) }, export: {}, openSummary: {})
        }
    }

    private func showHistory(_ event: UUID? = nil) {
        dashboard.replaySelection = event
        showWindow(.history, title: "Heat log", size: NSSize(width: 540, height: 430)) {
            HistoryView(dashboard: dashboard)
        }
    }

    private func showWindow<Content: View>(_ surface: Surface, title: String, size: NSSize,
                                           content: () -> Content) {
        let window: NSWindow
        if let existing = windows[surface] {
            window = existing
        } else {
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.title = title
            window.contentViewController = NSHostingController(rootView: content())
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            windows[surface] = window
        }
        window.appearance = appearanceOverride
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        popover.performClose(nil)
        updateCadence()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let surface = windows.first(where: { $0.value === window })?.key else { return }
        windows.removeValue(forKey: surface)
        window.contentViewController = nil
        updateCadence()
    }

    func windowDidMiniaturize(_ notification: Notification) { updateCadence() }
    func windowDidDeminiaturize(_ notification: Notification) { updateCadence() }
    func applicationDidHide(_ notification: Notification) { updateCadence() }
    func applicationDidUnhide(_ notification: Notification) { updateCadence() }

    private func updateCadence() {
        let visible = popover.isShown || windows.values.contains { $0.isVisible && !$0.isMiniaturized }
        if highFrequency != visible {
            highFrequency = visible
            macmon.setInterval(interval)
            resetSensorTimer()
            activityGeneration += 1
            activityTimer?.invalidate()
            activityTimer = nil
            activity = nil
            if visible {
                sampleActivity()
                scanModels(files: true)
                activityTimer = timer(2) { [weak self] in self?.sampleActivity() }
            } else {
                latestLeaders = nil
                gpuShares = nil
                dashboard.live = LiveReadings()
                dashboard.history = HistoryPresentation()
            }
        }
        render()
    }

    private func resetSensorTimer() {
        sensorTimer?.invalidate()
        sensorTimer = timer(Double(interval) / 1000) { [weak self] in
            guard let self, self.freshReading == nil else { return }
            self.receive(nil)
        }
    }

    private var freshReading: MacmonReading? {
        guard let lastSample,
              Date().timeIntervalSince(lastSample.time) < Double(interval) / 500 + 1 else { return nil }
        return lastSample.reading
    }

    private func receive(_ reading: MacmonReading?) {
        thermal = Thermal(ProcessInfo.processInfo.thermalState)
        let sample = SystemSample(reading: reading, thermal: thermal)
        if reading != nil || freshReading == nil {
            history.append(sample)
            let oldest = sample.time.addingTimeInterval(-300)
            let discard = history.prefix { $0.time < oldest }.count
            if discard > 0 { history.removeFirst(discard) }
        }

        let values = HeatValues(reading == nil && freshReading != nil
                                ? SystemSample(time: sample.time, reading: freshReading, thermal: thermal) : sample)
        if let change = tracker.observe(values, at: sample.time, history: history,
                                        maximumGap: Double(interval) / 1000 * 2 + 1) {
            switch change {
            case .started(let event):
                save(event)
                captureLeaders(for: event.id)
            case .updated(var event):
                event.leaders = events.first(where: { $0.id == event.id })?.leaders
                save(event)
            }
        }
        render()
    }

    private func accept(_ reading: MacmonReading) {
        lastSample = SystemSample(reading: reading, thermal: Thermal(ProcessInfo.processInfo.thermalState))
        receive(reading)
    }

    private func save(_ event: HeatEvent) {
        if let index = events.firstIndex(where: { $0.id == event.id }) { events[index] = event }
        else {
            events.insert(event, at: 0)
            if events.count > 10 { events.removeLast() }
        }
        do {
            try log.save(event)
            logStatus = nil
        } catch {
            logStatus = "Could not write the heat log."
        }
    }

    private func captureLeaders(for id: UUID) {
        let window = configuration.snapshotSeconds
        snapshotQueue.async { [weak self] in
            let baseline = ActivitySnapshot()
            self?.snapshotQueue.asyncAfter(deadline: .now() + window) { [weak self] in
                let leaders = ActivitySnapshot().leaders(since: baseline)
                DispatchQueue.main.async {
                    guard let self, var event = self.events.first(where: { $0.id == id }) else { return }
                    event.leaders = leaders
                    self.save(event)
                    self.sendHeatAlert(event)
                    self.render()
                }
            }
        }
    }

    private func sampleActivity() {
        guard highFrequency, !activityPending else { return }
        activityPending = true
        let generation = activityGeneration
        let previous = activity
        snapshotQueue.async { [weak self] in
            let current = ActivitySnapshot()
            let shares = previous.flatMap { current.gpuShares(since: $0) }
            let leaders = previous.map { current.leaders(since: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.activityPending = false
                guard self.activityGeneration == generation, self.highFrequency else {
                    if self.highFrequency { self.sampleActivity() }
                    return
                }
                self.activity = current
                self.latestLeaders = leaders
                self.gpuShares = shares
                self.scanModels()
                self.render()
            }
        }
    }

    private func scanModels(files: Bool = false) {
        if modelScanPending {
            modelScanRequested = modelScanRequested || files
            return
        }
        modelScanPending = true
        let config = configuration
        let shares = highFrequency ? gpuShares : nil
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            self.lastModels = await self.scanner.scan(files: files, every: config.modelScanSeconds,
                                                       gpuShares: shares, configuration: config)
            self.modelScanPending = false
            self.render()
            if self.modelScanRequested {
                self.modelScanRequested = false
                self.scanModels(files: true)
            }
        }
    }

    private func render() {
        let visibleModels = lastModels.visible(using: configuration)
        let active = tracker.activeID.flatMap { id in events.first { $0.id == id } }
        let reading = freshReading
        let pillReadings = PillReadings(reading: reading, history: history, count: visibleModels.count,
                                       config: configuration, hot: active != nil)
        let width = pill.update(pillReadings, open: popover.isShown)
        if item.length != width { item.length = width }
        item.button?.setAccessibilityLabel(pillReadings.accessibilityText)
        if highFrequency {
            dashboard.live = LiveReadings(sample: SystemSample(time: lastSample?.time ?? .now, reading: reading,
                                                              thermal: thermal),
                                          history: history, models: lastModels, leaders: latestLeaders,
                                          activeEvent: active, status: [macmonStatus, configStatus, logStatus].compactMap { $0 })
            dashboard.history = HistoryPresentation(events: events)
        }
    }

    private func apply(_ next: Configuration) {
        guard next != configuration else { return }
        do {
            try next.save(to: configURL)
            configStatus = nil
        } catch {
            configStatus = "Could not save settings."
            render()
            return
        }
        let previous = configuration
        configuration = next
        dashboard.configuration = next
        tracker.apply(next)
        if previous.sampleIntervalMS != next.sampleIntervalMS, !highFrequency {
            macmon.setInterval(interval)
            resetSensorTimer()
        }
        if previous.watchMLX != next.watchMLX || previous.watchWhisper != next.watchWhisper ||
            previous.watchOllama != next.watchOllama {
            scanModels(files: true)
        }
        if previous.alert != next.alert, next.alert == .notificationAndRed { requestNotifications() }
        render()
    }

    private func setLogin(_ enabled: Bool) {
        let previous = configuration.launchAtLogin ?? false
        guard previous != enabled else { return }
        if !isolated && !legacyAgent {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {
                dashboard.loginStatus = "macOS could not change the login item. Check System Settings → Login Items."
                return
            }
        }
        var next = configuration
        next.launchAtLogin = enabled
        apply(next)
        if configuration.launchAtLogin != enabled, !isolated && !legacyAgent {
            if previous { try? SMAppService.mainApp.register() }
            else { try? SMAppService.mainApp.unregister() }
        }
        updateLoginStatus()
    }

    private func updateLoginStatus() {
        if isolated {
            dashboard.loginStatus = "Isolated run · system login items are untouched"
        } else if legacyAgent {
            dashboard.loginStatus = "Managed by the MacPulse LaunchAgent"
        } else {
            dashboard.loginStatus = SMAppService.mainApp.status == .requiresApproval
                ? "Allow MacPulse in System Settings → Login Items" : nil
        }
    }

    private func requestNotifications() {
        guard !isolated else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func sendHeatAlert(_ event: HeatEvent) {
        guard configuration.alert == .notificationAndRed else { return }
        let headline = Attribution.cause(hot: true, hasReading: true, leaders: event.leaders,
                                         names: lastModels.visible(using: configuration).names(using: configuration),
                                         gpuBusy: (freshReading?.gpuLoad ?? 0) >= 0.20, past: true)
        let unit = configuration.temperatureUnit
        let maximum = [event.peak.cpuC, event.peak.gpuC].compactMap { $0 }.max()
        let message = "\(headline) \(unit.display(maximum)) · \(number(event.peak.powerW, suffix: " W"))"
        notify(title: "MacPulse · Heat detected", body: message, id: event.id.uuidString, category: "heat")
    }

    private func notify(title: String, body: String, id: String, category: String) {
        let center = UNUserNotificationCenter.current()
        let open = UNNotificationAction(identifier: "open", title: category == "heat" ? "Open Heat Log" : "Open Summary",
                                        options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: [open], intentIdentifiers: [])
        ])
        Task { @MainActor in
            let settings = await center.notificationSettings()
            var allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            if settings.authorizationStatus == .notDetermined, !isolated {
                allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            }
            recordProof("notification \(settings.authorizationStatus.rawValue) alert \(settings.alertSetting.rawValue)")
            guard allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.categoryIdentifier = category
            do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) }
            catch { recordProof("notification delivery failed") }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = UUID(uuidString: response.notification.request.identifier)
        if response.actionIdentifier != UNNotificationDismissActionIdentifier {
            Task { @MainActor in self.showHistory(id) }
        }
        completionHandler()
    }

    private func timer(_ interval: TimeInterval, _ action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func installSignals() {
        var signals = [SIGTERM, SIGINT]
        if dumpURL != nil || proofControl.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
            signals += [SIGUSR1, SIGUSR2]
        }
        for code in signals {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                switch code {
                case SIGUSR1: self.runProofCommand()
                case SIGUSR2: self.togglePopover()
                default:
                    self.signalExit = 128 + code
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            helpers.append(source)
        }
    }

    private func runProofCommand() {
        if let url = proofControl, let raw = try? String(contentsOf: url, encoding: .utf8) {
            let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
            switch parts.first {
            case "dark": appearanceOverride = NSAppearance(named: .darkAqua)
            case "light": appearanceOverride = NSAppearance(named: .aqua)
            case "system": appearanceOverride = nil
            case "panel": showPopover()
            case "settings":
                showSettings(SettingsTab.allCases.first(where: { $0.icon == parts.last }))
            case "history": showHistory()
            case "close":
                popover.performClose(nil)
                Array(windows.values).forEach { $0.close() }
            default: break
            }
        }
        for window in windows.values { window.appearance = appearanceOverride }
        popover.appearance = appearanceOverride
        let result = PillReadings(reading: freshReading, history: history,
                                  count: lastModels.visible(using: configuration).count,
                                  config: configuration, hot: tracker.activeID != nil)
        let popNumber = popover.contentViewController?.view.window?.windowNumber ?? 0
        let windowInfo = windows.map { "\($0.key.rawValue) \($0.value.windowNumber)" }.sorted().joined(separator: "\n")
        let pillInfo: String
        if let button = item.button, let window = button.window {
            let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            pillInfo = "pill \(Int(rect.minX)),\(Int(top - rect.maxY)),\(Int(ceil(rect.width))),\(Int(ceil(rect.height)))"
        } else {
            pillInfo = "pill unavailable"
        }
        let modelInfo = lastModels.visible(using: configuration).map {
            "\(configuration.modelName($0.model)) · \($0.runtime.rawValue) · GPU \(number($0.gpuShare, suffix: "%"))"
        }.joined(separator: "\n")
        let dump = "\(result.accessibilityText)\ninterval \(interval)\npopover \(popNumber)\n\(pillInfo)\n\(windowInfo)\n\(modelInfo)\n"
        if let dumpURL { try? dump.write(to: dumpURL, atomically: true, encoding: .utf8) }
        if proofControl != nil { try? dump.write(to: directory.appendingPathComponent(".proof-state"), atomically: true, encoding: .utf8) }
    }

    private func recordProof(_ message: String) {
        guard let url = proofControl, FileManager.default.fileExists(atPath: url.path) else { return }
        try? message.write(to: directory.appendingPathComponent(".proof-notification"), atomically: true, encoding: .utf8)
    }
}
