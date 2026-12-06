import AppKit

MainActor.assumeIsolated {
    let arguments = CommandLine.arguments.dropFirst()
    func option(_ name: String) -> URL? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.endIndex else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacPulse")
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let monitor = Monitor(directory: option("--data-directory") ?? support, dumpURL: option("--dump-menu"))
    application.delegate = monitor
    withExtendedLifetime(monitor) { application.run() }
}
