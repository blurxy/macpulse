import AppKit
import Darwin
import MacPulseCore

@MainActor
final class Monitor: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let configURL: URL
    private let dumpURL: URL?
    private let config: Configuration
    private let log: HeatLog
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let snapshotQueue = DispatchQueue(label: "MacPulse.heat", qos: .userInitiated)
    private let scanner = ModelScanner()
    private var tracker: HeatTracker
    private var history: [SystemSample] = []
    private var events: [HeatEvent] = []
    private var helpers: [DispatchSourceSignal] = []
    private var slowTimer: Timer?
    private var fastTimer: Timer?
    private var sensorTimer: Timer?
    private var thermalObserver: NSObjectProtocol?
    private var modelScanPending = false
    private var modelScanQueued = false
    private var dumpRequested = false
    private var menuOpen = false
    private var models: [ModelRow] = []
    private var lastSample: SystemSample?
    private var thermal = Thermal(ProcessInfo.processInfo.thermalState)
    private var macmonStatus: String? = "Starting macmon…"
    private var configStatus: String?
    private var logStatus: String?
    private var lockFD: Int32 = -1
    /// Set when a signal, not the Quit item, ends the app. A non-zero exit tells launchd to restart it.
    private var signalExit: Int32?
    private lazy var macmon = Macmon(interval: config.sampleIntervalMS, onReading: { [weak self] in
        self?.accept($0)
    }, onStatus: { [weak self] in
        self?.macmonStatus = $0
    })

    init(directory: URL, dumpURL: URL?) {
        let configURL = directory.appendingPathComponent("config.json")
        self.configURL = configURL
        self.dumpURL = dumpURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            config = try Configuration.load(from: configURL)
        } catch {
            config = Configuration()
            configStatus = "Could not read or create config. Using defaults."
        }
        tracker = HeatTracker(config: config)
        log = HeatLog(url: directory.appendingPathComponent("heatlog.jsonl"), limit: config.logBytes)
        super.init()
        lockFD = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            NSApp.terminate(nil)
            return
        }
        do {
            events = try log.recent()
        } catch {
            logStatus = "Could not read the heat log."
        }
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.button?.toolTip = "MacPulse"
        render()
        installSignals()
        macmon.start()
        scanModels(files: true)
        slowTimer = timer(config.modelScanSeconds) { [weak self] in self?.scanModels() }
        sensorTimer = timer(Double(config.sampleIntervalMS) / 1000) { [weak self] in
            guard let self, self.freshReading == nil else { return }
            self.receive(nil)
        }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.receive(self.freshReading)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        slowTimer?.invalidate()
        fastTimer?.invalidate()
        sensorTimer?.invalidate()
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        macmon.stop()
        if lockFD >= 0 { close(lockFD) }
        if let signalExit { exit(signalExit) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        render()
        scanModels(files: true)
        fastTimer = timer(config.snapshotSeconds) { [weak self] in self?.scanModels() }
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        fastTimer?.invalidate()
        fastTimer = nil
    }

    @objc func quit() { NSApp.terminate(nil) }

    @objc func revealConfig() {
        NSWorkspace.shared.activateFileViewerSelecting([configURL])
    }

    @objc func openLog() {
        if !FileManager.default.fileExists(atPath: log.url.path) {
            try? Data().write(to: log.url, options: .withoutOverwriting)
        }
        openLogFile(log.url)
    }

    @objc func openArchive() { openLogFile(log.archive) }

    private func openLogFile(_ url: URL) {
        // Ask Launch Services to open JSONL, then fall back to the built-in text editor.
        if !NSWorkspace.shared.open(url) {
            let editor = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    private var freshReading: MacmonReading? {
        guard let lastSample,
              Date().timeIntervalSince(lastSample.time) < Double(config.sampleIntervalMS) / 500 else { return nil }
        return lastSample.reading
    }

    private func receive(_ reading: MacmonReading?) {
        thermal = Thermal(ProcessInfo.processInfo.thermalState)
        let sample = SystemSample(reading: reading, thermal: thermal)
        history.append(sample)
        let oldest = sample.time.addingTimeInterval(-300)
        let discard = history.prefix { $0.time < oldest }.count
        if discard > 0 { history.removeFirst(discard) }

        if let change = tracker.observe(HeatValues(sample), at: sample.time, history: history) {
            switch change {
            case .started(let event):
                save(event)
                captureLeaders(for: event.id)
            case .updated(let event):
                if let previous = events.first(where: { $0.id == event.id }) {
                    var updated = event
                    updated.leaders = previous.leaders
                    save(updated)
                }
            }
        }
        render()
    }

    private func accept(_ reading: MacmonReading) {
        lastSample = SystemSample(reading: reading, thermal: Thermal(ProcessInfo.processInfo.thermalState))
        receive(reading)
    }

    private func save(_ event: HeatEvent) {
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            events[index] = event
        } else {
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
        let window = config.snapshotSeconds
        snapshotQueue.async { [weak self] in
            let baseline = ActivitySnapshot()
            self?.snapshotQueue.asyncAfter(deadline: .now() + window) { [weak self] in
                let leaders = ActivitySnapshot().leaders(since: baseline)
                DispatchQueue.main.async {
                    guard let self, var event = self.events.first(where: { $0.id == id }) else { return }
                    event.leaders = leaders
                    self.save(event)
                    self.render()
                }
            }
        }
    }

    private func scanModels(files: Bool = false) {
        if modelScanPending {
            modelScanQueued = modelScanQueued || files
            return
        }
        modelScanPending = true
        let interval = config.modelScanSeconds
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            self.models = await self.scanner.scan(files: files, every: interval)
            self.modelScanPending = false
            self.render()
            if self.modelScanQueued {
                self.modelScanQueued = false
                self.scanModels(files: true)
            } else if self.dumpRequested, let url = self.dumpURL {
                self.dumpRequested = false
                self.populateMenu()
                do {
                    try MenuDisplay.dump(self.menu).write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    fputs("Could not write the menu dump.\n", stderr)
                }
            }
        }
    }

    private func populateMenu() {
        let desired = NSMenu()
        MenuDisplay.rows(into: desired, target: self, models: models, scanning: modelScanPending,
                         reading: freshReading, thermal: thermal, events: events,
                         status: [macmonStatus, configStatus, logStatus].compactMap { $0 },
                         hasArchive: FileManager.default.fileExists(atPath: log.archive.path))
        MenuDisplay.update(menu, using: desired)
    }

    private func render() {
        let title = MenuDisplay.title(freshReading, models: models.count, thermal: thermal)
        if item.button?.attributedTitle != title { item.button?.attributedTitle = title }
        if menuOpen || menu.items.isEmpty { populateMenu() }
    }

    private func timer(_ interval: TimeInterval, _ action: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func showProofMenu() {
        guard !menuOpen else { return }
        let dismiss = Timer(timeInterval: 4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.menu.cancelTracking() }
        }
        RunLoop.main.add(dismiss, forMode: .eventTracking)
        item.button?.performClick(nil)
        dismiss.invalidate()
    }

    private func installSignals() {
        let signals = dumpURL == nil ? [SIGTERM, SIGINT] : [SIGTERM, SIGINT, SIGUSR1, SIGUSR2]
        for code in signals {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler { [weak self] in
                if code == SIGUSR1 {
                    self?.dumpRequested = true
                    self?.scanModels(files: true)
                } else if code == SIGUSR2 {
                    self?.showProofMenu()
                } else {
                    self?.signalExit = 128 + code
                    NSApp.terminate(nil)
                }
            }
            source.resume()
            helpers.append(source)
        }
    }
}
