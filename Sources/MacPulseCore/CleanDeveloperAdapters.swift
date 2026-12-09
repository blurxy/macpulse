import Darwin
import Foundation

struct CleanDeveloperAdapters {
    let catalog: CleanCatalog
    var home: URL { catalog.home }
    private let builds = ["xcode", "xcodebuild", "swift", "swiftc", "swift-frontend", "clang", "xcbuild", "xcbbuildservice"]
    private let javascript = ["npm", "npx", "pnpm", "yarn", "corepack"]
    private let python = ["pip", "pip3", "uv", "uvx"]

    func rows(root: CleanLocation, map: CleanMapRow, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        switch root.components.joined(separator: "/") {
        case ".npm/_cacache":
            guard state.idle(javascript), npmUsesDefault() else {
                return [catalog.report(map, owner: "npm", reason: "The configured default cache or writer quiescence could not be verified.")]
            }
            return ["content-v2", "index-v5"].compactMap { name in
                let entry = root.child(name)
                guard catalog.identity(entry)?.isDirectory == true, filesIdle(entry, deadline: deadline) else { return nil }
                return catalog.candidate(entry, rule: .npm, owner: "npm",
                    evidence: "Default npm content-addressed download cache. No JavaScript writers observed.",
                    effect: "npm fetches needed downloads again. Installed packages stay.", deadline: deadline)
            }.orReport(catalog.report(map, owner: "npm", reason: "No independently verified download subtree was found."))
        case "Library/Caches/pip":
            guard state.idle(python, slot: .heavyBuild), pipUsesDefault() else {
                return [catalog.report(map, owner: "pip", reason: "The configured default cache or build activity could not be verified.")]
            }
            return ["http-v2", "wheels"].flatMap { leaf in
                catalog.children(root.child(leaf), limit: 16).compactMap { entry in
                    guard filesIdle(entry, deadline: deadline) else { return nil }
                    return catalog.candidate(entry, rule: .pip, owner: "pip", title: "pip \(leaf) · \(entry.name)",
                        evidence: "Default pip cache in a recognized format. No Python installer or build observed.",
                        effect: "Needed downloads or wheel builds repeat at install time.", deadline: deadline)
                }
            }.orReport(catalog.report(map, owner: "pip", reason: "No complete cache entry could be verified."))
        case "Library/Developer/Xcode/DerivedData":
            guard state.idle(builds, slot: .heavyBuild) else {
                return [catalog.report(map, owner: "Xcode", reason: "Close Xcode and let active builds finish before reviewing this space.", handoff: .xcode)]
            }
            var rows: [CleanCandidate] = []
            let module = root.child("ModuleCache.noindex")
            if catalog.identity(module)?.isDirectory == true,
               let row = xcodeCandidate(module, title: "Module cache", deadline: deadline) {
                rows.append(row)
            }
            for project in catalog.children(root, limit: 96) where verifiedProject(project) {
                let build = project.child("Build")
                for name in ["Intermediates.noindex", "Products"] {
                    let path = build.child(name)
                    if catalog.identity(path)?.isDirectory == true,
                       let row = xcodeCandidate(path, title: "\(project.name) · \(name)", deadline: deadline) {
                        rows.append(row)
                    }
                }
            }
            return rows.orReport(catalog.report(map, owner: "Xcode", reason: "Project or build-output ownership could not be verified.",
                                                handoff: .xcode))
        case "Library/Logs/CoreSimulator":
            guard state.idle(builds + ["simulator", "simulatortrampoline"], slot: .heavyBuild),
                  let shutdown = shutdownDevices() else {
                return [catalog.report(map, owner: "CoreSimulator", reason: "Simulator shutdown and Xcode idle state could not be verified.",
                                       handoff: .simulators)]
            }
            return catalog.children(root, limit: 64).filter { shutdown.contains($0.name.uppercased()) }.flatMap { device in
                catalog.children(device, limit: 64).filter { CleanRuleID.rotated($0.name) && catalog.old($0) }.compactMap {
                    guard filesIdle($0, deadline: deadline) else { return nil }
                    return catalog.candidate($0, rule: .simLog, owner: "CoreSimulator",
                        evidence: "Rotated log at least 30 days old for a shutdown simulator.",
                        effect: "The simulator and runtime remain. Older diagnostics are removed.", deadline: deadline)
                }
            }.orReport(catalog.report(map, owner: "CoreSimulator", reason: "No old rotated log belonging to a shutdown simulator.",
                                      handoff: .simulators))
        case "Library/Developer/CoreSimulator/Devices",
             "Library/Developer/CoreSimulator/Volumes", "Library/Developer/CoreSimulator/Profiles/Runtimes":
            return [catalog.report(map, owner: "CoreSimulator", reason: "Device data and runtime images are managed by Xcode.",
                                   handoff: .simulators)]
        case "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw":
            return [catalog.report(map, owner: "Docker Desktop", reason: "Sparse disk. Its logical size includes unallocated capacity.",
                                   handoff: .docker)]
        case "Library/pnpm/store":
            return [catalog.report(map, owner: "pnpm", reason: "Installed references cannot be ruled out, including linked projects.",
                                   handoff: .pnpm)]
        case "Library/Caches/Homebrew/downloads":
            return [catalog.report(map, owner: "Homebrew", reason: state.idle(["brew", "homebrew"], slot: .heavyBuild)
                ? "Current installed formula or cask references could not be ruled out."
                : "Wait for Homebrew and active builds to finish.",
                                   handoff: .homebrew)]
        case ".cache/uv", "Library/Caches/uv":
            return [catalog.report(map, owner: "uv", reason: state.idle(["uv", "uvx"], slot: .heavyBuild)
                ? "Exclusive access and independent downloads could not be verified."
                : "Wait for uv and active builds to finish.",
                                   handoff: .uv)]
        case "Library/Caches/Yarn":
            guard state.idle(javascript), let path = qualifiedYarn(berry: false),
                  path.hasPrefix(root.url.path + "/"), (path as NSString).deletingLastPathComponent == root.url.path
            else {
                return [catalog.report(map, owner: "Yarn", reason: "The default classic cache layout or writer state could not be verified.")]
            }
            let version = root.child((path as NSString).lastPathComponent)
            return catalog.children(version, limit: 48).compactMap { entry in
                guard filesIdle(entry, deadline: deadline) else { return nil }
                return catalog.candidate(entry, rule: .yarnClassic, owner: "Yarn",
                   evidence: "Configured Yarn classic global cache and no JavaScript writer observed.",
                   effect: "Yarn may need to download packages again.", deadline: deadline)
            }.orReport(catalog.report(map, owner: "Yarn", reason: "No independent Yarn classic cache entry was verified."))
        case ".yarn/berry/cache":
            guard state.idle(javascript), qualifiedYarn(berry: true) == root.url.path else {
                return [catalog.report(map, owner: "Yarn", reason: "The default Berry global cache or writer state could not be verified.")]
            }
            return catalog.children(root, limit: 128).compactMap { entry in
                guard catalog.identity(entry)?.isFile == true, validZip(entry), filesIdle(entry, deadline: deadline) else { return nil }
                return catalog.candidate(entry, rule: .yarnBerry, owner: "Yarn",
                           evidence: "Configured Yarn global archive cache. No JavaScript writer observed.",
                           effect: "Yarn may need to download packages again.", deadline: deadline)
            }.orReport(catalog.report(map, owner: "Yarn", reason: "No independent Yarn archive was verified."))
        default:
            return [catalog.report(map, owner: map.title, reason: "This measured location has no automatic removal rule.")]
        }
    }

