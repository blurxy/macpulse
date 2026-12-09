import Darwin
import Foundation

public struct CleanNativeAction: Sendable {
    enum Tool: String, Sendable {
        case brew, uv, npm, pnpm, pip, sharedHub, simulator, unavailableSimulators
    }

    let tool: Tool
    let devices: Set<UUID>
    let location: CleanLocation
    let identities: [String: CleanPathIdentity]

    var sharedBytesToRelease: Int64? = nil

    var ruleLabel: String { tool.rawValue }
}

struct CleanNativeCleanup {
    let catalog: CleanCatalog
    var executableOverride: ((Tool) -> String)? = nil
    typealias Tool = CleanNativeAction.Tool

    struct Inventory: Decodable {
        struct Device: Decodable {
            let name: String
            let udid: UUID
            let state: String
            let isAvailable: Bool
        }
        struct Runtime: Decodable {
            let name: String
            let identifier: String
            let isAvailable: Bool
        }
        let devices: [String: [Device]]
        let runtimes: [Runtime]
    }

    private var home: URL { catalog.home }
    private static let path = "/opt/homebrew/bin:/opt/homebrew/opt/python/libexec/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let buildProcesses = ["xcode", "xcodebuild", "swift", "swiftc", "swift-frontend", "clang", "xcbuild", "xcbbuildservice"]
    private static let simulatorProcesses = buildProcesses + ["simulator", "simulatortrampoline", "simctl"]

    private var baseEnvironment: [String: String] {
        ["PATH": home.appendingPathComponent(".local/bin").path + ":" + Self.path,
         "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
         "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1", "COREPACK_ENABLE_NETWORK": "0",
         "npm_config_logs_max": "0", "npm_config_update_notifier": "false"]
    }

    private func executable(_ tool: Tool) -> String? {
        if let executableOverride { return executableOverride(tool) }
        if tool == .simulator || tool == .unavailableSimulators { return "/usr/bin/xcrun" }
        let names: [String]
        switch tool {
        case .pip: names = ["pip", "pip3"]
        case .sharedHub: names = ["hf"]
        default: names = [tool.rawValue]
        }
        let folders = ["/opt/homebrew/bin/", "/opt/homebrew/opt/python/libexec/bin/", "/usr/local/bin/",
                       home.appendingPathComponent(".local/bin").path + "/"]
        return folders.flatMap { folder in names.map { folder + $0 } }.first { access($0, X_OK) == 0 }
    }

    func package(_ root: CleanLocation, map: CleanMapRow, state: CleanRunState) -> CleanCandidate? {
        let tool: Tool
        switch root.components.joined(separator: "/") {
        case "Library/Caches/Homebrew": tool = .brew
        case ".cache/uv", "Library/Caches/uv": tool = .uv
        case ".npm/_cacache": tool = .npm
        case "Library/pnpm/store": tool = .pnpm
        case "Library/Caches/pip": tool = .pip
        default: return nil
        }
        let owner = tool == .brew ? "Homebrew" : tool.rawValue
        guard !map.partial, map.size.allocated > 0, idle(tool, state: state), catalog.appearsClosed(root),
              let program = executable(tool), configured(tool, program: program, root: root),
              let info = catalog.identity(root), info.isDirectory, info.uid == getuid(),
              !info.isImmutable, info.mode & 0o022 == 0 else {
            return catalog.report(map, owner: owner, reason: "The tool, its default cache or its idle state could not be verified.")
        }
        let action = CleanNativeAction(tool: tool, devices: [], location: root, identities: [root.name: info])
        return .init(category: .developer, title: owner + " cache", owner: owner, url: root.url, size: map.size,
                     native: action, risk: .inspect, evidence: "Measured cache allocation. The tool may remove only part of this cache.",
                     effect: "Runs \(commandLabel(tool)). Removed data bypasses Trash. Needed downloads may repeat.")
    }

