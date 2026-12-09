import Darwin
import Foundation

struct CleanRunState: Sendable {
    let executables: [String]?
    let slots: Set<SlotKind>?
    var arguments: [String]? = nil

    func idle(_ names: [String], slot: SlotKind? = nil) -> Bool {
        guard let executables, let slots, slot.map({ !slots.contains($0) }) ?? true else { return false }
        return !executables.contains { executable in
            let last = (executable as NSString).lastPathComponent.lowercased()
            return names.contains { last == $0 || last.hasPrefix($0 + " ") || last.hasPrefix($0 + "-") ||
                executable.lowercased().contains("/" + $0 + ".app/") }
        }
    }

    func noCommand(named names: [String]) -> Bool {
        guard let arguments else { return false }
        return !arguments.contains { line in
            line.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).prefix(5).contains { argument in
                names.contains { argument == $0 || argument.hasPrefix($0 + "-") || argument.hasPrefix($0 + ".") }
            }
        }
    }

    func free(of slot: SlotKind) -> Bool { slots.map { !$0.contains(slot) } == true }

    func appIdle(_ app: AppIdentity) -> Bool {
        guard let executables, slots != nil else { return false }
        return !executables.contains { path in
            path.hasPrefix(app.url.path + "/") || app.executables.contains((path as NSString).lastPathComponent)
        }
    }
}

struct CleanCatalog: Sendable {
    let policy: CleanPolicy
    let directory: URL
    let commands: CleanCommandRunner
    let environment: [String: String]

    var home: URL { policy.home }
    var openPaths: Set<String>? = nil

