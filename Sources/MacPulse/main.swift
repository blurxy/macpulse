import AppKit

MainActor.assumeIsolated {
    let arguments = CommandLine.arguments.dropFirst()
    func option(_ name: String) -> URL? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.endIndex else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    // When the LaunchAgent is installed, every launch (Finder, `open`, Login Items) hands off to launchd,
    // so the running copy is always the supervised one that comes back after a crash or kill.
    let label = "app.macpulse.monitor"
    let agent = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    if arguments.isEmpty, ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != label,
       FileManager.default.fileExists(atPath: agent.path) {
        let kickstart = Process()
        kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        kickstart.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
        if (try? kickstart.run()) != nil {
            kickstart.waitUntilExit()
            if kickstart.terminationStatus == 0 { exit(0) }
        }
    }

    let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacPulse")
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let monitor = Monitor(directory: option("--data-directory") ?? support, dumpURL: option("--dump-menu"))
    application.delegate = monitor
    withExtendedLifetime(monitor) { application.run() }
}