    func recheck(_ object: CleanReviewedObject, state: CleanRunState) throws {
        let loc = object.location
        guard filesIdle(loc, deadline: ProcessInfo.processInfo.systemUptime + 1.5) else { throw CleanFailure.locked }
        switch object.rule {
        case .xcodeBuild:
            guard state.idle(builds, slot: .heavyBuild) else { throw CleanFailure.locked }
            if loc.name != "ModuleCache.noindex" {
                guard verifiedProject(.init(root: home, Array(loc.components.prefix(5)))) else { throw CleanFailure.changed }
            }
        case .simLog:
            guard state.idle(builds + ["simulator", "simulatortrampoline"], slot: .heavyBuild),
                  shutdownDevices()?.contains(loc.components[3].uppercased()) == true, catalog.old(loc),
                  object.stamp.identity.isFile else { throw CleanFailure.locked }
        case .npm:
            guard state.idle(javascript), npmUsesDefault() else { throw CleanFailure.locked }
        case .pip:
            guard state.idle(python, slot: .heavyBuild), pipUsesDefault() else { throw CleanFailure.locked }
        case .yarnClassic:
            let parent = loc.url.deletingLastPathComponent().path
            guard state.idle(javascript), qualifiedYarn(berry: false) == parent else { throw CleanFailure.locked }
        case .yarnBerry:
            let parent = loc.url.deletingLastPathComponent().path
            guard state.idle(javascript), qualifiedYarn(berry: true) == parent, validZip(loc) else { throw CleanFailure.locked }
        default: throw CleanFailure.unsupported
        }
    }

    private func filesIdle(_ location: CleanLocation, deadline: TimeInterval) -> Bool {
        catalog.fileActivity(location, until: deadline) == .idle
    }

