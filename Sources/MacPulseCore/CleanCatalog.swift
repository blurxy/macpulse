import Darwin
import Foundation

struct CleanRunState: Sendable {
    let executables: [String]?
    let slots: Set<SlotKind>?

    func idle(_ names: [String], slot: SlotKind? = nil) -> Bool {
        guard let executables, let slots, slot.map({ !slots.contains($0) }) ?? true else { return false }
        return !executables.contains { executable in
            let last = (executable as NSString).lastPathComponent.lowercased()
            return names.contains { last == $0 || last.hasPrefix($0 + " ") || last.hasPrefix($0 + "-") ||
                executable.lowercased().contains("/" + $0 + ".app/") }
        }
    }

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

    func context() -> CleanRunState {
        let result = commands("/bin/ps", ["-axww", "-o", "uid=,comm="], home: home, timeout: 0.8)
        let processes: [String]? = result.succeeded ? result.text.split(separator: "\n").compactMap { line in
            let pieces = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard pieces.count == 2, UInt32(pieces[0]) == getuid() else { return nil }
            return String(pieces[1])
        } : nil
        let holds = (try? SlotStore(directory: directory).status()).map { Set($0.map(\.kind)) }
        return .init(executables: processes?.isEmpty == true ? nil : processes, slots: holds)
    }

    func review(map: [CleanMapRow], context: CleanRunState,
                deadline: TimeInterval) -> (rows: [CleanCandidate], incomplete: Bool) {
        var review: [CleanCandidate] = []
        for row in map {
            if Task.isCancelled { break }
            if ProcessInfo.processInfo.systemUptime >= deadline { return (review, true) }
            guard row.url.path.hasPrefix(home.path + "/"), !row.partial else {
                review.append(report(row, owner: row.title, reason: "Only the visible allocation could be measured."))
                continue
            }
            let root = CleanLocation(root: home, row.url.path.dropFirst(home.path.count).split(separator: "/").map(String.init))
            switch root.components.joined(separator: "/") {
            case ".ollama/models", ".cache/huggingface/hub", ".lmstudio/models":
                review += ModelCacheReview(catalog: self).rows(root: root, map: row, state: context, deadline: deadline)
            case "Library/Caches", "Library/Logs":
                review += systemRows(root: root, state: context, deadline: deadline)
            default:
                review += CleanDeveloperAdapters(catalog: self).rows(root: root, map: row, state: context, deadline: deadline)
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

    func recheck(_ object: CleanReviewedObject) throws {
        try policy.revalidate(object)
        let state = context()
        switch object.rule {
        case .ollamaManifest, .ollamaBlob, .huggingFace, .lmStudio:
            // Availability and provenance are checked together at the group boundary.
            try ModelCacheReview(catalog: self).recheck(object, state: state)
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
        let active = huggingFace ? !state.idle(["python", "python3", "mlx", "mlx_lm", "rapid-mlx"], slot: .gpuModel) :
            !state.idle(["lm studio", "lms", "llama", "llama-server", "llmster"], slot: .gpuModel)
        let locations = huggingFace ? catalog.children(root).filter { CleanRuleID.hubName($0.name) } :
            catalog.children(root).flatMap { catalog.children($0, limit: 32) }.prefix(128).map { $0 }
        var rows: [CleanCandidate] = []
        for location in locations where ProcessInfo.processInfo.systemUptime < deadline {
            let shape = huggingFace ? try? catalog.policy.inspect(location, rule: .huggingFace, owner: owner,
                    deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 0.15)) : nil
            let reason: String
            if active { reason = "A model runtime may be active or its state could not be checked." }
            else if huggingFace && shape == nil { reason = "This cache has shared, modified, partial or unverified contents." }
            else if huggingFace { reason = "The local cache layout does not prove public download provenance." }
            else { reason = "Imported and downloaded weights use the same layout. Download provenance could not be verified." }
            rows.append(.init(category: .aiModels, title: location.name, owner: owner, url: location.url,
                              size: shape?.stamp.size ?? .init(), modified: catalog.identity(location)?.modified,
                              risk: .keep, evidence: reason, effect: "Kept in place.",
                              handoff: huggingFace ? .huggingFace : .lmStudio))
        }
        if rows.isEmpty {
            return [catalog.report(map, owner: owner, reason: "A complete, independently sourced download was not verified.",
                                   handoff: huggingFace ? .huggingFace : .lmStudio)]
        }
        return rows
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
        let busy = !state.idle(["ollama", "ollama_llama_server"], slot: .gpuModel)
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
        let blobs = root.child("blobs")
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
        if !state.idle(["ollama", "python", "python3", "mlx", "mlx_lm", "lm studio", "lms", "llama-server", "llmster"],
                       slot: .gpuModel) { throw CleanFailure.locked }
        // The known stores do not expose a local receipt that differentiates
        // an import or fine-tune from a download with the same directory shape.
        throw CleanFailure.unsupported
    }
}
