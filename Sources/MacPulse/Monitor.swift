import AppKit
import Darwin
import MacPulseCore
import os
import ServiceManagement
import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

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
    private let clean: CleanSession
    private let storage: HistoryStorage
    private let slots: SlotStore
    private var fleetServer: FleetServer?
    private var fleetTimer: Timer?
    private var fleetPoll: Task<Void, Never>?
    private let agentStateURL: URL
    private var agentStateWriter = AgentStateWriter()
    private var agentStateError: String?
    private var minute = MinuteAccumulator()
    private var latestPersistedEvent: Date?
    private var lastPrunedDay: Date?
    private var replayDay: Date?
    private var triggerDay: Date?
    private var todayLoadedAt: Int?
    private var historyGeneration = 0
    private var weeklyTimer: Timer?
    private var pendingWeekly: Date?
    private var pendingPeak = false
    private var lastPeakCapture: Date?
    private var activityTime: Date?
    private var minuteStatus: String?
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
    private var diskTimer: Timer?
    private var diskWatch = DiskWatch(lastAlert: UserDefaults.standard.object(forKey: "lastDiskAlert") as? Date)
    private var diskStatus: String?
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
    private var measuredPanelHeight: CGFloat?

    private lazy var macmon = Macmon(interval: configuration.sampleIntervalMS, onReading: { [weak self] in
        self?.accept($0)
    }, onStatus: { [weak self] in
        self?.macmonStatus = $0
    })

    private enum Surface: String { case settings, history, weekly, clean }
    private var interval: Int { highFrequency ? 1000 : configuration.sampleIntervalMS }
    private var proofControl: URL? { isolated ? directory.appendingPathComponent(".proof-command") : nil }

    init(directory: URL, isolated: Bool, dumpURL: URL?) {
        self.directory = directory
        slots = SlotStore(directory: directory)
        agentStateURL = AgentState.url(in: directory)
        self.isolated = isolated
        self.dumpURL = dumpURL
        clean = CleanSession(directory: directory, isolated: isolated)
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
        storage = HistoryStorage(directory: directory, eventByteLimit: loaded.logBytes)
        super.init()
        clean.diskDidChange = { [weak self] in self?.checkDisk() }
        lockFD = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            NSApp.terminate(nil)
            return
        }
        try? FileManager.default.removeItem(at: agentStateURL)
        do { events = try storage.recent().filter { $0.end >= retentionCutoff } }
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
        let notifications = UNUserNotificationCenter.current()
        notifications.delegate = self
        notifications.setNotificationCategories([
            .init(identifier: "heat", actions: [.init(identifier: "open", title: "Open Heat Log", options: [.foreground])],
                  intentIdentifiers: []),
            .init(identifier: "weekly", actions: [.init(identifier: "open", title: "Open Summary", options: [.foreground])],
                  intentIdentifiers: []),
            .init(identifier: "disk", actions: [.init(identifier: "openClean", title: "Free space", options: [.foreground])],
                  intentIdentifiers: [])
        ])
        installWindowMenu()
        pruneHistory()
        scheduleWeekly()
        updateLoginStatus()
        render()
        installSignals()
        startFleet()
        macmon.start()
        scanModels(files: true)
        discoveryTimer = timer(configuration.modelScanSeconds) { [weak self] in self?.scanModels(files: true) }
        resetSensorTimer()
        checkDisk()
        diskTimer = timer(60) { [weak self] in self?.checkDisk() }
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
        diskTimer?.invalidate()
        weeklyTimer?.invalidate()
        storage.flush(minute.current, event: tracker.activeID.flatMap { id in events.first { $0.id == id } })
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        fleetTimer?.invalidate()
        fleetPoll?.cancel()
        fleetServer?.stop()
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
        popover.contentViewController = NSHostingController(rootView: CleanPopover(session: clean,
            live: LivePanel(dashboard: dashboard, openHistory: { [weak self] in self?.showHistory($0) },
                openSettings: { [weak self] in self?.showSettings() }, openClean: { [weak self] in self?.openClean() },
                quit: { NSApp.terminate(nil) }, resized: { [weak self] height in
                    DispatchQueue.main.async {
                        guard let self, self.popover.isShown, !self.clean.panelActive else { return }
                        self.measuredPanelHeight = height
                        self.resizePanel()
                    }
                }),
            goLive: { [weak self] in
                self?.clean.panelActive = false
                self?.resizePanel()
                self?.pauseHiddenCleanScan()
            }, expand: { [weak self] in self?.showCleanWindow() }
        ))
        popover.contentSize = NSSize(width: PanelTheme.width, height: panelHeight)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updateCadence()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        measuredPanelHeight = nil
        updateCadence()
    }

    private func openClean() {
        clean.open()
        if let window = windows[.clean], window.isVisible, !window.isMiniaturized {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        showPopover()
        resizePanel()
    }

    @objc private func showCleanWindow() {
        clean.open()
        showWindow(.clean, title: "MacPulse Clean", size: NSSize(width: 760, height: 620)) {
            CleanView(session: clean, expanded: true, goLive: {}, expand: {})
        }
        windows[.clean]?.contentMinSize = NSSize(width: 480, height: 420)
    }

    private func installWindowMenu() {
        let menu = NSApp.mainMenu ?? NSMenu()
        let windows = NSApp.windowsMenu ?? NSMenu(title: "Window")
        if NSApp.windowsMenu == nil {
            let item = NSMenuItem()
            item.submenu = windows
            menu.addItem(item)
            NSApp.mainMenu = menu
            NSApp.windowsMenu = windows
        }
        let item = NSMenuItem(title: "Open Clean", action: #selector(showCleanWindow), keyEquivalent: "")
        item.target = self
        windows.addItem(item)
    }

    private func showSettings(_ tab: SettingsTab? = nil) {
        if let tab { dashboard.settingsTab = tab }
        updateLoginStatus()
        showWindow(.settings, title: "MacPulse Settings", size: NSSize(width: 485, height: 446)) {
            SettingsView(dashboard: dashboard, change: { [weak self] in self?.apply($0) },
                         login: { [weak self] in self?.setLogin($0) },
                         export: { [weak self] in self?.exportCSV() },
                         openSummary: { [weak self] in self?.showWeekly() },
                         loadTriggers: { [weak self] in self?.loadTriggerMinutes() })
        }
    }

    private func showHistory(_ event: UUID? = nil) {
        dashboard.replaySelection = event
        showWindow(.history, title: "Heat log", size: NSSize(width: 735, height: 570)) {
            HistoryView(dashboard: dashboard, openSummary: { [weak self] in self?.showWeekly() },
                        loadDay: { [weak self] in self?.loadReplayDay($0) })
        }
    }

    private func showWeekly() {
        showWindow(.weekly, title: "Weekly heat calendar", size: NSSize(width: 710, height: 330)) {
            WeeklyView(dashboard: dashboard, openEvent: { [weak self] in self?.showHistory($0) })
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
            window.setContentSize(size)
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
        if surface == .history { replayDay = nil }
        window.contentViewController = nil
        updateCadence()
    }

    func windowDidMiniaturize(_ notification: Notification) { updateCadence() }
    func windowDidDeminiaturize(_ notification: Notification) { updateCadence() }
    func applicationDidHide(_ notification: Notification) { updateCadence() }
    func applicationDidUnhide(_ notification: Notification) { updateCadence() }

    private func pauseHiddenCleanScan() {
        let window = windows[.clean]
        let visible = !NSApp.isHidden && (popover.isShown && clean.panelActive ||
                                        window?.isVisible == true && window?.isMiniaturized == false)
        if !visible && clean.phase == .scanning { clean.stop() }
    }

    private func updateCadence() {
        pauseHiddenCleanScan()
        let visible = popover.isShown || windows.values.contains { $0.isVisible && !$0.isMiniaturized }
        if highFrequency != visible {
            highFrequency = visible
            macmon.setInterval(interval)
            resetSensorTimer()
            activityGeneration += 1
            activityTimer?.invalidate()
            activityTimer = nil
            activity = nil
            activityTime = nil
            historyGeneration += 1
            if visible {
                dashboard.history.events = events
                loadArchivedEvents()
                loadToday()
                sampleActivity()
                scanModels(files: true)
                activityTimer = timer(2) { [weak self] in self?.sampleActivity() }
            } else {
                latestLeaders = nil
                gpuShares = nil
                dashboard.live = LiveReadings()
                dashboard.history = HistoryPresentation()
                todayLoadedAt = nil
                triggerDay = nil
                replayDay = nil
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
        let names = activityNames(latestLeaders)
        if reading != nil || values.thermal >= .serious {
            if let completed = minute.accept(time: sample.time, values: values,
                                             pressure: reading?.memory.pressurePercent,
                                             pressureLevel: reading?.memory.pressureLevel, processes: names) {
                storage.append(completed) { [weak self] error in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.minuteStatus = error == nil ? nil : "Could not save minute history."
                        self.pruneHistory()
                        self.loadToday()
                        if let replayDay = self.replayDay, HeatWeek.calendar.isDateInToday(replayDay) {
                            self.loadReplayDay(replayDay, force: true)
                        }
                        if self.windows[.settings]?.isVisible == true, self.dashboard.settingsTab == .triggers {
                            self.loadTriggerMinutes(force: true)
                        }
                    }
                }
            }
        }
        if let change = tracker.observe(values, at: sample.time, history: leadIn(),
                                        maximumGap: Double(interval) / 1000 * 2 + 1) {
            switch change {
            case .started(var event):
                event.triggers = RecordedTriggers(configuration)
                event.agentHolds = observedHolds(at: sample.time)
                let active = history.filter { $0.time >= event.start }.map(ReplayPoint.init)
                event.peakSample = active.max { $1.isHigherLoad(than: $0) } ?? ReplayPoint(sample)
                event.timeline = [ReplayPoint(sample)]
                event.modelNames = lastModels.visible(using: configuration).names(using: configuration)
                save(event, persist: true)
                captureLeaders(for: event.id, at: event.peakSample?.time ?? sample.time, crossing: true)
            case .updated(var event):
                if let previous = events.first(where: { $0.id == event.id }) {
                    event.leaders = previous.leaders
                    event.peakLeaders = previous.peakLeaders
                    event.peakActivityTime = previous.peakActivityTime
                    event.modelNames = previous.modelNames
                    event.triggers = previous.triggers
                    let recorded = previous.agentHolds ?? []
                    let knownIDs = Set(recorded.map(\.id))
                    let newHolds = event.ended ? [] : observedHolds(at: sample.time).filter { !knownIDs.contains($0.id) }
                    event.agentHolds = Array((recorded + newHolds).suffix(128))
                    let point = ReplayPoint(sample)
                    event.peakSample = previous.peakSample.flatMap { point.isHigherLoad(than: $0) ? nil : $0 } ?? point
                    if let sum = event.peakActivityTime, let peak = event.peakSample, abs(peak.time.timeIntervalSince(sum)) > 5 {
                        event.peakLeaders = nil
                        event.peakActivityTime = nil
                    }
                    var timeline = previous.timeline ?? []
                    if event.ended || point.time.timeIntervalSince(timeline.last?.time ?? .distantPast) >= 3.9 {
                        if timeline.count >= 480 {
                            timeline = timeline.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
                        }
                        timeline.append(point)
                    }
                    event.timeline = timeline
                    let persist = event.ended || sample.time.timeIntervalSince(latestPersistedEvent ?? .distantPast) >= 15
                    save(event, persist: persist)
                    if !event.ended, let peak = event.peakSample, peak.time == point.time {
                        captureLeaders(for: event.id, at: point.time, crossing: false)
                    }
                }
            }
        }
        fleetServer?.update(reading: freshReading)
        publishAgentState(at: sample.time)
        render()
    }

    private func observedHolds(at time: Date) -> [ObservedHold] {
        ((try? slots.status()) ?? []).filter { $0.claimedAt <= time && time < $0.expiresAt }
            .map { ObservedHold(hold: $0, observedAt: time) }
    }

    private func publishAgentState(at time: Date) {
        let reading = freshReading
        let models = lastModels.visible(using: configuration).map {
            AgentModel(name: configuration.modelName($0.model), runtime: $0.runtime,
                       memoryBytes: $0.resident, gpuSharePercent: $0.gpuShare)
        }
        let state = AgentState(publishedAt: time,
                               sample: SystemSample(time: reading == nil ? time : lastSample?.time ?? time,
                                                    reading: reading, thermal: thermal),
                               intervalSeconds: Double(interval) / 1000,
                               heatEventOngoing: tracker.activeID != nil, models: models, fleet: dashboard.fleet)
        do {
            try agentStateWriter.publish(state, to: agentStateURL, uptime: ProcessInfo.processInfo.systemUptime)
            agentStateError = nil
        } catch {
            agentStateError = "Could not publish agent status."
        }
    }

    private func startFleet() {
        do {
            guard let configuration = try FleetConfiguration.load(in: directory) else { return }
            fleetServer = FleetServer.start(configuration: configuration, slots: slots)
            let reader = FleetReader(configuration: configuration)
            dashboard.fleet = reader.unavailable
            publishAgentState(at: .now)
            guard reader.hasPollablePeers else { return }
            pollFleet(reader)
            fleetTimer = timer(FleetReader.pollInterval) { [weak self] in self?.pollFleet(reader) }
            fleetTimer?.tolerance = 0
        } catch {
            Logger(subsystem: Self.agentLabel, category: "fleet")
                .error("Fleet configuration unavailable. \(error.localizedDescription, privacy: .public)")
        }
    }

    private func pollFleet(_ reader: FleetReader) {
        guard fleetPoll == nil else { return }
        fleetPoll = Task { [weak self] in
            let snapshot = await reader.poll()
            guard let self, !Task.isCancelled else { return }
            self.fleetPoll = nil
            self.dashboard.fleet = snapshot
            self.publishAgentState(at: .now)
        }
    }

    private func leadIn() -> [SystemSample] {
        let stride = max(1, 4000 / interval)
        return history.reversed().enumerated().compactMap {
            $0.offset.isMultiple(of: stride) ? $0.element : nil
        }.reversed()
    }

    private func accept(_ reading: MacmonReading) {
        lastSample = SystemSample(reading: reading, thermal: Thermal(ProcessInfo.processInfo.thermalState))
        receive(reading)
    }

    private func save(_ event: HeatEvent, persist: Bool) {
        if let index = events.firstIndex(where: { $0.id == event.id }) { events[index] = event }
        else {
            events.insert(event, at: 0)
            if events.count > 10 { events.removeLast() }
        }
        if highFrequency { mergeVisibleEvents([event]) }
        guard persist else { return }
        latestPersistedEvent = .now
        storage.save(event) { [weak self] error in
            DispatchQueue.main.async { self?.logStatus = error == nil ? nil : "Could not write the heat log." }
        }
    }

    private func captureLeaders(for id: UUID, at peakTime: Date, crossing: Bool) {
        if !crossing {
            guard !pendingPeak, peakTime.timeIntervalSince(lastPeakCapture ?? .distantPast) >= 5 else { return }
            if let leaders = latestLeaders, let time = activityTime, abs(peakTime.timeIntervalSince(time)) <= 2.2 {
                recordLeaders(leaders, id: id, at: time, crossing: false)
                lastPeakCapture = peakTime
                return
            }
        }
        pendingPeak = true
        lastPeakCapture = .now
        let window = configuration.snapshotSeconds
        snapshotQueue.async { [weak self] in
            let baseline = ActivitySnapshot()
            self?.snapshotQueue.asyncAfter(deadline: .now() + window) { [weak self] in
                let leaders = ActivitySnapshot().leaders(since: baseline)
                let middle = Date().addingTimeInterval(-leaders.windowSeconds / 2)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pendingPeak = false
                    self.recordLeaders(leaders, id: id, at: middle, crossing: crossing)
                    if let event = self.events.first(where: { $0.id == id }), let peak = event.peakSample,
                       !event.ended, abs(peak.time.timeIntervalSince(middle)) > 3,
                       abs(Date().timeIntervalSince(peak.time)) <= 5 {
                        self.captureLeaders(for: id, at: peak.time, crossing: false)
                    }
                }
            }
        }
    }

    private func recordLeaders(_ leaders: ProcessLeaders, id: UUID, at time: Date, crossing: Bool) {
        guard var event = events.first(where: { $0.id == id }) else { return }
        let peak = event.peakSample?.time ?? event.start
        let previousDistance = event.peakActivityTime.map { abs(peak.timeIntervalSince($0)) } ?? .infinity
        let distance = abs(peak.timeIntervalSince(time))
        if distance <= 5 && distance <= previousDistance {
            event.peakLeaders = leaders
            event.peakActivityTime = time
        }
        if crossing { event.leaders = leaders }
        let models = lastModels.visible(using: configuration).names(using: configuration)
        event.modelNames = (event.modelNames ?? [:]).merging(models) { existing, _ in existing }
        minute.label(time: time, names: activityNames(leaders), watts: freshReading?.heatPower)
        save(event, persist: true)
        if crossing { sendHeatAlert(event) }
        render()
    }

    private func activityNames(_ leaders: ProcessLeaders?) -> [String] {
        guard let leaders else { return [] }
        let models = lastModels.visible(using: configuration).names(using: configuration)
        var seen: Set<String> = []
        return Array((leaders.energy + leaders.cpu + leaders.gpu).compactMap {
            let name = models[$0.pid] ?? $0.name
            return seen.insert(name).inserted ? name : nil
        }.prefix(3))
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
                self.activityTime = Date().addingTimeInterval(-(leaders?.windowSeconds ?? 0) / 2)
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
            let agentHolds: [SlotHold]?
            do { agentHolds = try slots.status() }
            catch { agentHolds = nil }
            dashboard.live = LiveReadings(sample: SystemSample(time: lastSample?.time ?? .now, reading: reading,
                                                              thermal: thermal),
                                          history: history, models: lastModels, leaders: latestLeaders,
                                          activeEvent: active, agentHolds: agentHolds,
                                          loadAverage1m: FleetSummary.currentLoadAverage(),
                                          status: [diskStatus, macmonStatus, configStatus, logStatus, minuteStatus, agentStateError].compactMap { $0 })
        }
    }

    private func apply(_ next: Configuration) {
        guard next != configuration else { return }
        var next = next
        if configuration.weeklySummary != next.weeklySummary, next.weeklySummary {
            next.lastWeeklySummary = .now
        }
        do {
            try next.save(to: configURL)
            configStatus = nil
            dashboard.configurationError = nil
        } catch {
            configStatus = "Could not save settings."
            dashboard.configurationError = configStatus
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
        if previous.diskFreeAlertGB != next.diskFreeAlertGB { checkDisk() }
        if previous.retentionDays != next.retentionDays {
            pruneHistory(force: true)
            loadArchivedEvents()
        }
        if previous.weeklySummary != next.weeklySummary {
            if next.weeklySummary { requestNotifications() }
            scheduleWeekly()
        }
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
                                         names: event.modelNames ?? [:],
                                         gpuBusy: (event.peakSample?.gpuLoad ?? 0) >= 0.20, past: true)
        let unit = configuration.temperatureUnit
        let maximum = [event.peak.cpuC, event.peak.gpuC].compactMap { $0 }.max()
        let message = "\(headline) \(unit.display(maximum)) · \(number(event.peak.powerW, suffix: " W"))"
        notify(title: "MacPulse · Heat detected", body: message, id: event.id.uuidString, category: "heat")
    }

    private func checkDisk() {
        let disk = DiskSpace.read()
        fleetServer?.update(disk: disk)
        dashboard.fleetDisk = disk
        guard let disk else { return }
        let threshold = configuration.diskFreeAlertGB
        let free = disk.freeGB.formatted(.number.precision(.fractionLength(1)))
        let previous = diskStatus
        diskStatus = disk.isLow(thresholdGB: threshold) ? "Disk space low: \(free) GB free" : nil
        if diskWatch.update(disk, thresholdGB: threshold, at: .now) {
            if !isolated { UserDefaults.standard.set(diskWatch.lastAlert, forKey: "lastDiskAlert") }
            if configuration.alert == .notificationAndRed {
                let limit = threshold.formatted(.number.precision(.fractionLength(0)))
                notify(title: "MacPulse · Disk space low",
                       body: "\(free) GB free, below your \(limit) GB warning. Apps that need free space may stop working.",
                       id: "disk-\(UUID().uuidString)", category: "disk")
            }
        }
        if diskStatus != previous { render() }
    }

    private func notify(title: String, body: String, id: String, category: String) {
        let center = UNUserNotificationCenter.current()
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
        let category = response.notification.request.content.categoryIdentifier
        let weekly = category == "weekly"
        if response.actionIdentifier != UNNotificationDismissActionIdentifier {
            Task { @MainActor in
                if category == "disk" { self.openClean() }
                else if weekly { self.showWeekly() }
                else { self.showHistory(id) }
            }
        }
        completionHandler()
    }

    private var panelHeight: CGFloat {
        let available = (item.button?.window?.screen?.visibleFrame.height ?? 720) - 44
        let desired = clean.panelActive ? PanelTheme.height : measuredPanelHeight.map(ceil) ?? PanelTheme.height
        return min(desired, max(260, available))
    }

    private func resizePanel() {
        let height = panelHeight
        if abs(popover.contentSize.height - height) > 1 {
            popover.contentSize = NSSize(width: PanelTheme.width, height: height)
        }
    }

    private var retentionCutoff: Date {
        HeatWeek.calendar.date(byAdding: .day, value: -configuration.retentionDays, to: .now) ?? .now
    }

    private func pruneHistory(force: Bool = false) {
        let day = HeatWeek.calendar.startOfDay(for: .now)
        guard force || lastPrunedDay != day else { return }
        lastPrunedDay = day
        let cutoff = retentionCutoff
        events.removeAll { $0.end < cutoff && $0.id != tracker.activeID }
        if highFrequency { dashboard.history.events.removeAll { $0.end < cutoff } }
        storage.prune(before: cutoff) { [weak self] error in
            DispatchQueue.main.async {
                if error != nil {
                    self?.lastPrunedDay = nil
                    self?.minuteStatus = "Could not prune history."
                }
            }
        }
    }

    private func mergeVisibleEvents(_ source: [HeatEvent]) {
        var items = Dictionary(uniqueKeysWithValues: dashboard.history.events.map { ($0.id, $0) })
        for event in source { items[event.id] = event }
        dashboard.history.events = items.values.sorted { $0.start > $1.start }
    }

    private func loadArchivedEvents() {
        let generation = historyGeneration
        storage.loadEvents { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.highFrequency, self.historyGeneration == generation else { return }
                switch result {
                case .success(let (archived, size)):
                    let byID = Dictionary(uniqueKeysWithValues: self.events.map { ($0.id, $0) })
                    self.mergeVisibleEvents(archived.filter { $0.end >= self.retentionCutoff && byID[$0.id] == nil })
                    self.dashboard.history.logBytes = size
                case .failure:
                    self.logStatus = "Could not read the heat log."
                }
            }
        }
    }

    private func loadToday() {
        guard highFrequency, let day = HeatWeek.calendar.dateInterval(of: .day, for: .now) else { return }
        let now = MinuteSummary.index(.now)
        guard todayLoadedAt != now else { return }
        todayLoadedAt = now
        readMinutes(day) { [weak self] rows in self?.dashboard.history.todayMinutes = rows }
    }

    private func loadReplayDay(_ time: Date, force: Bool = false) {
        guard let day = HeatWeek.calendar.dateInterval(of: .day, for: time),
              force || replayDay != day.start else { return }
        replayDay = day.start
        readMinutes(day) { [weak self] rows in
            guard let self, self.replayDay == day.start else { return }
            self.dashboard.history.replayMinutes = rows
        }
    }

    private func loadTriggerMinutes(force: Bool = false) {
        let calendar = HeatWeek.calendar
        let now = Date()
        let day = calendar.startOfDay(for: now)
        guard force || triggerDay != day,
              let start = calendar.date(byAdding: .day, value: -7, to: now) else { return }
        triggerDay = day
        readMinutes(DateInterval(start: start, end: now)) { [weak self] rows in
            self?.dashboard.history.triggerMinutes = rows
        }
    }

    private func readMinutes(_ interval: DateInterval, receive: @escaping ([MinuteSummary]) -> Void) {
        let generation = historyGeneration
        storage.loadMinutes(in: interval) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.highFrequency, self.historyGeneration == generation else { return }
                switch result {
                case .success(var rows):
                    if let current = self.minute.current, interval.contains(current.time),
                       rows.last?.id != current.id { rows.append(current) }
                    receive(rows)
                case .failure: self.minuteStatus = "Could not read minute history."
                }
            }
        }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "MacPulse Heat Log.csv"
        guard let window = windows[.settings] else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            let unit = self.configuration.temperatureUnit
            let cutoff = self.retentionCutoff
            let current = Dictionary(uniqueKeysWithValues: self.events.map { ($0.id, $0) })
            self.storage.loadEvents { result in
                do {
                    var rows = Dictionary(uniqueKeysWithValues: try result.get().0.map { ($0.id, $0) })
                    rows.merge(current) { _, latest in latest }
                    try HeatCSV.encode(rows.values.filter { $0.end >= cutoff }, unit: unit).write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    DispatchQueue.main.async { self.dashboard.configurationError = "Could not export the heat log." }
                }
            }
        }
    }

    private func scheduleWeekly() {
        weeklyTimer?.invalidate()
        weeklyTimer = nil
        guard configuration.weeklySummary else { return }
        let now = Date()
        let calendar = HeatWeek.calendar
        guard let next = HeatWeek.nextDelivery(after: now, calendar: calendar),
              let due = calendar.date(byAdding: .day, value: -7, to: next) else { return }
        if let last = configuration.lastWeeklySummary, last < due { deliverWeekly(due) }
        if configuration.lastWeeklySummary == nil {
            var nextConfig = configuration
            nextConfig.lastWeeklySummary = now
            apply(nextConfig)
        }
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleWeekly() }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        weeklyTimer = timer
    }

    private func deliverWeekly(_ due: Date) {
        guard pendingWeekly != due,
              let day = HeatWeek.calendar.dateInterval(of: .weekOfYear, for: due)?.start else { return }
        pendingWeekly = due
        storage.loadEvents { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingWeekly = nil
                guard self.configuration.weeklySummary, case .success(let (events, _)) = result else { return }
                let week = HeatWeek(containing: day.addingTimeInterval(-1), events: events)
                var config = self.configuration
                config.lastWeeklySummary = due
                self.apply(config)
                let body = "Hot for \(duration(week.totalSeconds)) across \(week.events.count) events." +
                    (week.leaders.first.map { " Top process · \($0.name)." } ?? "")
                self.notify(title: "MacPulse · Weekly summary", body: body, id: "weekly-\(Int(due.timeIntervalSince1970))",
                            category: "weekly")
            }
        }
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
            case "clean": openClean()
            case "clean-scan": clean.scan()
            case "settings":
                showSettings(SettingsTab.allCases.first(where: { $0.icon == parts.last }))
            case "history": showHistory(parts.dropFirst().first.flatMap(UUID.init(uuidString:)))
            case "weekly": showWeekly()
            case "capture":
                if parts.count == 2 { captureProofView(parts[1]) }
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

    /// Capture this instance’s actual view hierarchy without access to any other windows.
    private func captureProofView(_ name: String) {
        let view: NSView?
        switch name {
        case "pill": view = pill
        case "popover":
            view = popover.contentViewController?.view.window?.contentView
        default:
            view = Surface(rawValue: name).flatMap { windows[$0]?.contentView?.superview }
        }
        guard let view, let window = view.window, window.isVisible,
              view.bounds.width > 0, view.bounds.height > 0 else { return }
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        let scale = window.backingScaleFactor
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(bounds.width * scale)),
            pixelsHigh: Int(ceil(bounds.height * scale)), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return }
        bitmap.size = bounds.size
        view.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: directory.appendingPathComponent(".proof-capture.png"), options: .atomic)
    }

    private func recordProof(_ message: String) {
        guard let url = proofControl, FileManager.default.fileExists(atPath: url.path) else { return }
        try? message.write(to: directory.appendingPathComponent(".proof-notification"), atomically: true, encoding: .utf8)
    }
}