    private func commandLabel(_ tool: Tool) -> String {
        switch tool {
        case .sharedHub: return "hf cache rm"
        case .brew: return "brew cleanup -s"
        case .uv: return "uv cache prune"
        case .npm: return "npm cache clean --force"
        case .pnpm: return "pnpm store prune"
        case .pip: return "pip cache purge"
        case .simulator, .unavailableSimulators: return "xcrun simctl delete"
        }
    }

    private func configured(_ tool: Tool, program: String, root: CleanLocation) -> Bool {
        let arguments: [String]
        switch tool {
        case .brew: arguments = ["--cache"]
        case .uv: arguments = ["cache", "dir"]
        case .npm: arguments = ["config", "get", "cache"]
        case .pnpm: arguments = ["store", "path"]
        case .pip: arguments = ["cache", "dir"]
        default: return false
        }
        let result = catalog.commands(program, arguments, home: home, environment: baseEnvironment, timeout: 1.5)
        guard result.succeeded else { return false }
        let path = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if tool == .npm { return path == root.url.deletingLastPathComponent().path }
        if tool == .pnpm {
            let location = URL(fileURLWithPath: path)
            return location.deletingLastPathComponent().path == root.url.path &&
                location.lastPathComponent.range(of: "^v[0-9]+$", options: .regularExpression) != nil
        }
        return path == root.url.path
    }

    private func idle(_ tool: Tool, state: CleanRunState) -> Bool {
        let names: [String]
        switch tool {
        case .brew: names = ["brew"]
        case .uv, .pip: names = ["uv", "uvx", "pip", "pip3"]
        case .npm, .pnpm: names = ["npm", "npx", "pnpm", "corepack", "yarn"]
        case .simulator, .unavailableSimulators: names = Self.simulatorProcesses
        case .sharedHub: return state.idle(["hf", "huggingface-cli"], slot: .gpuModel)
        }
        return state.idle(names, slot: .heavyBuild) && state.noCommand(named: names)
    }

    func inventory() -> Inventory? {
        let result = catalog.commands("/usr/bin/xcrun", ["simctl", "list", "-j"], home: home,
                                      environment: baseEnvironment, timeout: 2)
        guard result.succeeded else { return nil }
        return try? JSONDecoder().decode(Inventory.self, from: result.output)
    }