    private func xcodeCandidate(_ path: CleanLocation, title: String, deadline: TimeInterval) -> CleanCandidate? {
        guard filesIdle(path, deadline: deadline) else { return nil }
        return catalog.candidate(path, rule: .xcodeBuild, owner: "Xcode", title: title,
            evidence: "Xcode-owned derived build output. No active build or build slot observed.",
            effect: "Xcode rebuilds this output when the project is built again.", deadline: deadline)
    }

    private func verifiedProject(_ project: CleanLocation) -> Bool {
        guard let data = catalog.smallFile(project.child("info.plist")),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let workspace = plist["WorkspacePath"] as? String, workspace.hasPrefix("/"),
              workspace.split(separator: "/").allSatisfy({ CleanDirectory.validName(String($0)) }),
              project.name.range(of: #"-[a-z]{24,32}$"#, options: .regularExpression) != nil else { return false }
        let url = URL(fileURLWithPath: workspace)
        return !CleanBoundary.protected(url, home: home) && ["xcodeproj", "xcworkspace"].contains(url.pathExtension) &&
            project.name.hasPrefix(url.deletingPathExtension().lastPathComponent + "-")
    }

    private func shutdownDevices() -> Set<String>? {
        // An installed developer directory avoids launching the command-line tools installer.
        guard let directory = command("/usr/bin/xcode-select", ["-p"]),
              directory.hasSuffix("/Xcode.app/Contents/Developer") else { return nil }
        let result = catalog.commands("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"], home: home, timeout: 1)
        guard result.succeeded,
              let object = (try? JSONSerialization.jsonObject(with: result.output)) as? [String: Any],
              let devices = object["devices"] as? [String: [[String: Any]]] else { return nil }
        return Set(devices.values.flatMap { $0 }.compactMap { row in
            guard row["state"] as? String == "Shutdown", let id = row["udid"] as? String,
                  UUID(uuidString: id) != nil else { return nil }
            return id.uppercased()
        })
    }

    private func npmUsesDefault() -> Bool {
        guard let npm = executable("npm") else { return false }
        if let explicit = catalog.environment["NPM_CONFIG_CACHE"] ?? catalog.environment["npm_config_cache"],
           explicit != home.appendingPathComponent(".npm").path { return false }
        let flags = ["--offline", "--ignore-scripts", "--no-update-notifier", "--logs-max=0"]
        guard let version = command(npm, flags + ["--version"]),
              let major = version.split(separator: ".").first.flatMap({ Int($0) }), (8...11).contains(major)
        else { return false }
        return command(npm, flags + ["config", "get", "cache"]) == home.appendingPathComponent(".npm").path
    }

    private func pipUsesDefault() -> Bool {
        guard let pip = executable("pip3") else { return false }
        let cached = home.appendingPathComponent("Library/Caches/pip").path
        guard let version = command(pip, ["--version"]), version.hasPrefix("pip "),
              let major = version.dropFirst(4).split(separator: ".").first.flatMap({ Int($0) }), (23...27).contains(major),
              catalog.environment["PIP_CACHE_DIR"].map({ $0 == cached }) ?? true else { return false }
        return command(pip, ["cache", "dir"]) == cached
    }

    private func qualifiedYarn(berry: Bool) -> String? {
        guard let yarn = executable("yarn"),
              let version = command(yarn, ["--version"]),
              let major = version.split(separator: ".").first.flatMap({ Int($0) }) else { return nil }
        if berry, (3...4).contains(major),
           command(yarn, ["config", "get", "enableGlobalCache"]) == "true" {
            return command(yarn, ["config", "get", "cacheFolder"])
        }
        if !berry, major == 1 { return command(yarn, ["cache", "dir"]) }
        return nil
    }

    private func validZip(_ location: CleanLocation) -> Bool {
        guard let dir = try? location.parent(device: catalog.policy.device),
              let fd = try? dir.file(location.name) else { return false }
        defer { close(fd) }
        var signature = [UInt8](repeating: 0, count: 4)
        return signature.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 4, 0) } == 4 &&
            signature == [0x50, 0x4b, 0x03, 0x04]
    }

    private func executable(_ tool: String) -> String? {
        ["/opt/homebrew/bin/", "/usr/local/bin/"].map { $0 + tool }.first { access($0, X_OK) == 0 }
    }

    private func command(_ executable: String, _ args: [String]) -> String? {
        let result = catalog.commands(executable, args, home: home, environment: [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1", "PYTHONNOUSERSITE": "1",
            "COREPACK_ENABLE_NETWORK": "0", "YARN_ENABLE_NETWORK": "0", "YARN_IGNORE_PATH": "1"
        ], timeout: 0.8, limit: 32_768)
        guard result.succeeded else { return nil }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension Array where Element == CleanCandidate {
    func orReport(_ fallback: @autoclosure () -> CleanCandidate) -> Self {
        isEmpty ? [fallback()] : self
    }
}
