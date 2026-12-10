import AppKit
import MacPulseCore

MainActor.assumeIsolated {
    let arguments = CommandLine.arguments.dropFirst()
    func option(_ name: String) -> URL? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.endIndex else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }

    if let destination = option("--render-fleet-fixtures") {
        _ = NSApplication.shared
        do { try PanelProof.renderFleet(in: destination) }
        catch {
            FileHandle.standardError.write(Data("Fleet screenshots could not be rendered.\n".utf8))
            exit(1)
        }
        exit(0)
    }

    if let destination = option("--render-clean-fixtures") {
        _ = NSApplication.shared
        do { try CleanProof.render(in: destination) }
        catch {
            FileHandle.standardError.write(Data("Clean screenshots could not be rendered.\n".utf8))
            exit(1)
        }
        exit(0)
    }

    if let destination = option("--render-clean-v2") ?? option("--render-clean-live"),
       let data = option("--data-directory") {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                if arguments.contains("--render-clean-v2") {
                    try await CleanProof.renderV2(in: destination, data: data, fixtureHome: option("--fixture-home"))
                } else {
                    try await CleanProof.renderLive(in: destination, data: data)
                }
            }
            catch {
                FileHandle.standardError.write(Data("Live Clean proof failed.\n".utf8))
                exit(1)
            }
            exit(0)
        }
        application.run()
        exit(0)
    }

    let support = MacPulseData.directory
    let label = Monitor.agentLabel
    let legacyAgent = arguments.isEmpty && FileManager.default.fileExists(atPath: Monitor.agentFile.path)
    if legacyAgent {
        let isAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
        let login = (try? Configuration.load(from: support.appendingPathComponent("config.json")))?.launchAtLogin != false
        if isAgent, !login { exit(0) }
        if !isAgent, login {
            let kickstart = Process()
            kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            kickstart.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
            if (try? kickstart.run()) != nil {
                kickstart.waitUntilExit()
                if kickstart.terminationStatus == 0 { exit(0) }
            }
        }
    }

    let dataDirectory = option("--data-directory")
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let monitor = Monitor(directory: dataDirectory ?? support, isolated: dataDirectory != nil,
                          dumpURL: option("--dump-menu"))
    application.delegate = monitor
    withExtendedLifetime(monitor) { application.run() }
}