    func simulators(_ root: CleanLocation, map: CleanMapRow, sizes: [CleanStorageReview.Item],
                    state: CleanRunState) -> [CleanCandidate] {
        guard let list = inventory() else {
            return [catalog.report(map, owner: "CoreSimulator", reason: "Xcode could not report device or runtime state.", handoff: .simulators)]
        }
        let runtimeNames = Dictionary(list.runtimes.map { ($0.identifier, $0.name) }, uniquingKeysWith: { first, _ in first })
        let available = idle(.simulator, state: state)
        var result: [CleanCandidate] = []
        var unavailable: [Inventory.Device] = []
        let measured = Dictionary(sizes.map { ($0.url.lastPathComponent.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for (runtime, devices) in list.devices.sorted(by: { $0.key < $1.key }) {
            for device in devices {
                if !device.isAvailable { unavailable.append(device); continue }
                let key = device.udid.uuidString
                let path = root.child(key)
                let item = measured[key]
                let identity = item?.identity
                let canDelete = available && device.state == "Shutdown" && item?.complete == true &&
                    identity?.uid == getuid() && catalog.appearsClosed(path)
                let action = canDelete ? identity.map {
                    CleanNativeAction(tool: .simulator, devices: [device.udid], location: root, identities: [key: $0])
                } : nil
                result.append(.init(category: .developer, title: device.name, owner: runtimeNames[runtime] ?? "CoreSimulator",
                                    url: path.url, size: item?.size ?? .init(), native: action, risk: canDelete ? .inspect : .keep,
                                    evidence: "Simulator device · " + device.state,
                                    effect: canDelete ? "Permanently deletes this device and all of its data through Xcode." : "Kept in place.",
                                    handoff: .simulators))
            }
        }
        if !unavailable.isEmpty {
            let ids = Set(unavailable.map(\.udid))
            var size = CleanSize()
            var identities: [String: CleanPathIdentity] = [:]
            for id in ids {
                let key = id.uuidString
                guard let item = measured[key], item.complete, let identity = item.identity, identity.uid == getuid(),
                      catalog.appearsClosed(root.child(key)) else { continue }
                size.add(item.size)
                identities[key] = identity
            }
            let canDelete = available && unavailable.allSatisfy { $0.state == "Shutdown" } && identities.count == ids.count
            let action = canDelete ? CleanNativeAction(tool: .unavailableSimulators, devices: ids, location: root,
                                                      identities: identities) : nil
            result.append(.init(category: .developer, title: "Unavailable simulators", owner: "CoreSimulator", url: root.url,
                                size: size, native: action, risk: canDelete ? .inspect : .keep,
                                evidence: "\(ids.count) devices with unavailable runtimes.",
                                effect: canDelete ? "Permanently deletes these unavailable devices through Xcode." : "Kept in place.",
                                handoff: .simulators))
        }
        for runtime in list.runtimes {
            result.append(.kept(category: .developer, title: runtime.name, owner: "Simulator runtime", url: root.url,
                                size: .init(), evidence: runtime.isAvailable ? "Installed. Manage the runtime in Xcode." : "Unavailable runtime."))
        }
        return result
    }

    private func sharedHubCommand(_ location: CleanLocation, program: String, preview: Bool) -> [String]? {
        guard CleanRuleID.huggingFace.accepts(location, home: home) else { return nil }
        let version = catalog.commands(program, ["--version"], home: home, environment: baseEnvironment, timeout: 1)
        guard version.succeeded, version.text.range(of: #"\b(?:1\.(?:3[2-9]|[4-9][0-9]|[1-9][0-9]{2,})|[2-9][0-9]*\.[0-9]+)\.[0-9]+\b"#,
                                                     options: .regularExpression) != nil else { return nil }
        let id = location.name.components(separatedBy: "--").dropFirst().joined(separator: "/")
        return ["cache", "rm", "model/" + id, "--cache-dir",
                location.url.deletingLastPathComponent().path, preview ? "--dry-run" : "--yes"]
    }

    func hubRow(_ location: CleanLocation, accounting: CleanHubCache.Accounting,
                state: CleanRunState, deadline: TimeInterval) -> CleanCandidate? {
        guard accounting.validReferences, accounting.exclusiveShared > 0,
              ProcessInfo.processInfo.systemUptime < deadline,
              let program = executable(.sharedHub), idle(.sharedHub, state: state),
              catalog.appearsClosed(location),
              catalog.appearsClosed(CleanLocation(root: location.root, Array(location.components.dropLast()) + ["blobs"])),
              sharedHubCommand(location, program: program, preview: true) != nil,
              let identity = catalog.identity(location) else { return nil }
        let action = CleanNativeAction(tool: .sharedHub, devices: [], location: location,
                                       identities: [location.name: identity], sharedBytesToRelease: accounting.exclusiveShared)
        var size = accounting.allocation
        size.exclusive = CleanSize.add(size.exclusive, accounting.exclusiveShared)
        for blob in accounting.shared.values {
            size.allocated = CleanSize.add(size.allocated, blob.allocated)
            size.logical = CleanSize.add(size.logical, blob.logical)
        }
        return .init(category: .aiModels, title: location.name, owner: "Hugging Face Hub", url: location.url,
                     size: size, sharedBytes: accounting.sharedBytes, native: action, risk: .inspect,
                     evidence: "The Hub can remove this repo and release blobs used only by it.",
                     effect: "Permanently removes this download through the Hugging Face command. Other repos keep the blobs they use.",
                     handoff: .huggingFace)
    }

    func execute(_ action: CleanNativeAction, confirmedAt: Date) throws {
        guard (0...300).contains(Date.now.timeIntervalSince(confirmedAt)),
              let program = executable(action.tool), idle(action.tool, state: catalog.context()) else { throw CleanFailure.locked }
        let root = action.location
        let tool = action.tool
        let arguments: [String]
        if tool == .sharedHub {
            try recheck(root, action: action)
            let stop = ProcessInfo.processInfo.systemUptime + 5
            let accounting = try CleanHubCache.accounting(for: root, device: catalog.policy.device, deadline: stop)
            let shared = CleanLocation(root: root.root, Array(root.components.dropLast()) + ["blobs"])
            guard accounting.validReferences, accounting.exclusiveShared == action.sharedBytesToRelease,
                  catalog.fileActivity(shared, until: stop) == .idle,
                  let preview = sharedHubCommand(root, program: program, preview: true),
                  catalog.commands(program, preview, home: home, environment: baseEnvironment, timeout: 10).succeeded
            else { throw CleanFailure.changed }
            arguments = Array(preview.dropLast()) + ["--yes"]
        } else if tool == .simulator || tool == .unavailableSimulators {
            guard let list = inventory() else { throw CleanFailure.unavailable }
            let all = list.devices.values.flatMap { $0 }
            let targets = all.filter { action.devices.contains($0.udid) }
            guard !targets.isEmpty, targets.count == action.devices.count,
                  targets.allSatisfy({ $0.state == "Shutdown" }) else { throw CleanFailure.changed }
            if tool == .unavailableSimulators {
                guard Set(all.filter({ !$0.isAvailable }).map(\.udid)) == action.devices else { throw CleanFailure.changed }
                arguments = ["simctl", "delete", "unavailable"]
            } else {
                guard targets.count == 1, let target = targets.first, target.isAvailable else { throw CleanFailure.changed }
                arguments = ["simctl", "delete", target.udid.uuidString]
            }
            for target in targets { try recheck(root.child(target.udid.uuidString), action: action) }
        } else {
            guard configured(tool, program: program, root: root) else { throw CleanFailure.changed }
            try recheck(root, action: action)
            switch tool {
            case .brew: arguments = ["cleanup", "-s"]
            case .uv: arguments = ["cache", "prune"]
            case .npm: arguments = ["cache", "clean", "--force"]
            case .pnpm: arguments = ["store", "prune"]
            case .pip: arguments = ["cache", "purge"]
            default: throw CleanFailure.forbidden
            }
        }
        guard idle(tool, state: catalog.context()) else { throw CleanFailure.locked }
        let result = catalog.commands(program, arguments, home: home, environment: baseEnvironment, timeout: 120)
        try Task.checkCancellation()
        guard result.succeeded else { throw CleanFailure.incomplete }
        if tool == .sharedHub, catalog.identity(root) != nil { throw CleanFailure.incomplete }
    }

    private func recheck(_ location: CleanLocation, action: CleanNativeAction) throws {
        guard let info = catalog.identity(location), info == action.identities[location.name],
              catalog.fileActivity(location, until: ProcessInfo.processInfo.systemUptime + 5) == .idle
        else { throw CleanFailure.locked }
    }
}

extension CleanExecutor {
    public func runNative(_ snapshot: ScanSnapshot, selected: Set<UUID>, confirmedAt: Date = .now) throws -> [String] {
        guard !isolated else { throw CleanFailure.unsupported }
        let rows = snapshot.candidates.filter { selected.contains($0.id) }
        guard !rows.isEmpty, rows.count == selected.count, rows.allSatisfy({ $0.selectable && $0.native != nil }),
              (0...300).contains(confirmedAt.timeIntervalSince(snapshot.scannedAt)) else { throw CleanFailure.changed }
        let policy = try CleanPolicy(home: home)
        let catalog = CleanCatalog(policy: policy, directory: store.base, commands: .system,
                                   environment: ProcessInfo.processInfo.environment)
        return try store.locked { root in
            let journal = CleanJournal(root: root)
            let entries = try journal.read()
            try journal.rotateIfNeeded(entries)
            var results: [String] = []
            for row in rows {
                try Task.checkCancellation()
                guard let action = row.native else { continue }
                let transaction = UUID()
                try journal.append(.init(.consent, transaction: transaction, note: row.owner,
                                         authorization: "foreground_native_cleanup"))
                do {
                    try CleanNativeCleanup(catalog: catalog).execute(action, confirmedAt: confirmedAt)
                } catch {
                    let message = row.title + " · " + error.localizedDescription
                    try journal.append(.init(.maintenance, transaction: transaction, note: message))
                    results.append(message)
                    continue
                }
                try journal.append(.init(.maintenance, transaction: transaction, note: row.owner + " cleanup completed"))
                results.append(row.title + " · Cleanup completed.")
            }
            return results
        }
    }

    public func emptyTrash(confirmedAt: Date = .now) throws -> Int {
        guard !isolated, (0...60).contains(Date.now.timeIntervalSince(confirmedAt)),
              CleanDiskAccess.canListTrash(home: home) else { throw CleanFailure.unsupported }
        let policy = try CleanPolicy(home: home)
        return try store.locked { root in
            let journal = CleanJournal(root: root)
            try reconcile(journal, policy: policy)
            let entries = try journal.read()
            guard CleanJournal.active(entries).allSatisfy({ $0.kind == .trashed }) else { throw CleanFailure.incomplete }
            try journal.rotateIfNeeded(entries)
            let transaction = UUID()
            let homeTrash = home.appendingPathComponent(".Trash")
            let trash = try verifiedTrashRoot(device: policy.device)
            let listing = try CleanDirectory.open(homeTrash)
            try listing.requirePrivate()
            guard try listing.identity().sameObject(as: trash.identity()) else { throw CleanFailure.changed }
            let planned = try listing.names(limit: 100_000).map { ($0, try listing.identity($0)) }
            try journal.append(.init(.consent, transaction: transaction, note: "Empty home Trash",
                                     authorization: "foreground_permanent_trash"))
            let recorded = Dictionary(grouping: CleanJournal.active(entries)) { $0.trash?.lastPathComponent ?? "" }
            var removed = 0
            var failed = 0
            for (name, identity) in planned {
                if Task.isCancelled { break }
                do {
                    guard try listing.identity(name) == identity else { throw CleanFailure.changed }
                    try Self.purgeTrashItem(name, from: listing, device: policy.device, depth: 0, expected: identity)
                    removed += 1
                    for event in recorded[name] ?? [] {
                        if let original = event.reviewed?.stamp.identity, original.sameObject(as: identity),
                           event.trash?.deletingLastPathComponent().path == homeTrash.path {
                            try journal.append(event.transition(.purged, note: "Permanently deleted from Trash."))
                        }
                    }
                } catch { failed += 1 }
            }
            try journal.append(.init(.maintenance, transaction: transaction,
                                     note: "Home Trash · \(removed) permanently removed · \(failed) failed"))
            if failed > 0 || Task.isCancelled { throw CleanFailure.incomplete }
            return removed
        }
    }

    static func purgeTrashItem(_ name: String, from parent: CleanDirectory, device: Int32, depth: Int,
                               expected: CleanPathIdentity) throws {
        try Task.checkCancellation()
        let info = try parent.identity(name)
        guard info == expected, info.inode.device == device, info.uid == getuid(), !info.isImmutable,
              !info.isDataless, depth < 64 else { throw CleanFailure.forbidden }
        if info.isDirectory {
            let child = try parent.directory(name)
            guard try child.identity() == info else { throw CleanFailure.changed }
            for item in try child.names(limit: 100_000) {
                try purgeTrashItem(item, from: child, device: device, depth: depth + 1, expected: child.identity(item))
            }
            guard try parent.identity(name).sameObject(as: info) else { throw CleanFailure.changed }
        }
        guard unlinkat(parent.fd, name, info.isDirectory ? AT_REMOVEDIR : 0) == 0 else { throw CleanFailure.io(errno) }
    }
}