    func openFiles() -> Set<String>? {
        let result = commands("/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-Fn"], home: home,
                              timeout: 2.5, limit: 6_000_000)
        guard result.succeeded else { return nil }
        return Set(result.text.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("n/") else { return nil }
            return CleanBoundary.key(String(line.dropFirst()))
        })
    }

    func appearsClosed(_ location: CleanLocation) -> Bool {
        guard let openPaths else { return false }
        let path = CleanBoundary.key(location.url.path)
        let volumePath = "/system/volumes/data" + path
        return !openPaths.contains { pathInUse in
            pathInUse == path || pathInUse.hasPrefix(path + "/") ||
                pathInUse == volumePath || pathInUse.hasPrefix(volumePath + "/")
        }
    }

    func context() -> CleanRunState {
        let result = commands("/bin/ps", ["-axww", "-o", "uid=,comm="], home: home, timeout: 0.8)
        let processes: [String]? = result.succeeded ? result.text.split(separator: "\n").compactMap { line in
            let pieces = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard pieces.count == 2, UInt32(pieces[0]) == getuid() else { return nil }
            return String(pieces[1])
        } : nil
        let slotDirectory = home.path == FileManager.default.homeDirectoryForCurrentUser.path ? MacPulseData.directory : directory
        let holds = (try? SlotStore(directory: slotDirectory).status()).map { Set($0.map(\.kind)) }
        let arguments = commands("/bin/ps", ["-xww", "-o", "args="], home: home, timeout: 0.8)
        return .init(executables: processes?.isEmpty == true ? nil : processes, slots: holds,
                     arguments: arguments.succeeded ? arguments.text.lowercased().components(separatedBy: .newlines) : nil)
    }

    func review(map: [CleanMapRow], context: CleanRunState,
                deadline: TimeInterval, simulatorSizes: [CleanStorageReview.Item] = []) -> (rows: [CleanCandidate], incomplete: Bool) {
        var review: [CleanCandidate] = []
        for row in map {
            if Task.isCancelled { break }
            if ProcessInfo.processInfo.systemUptime >= deadline { return (review, true) }
            guard row.url.path.hasPrefix(home.path + "/") else {
                review.append(report(row, owner: row.title, reason: "Only the visible allocation could be measured."))
                continue
            }
            let root = CleanLocation(root: home, row.url.path.dropFirst(home.path.count).split(separator: "/").map(String.init))
            if let native = CleanNativeCleanup(catalog: self).package(root, map: row, state: context) {
                review.append(native)
                continue
            }
            switch root.components.joined(separator: "/") {
            case ".cache/huggingface/hub":
                review += ModelCacheReview(catalog: self).rows(root: root, map: row, state: context, deadline: deadline)
                review += CleanHubOrphans(catalog: self).rows(root: root, map: row, state: context, deadline: deadline)
            case ".ollama/models", ".lmstudio/models":
                review += ModelCacheReview(catalog: self).rows(root: root, map: row, state: context, deadline: deadline)
            case ".cache/huggingface/hub/blobs": break
            case ".t3/worktrees":
                review += CleanWorktreeBuilds(catalog: self).rows(root: root, map: row, deadline: deadline)
            case "Library/Caches":
                let leaves = cacheRows(root: root, state: context, deadline: deadline)
                review += leaves
                if !row.partial {
                    review += systemRows(root: root, state: context, deadline: deadline).filter { child in
                        !leaves.contains { CleanBoundary.contains(child.url, inside: $0.url) }
                    }
                }
            case "Library/Logs":
                if !row.partial { review += systemRows(root: root, state: context, deadline: deadline) }
            case "Library/Developer/Xcode/DerivedData":
                review += derivedRows(root: root, map: row, state: context, deadline: deadline)
            case "Library/Developer/CoreSimulator/Devices":
                review += CleanNativeCleanup(catalog: self).simulators(root, map: row, sizes: simulatorSizes, state: context)
            default:
                if !row.partial { review += CleanDeveloperAdapters(catalog: self).rows(root: root, map: row, state: context, deadline: deadline) }
                else { review.append(report(row, owner: row.title, reason: "Only the visible allocation could be measured.")) }
            }
        }
        return (review, ProcessInfo.processInfo.systemUptime >= deadline)
    }

    func report(_ row: CleanMapRow, owner: String, reason: String, handoff: CleanHandoff? = nil) -> CleanCandidate {
        .init(category: row.category, title: row.title, owner: owner, url: row.url, size: row.size, risk: .keep,
              evidence: reason, effect: "Kept in place.", handoff: handoff)
    }

    func candidate(_ location: CleanLocation, rule: CleanRuleID, owner: String,
                   title: String? = nil, risk: CleanRisk = .safe, evidence: String, effect: String,
                   deadline: TimeInterval) -> CleanCandidate? {
        guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline,
              let object = try? policy.inspect(location, rule: rule, owner: owner, deadline: deadline) else { return nil }
        return .init(category: rule.category, title: title ?? location.name, owner: owner, url: location.url,
                     size: object.stamp.size, modified: object.stamp.identity.modified, risk: risk,
                     evidence: evidence, effect: effect, objects: [object])
    }

    func children(_ location: CleanLocation, limit: Int = 256) -> [CleanLocation] {
        guard !CleanBoundary.protected(location.url, home: home),
              let directory = try? CleanDirectory.open(location.url),
              let id = try? directory.identity(), id.inode.device == policy.device, !id.isDataless,
              let stream = try? directory.entries() else { return [] }
        var result: [CleanLocation] = []
        while result.count < limit, let name = try? stream.next() {
            let child = location.child(name)
            if !CleanBoundary.protected(child.url, home: home) { result.append(child) }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func identity(_ location: CleanLocation) -> CleanPathIdentity? {
        guard !CleanBoundary.protected(location.url, home: home),
              let parent = try? location.parent(device: policy.device) else { return nil }
        return try? parent.identity(location.name)
    }

    func smallFile(_ location: CleanLocation, limit: Int = 65_536) -> Data? {
        guard !CleanBoundary.protected(location.url, home: home),
              let parent = try? location.parent(device: policy.device) else { return nil }
        return try? parent.smallFile(location.name, limit: limit)
    }

    func old(_ location: CleanLocation, days: Int = 30) -> Bool {
        identity(location).map { Date().timeIntervalSince($0.modified) >= Double(days) * 86_400 } == true
    }

    private func systemRows(root: CleanLocation, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        let apps = CleanAppInventory(home: home, data: directory, commands: commands).apps(deadline: deadline)
        var rows: [CleanCandidate] = []
        for entry in children(root, limit: 256) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            guard let app = apps.unique(entry.name), !app.managed, state.appIdle(app),
                  let trusted = CleanAppInventory.signature(at: app.url), trusted.identifier == app.identifier
            else { continue }
            if root.name == "Logs" {
                for log in children(entry, limit: 32) where CleanRuleID.rotated(log.name) && old(log) {
                    if let row = candidate(log, rule: .appLog, owner: app.name, evidence: "Rotated log at least 30 days old. App and helpers are closed.",
                                           effect: "Removes older diagnostic history.", deadline: deadline) {
                        rows.append(row)
                    }
                }
            } else if app.sparkle && state.idle(["sparkle", "autoupdate", "installer", "installerlauncher", "updater"]) {
                let downloads = entry.child("org.sparkle-project.Sparkle").child("PersistentDownloads")
                for update in children(downloads, limit: 32) where old(update) {
                    if let row = candidate(update, rule: .sparkle, owner: app.name,
                                           evidence: "Completed Sparkle download at least 30 days old. App and updater are closed.",
                                           effect: "An update can be downloaded again by the app.", deadline: deadline),
                       Date().timeIntervalSince1970 - Double(row.objects[0].stamp.identity.modificationSeconds) >= 30 * 86_400,
                       completeSparklePayload(update) {
                        rows.append(row)
                    }
                }
            }
        }
        return rows
    }

    private func completeSparklePayload(_ location: CleanLocation) -> Bool {
        let entries = children(location, limit: 8)
        guard entries.count == 1, let payload = entries.first,
              let info = identity(payload), info.isFile, info.bytes > 0, old(payload),
              ["zip", "dmg", "pkg", "xz", "tgz"].contains(payload.url.pathExtension.lowercased())
        else { return false }
        return true
    }

    enum FileActivity { case idle, open, unavailable }

    func fileActivity(_ location: CleanLocation, until deadline: TimeInterval) -> FileActivity {
        let budget = min(5, deadline - ProcessInfo.processInfo.systemUptime)
        guard budget > 0, let info = identity(location), info.isFile || info.isDirectory else { return .unavailable }
        let args = info.isDirectory ? ["-Fn", "+D", location.url.path] : ["-Fn", "--", location.url.path]
        let result = commands("/usr/sbin/lsof", args, home: home, timeout: budget, limit: 262_144)
        if result.text.split(separator: "\n").contains(where: {
            $0.first == "p" && Int32($0.dropFirst()) != nil
        }) { return .open }
        // Darwin lsof exits 1 when a selection has no matches. Diagnostics,
        // a timeout, or an unreadable operand leave coverage unknown.
        if result.status == 1, result.output.isEmpty, !result.cancelled, !result.timedOut,
           identity(location) == info { return .idle }
        return .unavailable
    }

    func recheck(_ object: CleanReviewedObject) throws {
        try policy.revalidate(object, commands: commands)
        let state = context()
        switch object.rule {
        case .cacheLeaf, .browserAutomation, .derivedData, .largeFile:
            try recheckV2(object, state: state)
        case .ollamaManifest, .ollamaBlob, .huggingFace, .lmStudio:
            // Availability and provenance are checked together at the group boundary.
            try ModelCacheReview(catalog: self).recheck(object, state: state)
        case .hubOrphan:
            try CleanHubOrphans(catalog: self).recheck(object, state: state)
        case .worktreeBuild:
            try CleanWorktreeBuilds(catalog: self).recheck(object)
        case .xcodeBuild, .simLog, .npm, .pnpm, .yarnClassic, .yarnBerry, .homebrew, .pip, .uv:
            try CleanDeveloperAdapters(catalog: self).recheck(object, state: state)
        case .sparkle, .appLog, .application, .appData, .appCache, .appContainer, .launchAgent:
            let inventory = CleanAppInventory(home: home, data: directory, commands: commands)
            guard let app = inventory.owner(of: object), state.appIdle(app) else { throw CleanFailure.locked }
            switch object.rule {
            case .sparkle:
                guard app.sparkle, old(object.location), completeSparklePayload(object.location),
                      state.idle(["sparkle", "autoupdate", "installer", "installerlauncher", "updater"])
                else { throw CleanFailure.locked }
            case .appLog:
                guard old(object.location), object.stamp.identity.isFile else { throw CleanFailure.changed }
            default: try inventory.recheck(object, app: app)
            }
        }
    }
}

private struct ModelCacheReview {
    let catalog: CleanCatalog

    func rows(root: CleanLocation, map: CleanMapRow, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        if root.components.first == ".ollama" {
            return ollamaRows(root, map: map, state: state, deadline: deadline)
        }
        let huggingFace = root.name == "hub"
        let owner = huggingFace ? "Hugging Face Hub" : "LM Studio"
        let locations = huggingFace ? catalog.children(root).filter { CleanRuleID.hubName($0.name) } :
            catalog.children(root).flatMap { catalog.children($0, limit: 32).flatMap { catalog.children($0, limit: 32) } }
                .prefix(128).map { $0 }
        var rows: [CleanCandidate] = []
        for location in locations where ProcessInfo.processInfo.systemUptime < deadline {
            let shape = huggingFace ? try? catalog.policy.inspect(location, rule: .huggingFace, owner: owner,
                    deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 0.25)) : nil
            let accounting = huggingFace ? try? CleanHubCache.accounting(for: location, device: catalog.policy.device,
                                  deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 0.5)) : nil
            let reason: String
            if !state.free(of: .gpuModel) { reason = "A GPU workload is active or its state is unavailable." }
            else if let accounting, accounting.sharedBytes > 0 {
                reason = "This repo references shared blobs. Whole-repo Trash leaves those blobs available to other models."
                if let row = CleanNativeCleanup(catalog: catalog).hubRow(location, accounting: accounting,
                                                                       state: state, deadline: deadline) {
                    rows.append(row)
                    continue
                }
            }
            else if huggingFace && shape == nil { reason = "This cache has modified, partial or unverified contents." }
            else if !huggingFace && !state.idle(Self.studioProcesses, slot: .gpuModel) {
                reason = "LM Studio or its model server may be active."
            } else {
                switch catalog.fileActivity(location, until: deadline) {
                case .open: reason = "A process has this model open."
                case .unavailable: reason = "Open-file activity could not be verified."
                case .idle:
                    if let shape {
                        if (try? CleanHubCache.withLocks(for: location, create: false, action: {})) != nil {
                            rows.append(.init(category: .aiModels, title: location.name, owner: owner, url: location.url,
                                              size: shape.stamp.size, modified: shape.stamp.identity.modified, risk: .inspect,
                                              evidence: "Validated Hub download. No open files, download locks, or GPU hold observed.",
                                              effect: "The Hub downloads these files again when needed.",
                                              handoff: .huggingFace, objects: [shape]))
                            continue
                        }
                        reason = "A Hub download lock is active or could not be verified."
                    } else {
                        reason = "Imported and downloaded weights use the same layout. Download provenance could not be verified."
                    }
                }
            }
            var shownSize = shape?.stamp.size ?? accounting?.allocation ?? catalog.identity(location)?.size ?? .init()
            if let accounting {
                for blob in accounting.shared.values {
                    shownSize.allocated = CleanSize.add(shownSize.allocated, blob.allocated)
                    shownSize.logical = CleanSize.add(shownSize.logical, blob.logical)
                }
            }
            rows.append(.init(category: .aiModels, title: location.name, owner: owner, url: location.url,
                              size: shownSize, modified: catalog.identity(location)?.modified,
                              sharedBytes: accounting?.sharedBytes ?? 0,
                              risk: .keep, evidence: reason, effect: "Kept in place.",
                              handoff: huggingFace ? .huggingFace : .lmStudio))
        }
        if rows.isEmpty {
            return [catalog.report(map, owner: owner, reason: "A complete, independently sourced download was not verified.",
                                   handoff: huggingFace ? .huggingFace : .lmStudio)]
        }
        return rows
    }

    private static let studioProcesses = ["lm studio", "lms", "llmster", "llama-server", "lmstudio"]
    private static let ollamaProcesses = ["ollama", "ollama_llama_server", "ollama_runner"]

    private func ollamaIdle(_ state: CleanRunState, deadline: TimeInterval) -> Bool {
        let budget = min(0.8, deadline - ProcessInfo.processInfo.systemUptime)
        guard budget > 0, state.idle(Self.ollamaProcesses, slot: .gpuModel) else { return false }
        let reply = catalog.commands("/usr/bin/curl", ["-q", "--noproxy", "*", "--fail", "--silent",
            "--max-time", String(budget), "http://127.0.0.1:11434/api/ps"], home: catalog.home,
            timeout: budget + 0.05, limit: 65_536)
        if reply.status == 7, !reply.cancelled, !reply.timedOut { return true }
        guard reply.succeeded,
              let payload = (try? JSONSerialization.jsonObject(with: reply.output)) as? [String: Any],
              let models = payload["models"] as? [Any] else { return false }
        return models.isEmpty
    }

    private struct Manifest: Decodable {
        struct Layer: Decodable {
            let mediaType: String
            let digest: String
            let size: Int64

            var filename: String? {
                guard digest.hasPrefix("sha256:"),
                      CleanRuleID.hex(String(digest.dropFirst(7)), length: 64), size >= 0,
                      mediaType.hasPrefix("application/vnd.ollama.") ||
                      mediaType.hasPrefix("application/vnd.docker.container.image.")
                else { return nil }
                return "sha256-" + digest.dropFirst(7)
            }
        }
        let schemaVersion: Int
        let config: Layer
        let layers: [Layer]
    }

    private func ollamaRows(_ root: CleanLocation, map: CleanMapRow, state: CleanRunState,
                            deadline: TimeInterval) -> [CleanCandidate] {
        let blobs = root.child("blobs")
        let busy = !ollamaIdle(state, deadline: deadline)
        let partial = catalog.children(blobs).contains { $0.name.contains("-partial") || $0.name.hasSuffix(".incomplete") }
        let base = root.child("manifests")
        let manifests = catalog.children(base, limit: 16)
            .flatMap { catalog.children($0, limit: 32) }
            .prefix(64).flatMap { catalog.children($0, limit: 64) }
            .prefix(256).flatMap { catalog.children($0, limit: 64) }.prefix(512)
        var parsed: [(CleanLocation, Manifest?)] = []
        for location in manifests {
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            let manifest = catalog.smallFile(location, limit: 1_048_576)
                .flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
            parsed.append((location, manifest))
        }
        var count: [String: Int] = [:]
        for (_, manifest) in parsed {
            guard let manifest, manifest.schemaVersion == 2 else { continue }
            for name in Set(([manifest.config] + manifest.layers).compactMap(\.filename)) { count[name, default: 0] += 1 }
        }
        let rows: [CleanCandidate] = parsed.prefix(128).map { location, manifest in
            var size = catalog.identity(location)?.size ?? .init()
            var shared = 0
            if let manifest, manifest.schemaVersion == 2 {
                for name in Set(([manifest.config] + manifest.layers).compactMap(\.filename)) {
                    if count[name, default: 0] > 1 { shared += 1 }
                    else if let identity = catalog.identity(blobs.child(name)), identity.isFile { size.add(identity.size) }
                }
            }
            let name = location.components.suffix(2).joined(separator: ":")
            let reason: String
            if busy { reason = "Ollama or a GPU workload may be active." }
            else if partial { reason = "An Ollama download is incomplete." }
            else if catalog.fileActivity(location, until: deadline) == .open {
                reason = "A process has this manifest open."
            }
            else if manifest?.schemaVersion != 2 { reason = "The manifest format could not be verified." }
            else if shared > 0 { reason = "\(shared) blobs are shared. The manifest does not prove download provenance." }
            else { reason = "Local creations use this manifest layout too. Download provenance could not be verified." }
            return .init(category: .aiModels, title: name, owner: "Ollama", url: location.url,
                         size: size, modified: catalog.identity(location)?.modified, risk: .keep,
                         evidence: reason, effect: "Kept in place.", handoff: .ollama)
        }
        return rows.isEmpty ? [catalog.report(map, owner: "Ollama", reason: "A downloaded model manifest was not verified.",
                                             handoff: .ollama)] : rows
    }

    func recheck(_ object: CleanReviewedObject, state: CleanRunState) throws {
        guard object.rule == .huggingFace else { throw CleanFailure.unsupported }
        guard state.free(of: .gpuModel),
              catalog.fileActivity(object.location, until: ProcessInfo.processInfo.systemUptime + 1.5) == .idle
        else { throw CleanFailure.locked }
    }
}
