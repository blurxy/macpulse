import CryptoKit
import Darwin
import Foundation

enum CleanRuleID: String, Codable, CaseIterable, Sendable {
    case cacheLeaf = "app_cache.v2"
    case browserAutomation = "browser_automation_cache.v2"
    case largeFile = "large_home_file.v2"
    case derivedData = "xcode_derived_data.v2"
    case sparkle = "sparkle_download.v1"
    case appLog = "app_rotated_log.v1"
    case ollamaManifest = "ollama_manifest.v1"
    case ollamaBlob = "ollama_unreferenced_blob.v1"
    case huggingFace = "hugging_face_repo.v1"
    case hubOrphan = "hugging_face_orphan.v1"
    case lmStudio = "lm_studio_download.v1"
    case xcodeBuild = "xcode_build.v1"
    case worktreeBuild = "t3_worktree_build.v1"
    case simLog = "simulator_rotated_log.v1"
    case npm = "npm_download.v1"
    case pnpm = "pnpm_unreferenced_store.v1"
    case yarnClassic = "yarn_classic_cache.v1"
    case yarnBerry = "yarn_berry_archive.v1"
    case homebrew = "homebrew_obsolete_download.v1"
    case pip = "pip_download.v1"
    case uv = "uv_independent_download.v1"
    case application = "application_bundle.v1"
    case appData = "app_specific_data.v1"
    case appCache = "uninstall_cache_log.v1"
    case appContainer = "uninstall_entitled_container.v1"
    case launchAgent = "uninstall_legacy_agent.v1"

    var category: CleanCategory {
        switch self {
        case .ollamaManifest, .ollamaBlob, .huggingFace, .hubOrphan, .lmStudio: return .aiModels
        case .derivedData, .xcodeBuild, .worktreeBuild, .simLog, .npm, .pnpm, .yarnClassic, .yarnBerry, .homebrew, .pip, .uv: return .developer
        case .application, .appData, .appCache, .appContainer, .launchAgent: return .appLeftovers
        case .cacheLeaf, .browserAutomation, .largeFile, .sparkle, .appLog: return .systemData
        }
    }

    var model: Bool { category == .aiModels }

    // This is the complete set of writable path shapes. Catalog evidence is
    // required in addition to a shape match, including for restores.
    func accepts(_ location: CleanLocation, home: URL) -> Bool {
        let p = location.components
        guard p.allSatisfy(CleanDirectory.validName), !CleanBoundary.protected(location.url, home: home) else { return false }
        if self == .application, location.root.path == "/" {
            return p.count == 2 && p[0] == "Applications" && p[1].hasSuffix(".app")
        }
        guard location.root.path == home.path else { return false }
        switch self {
        case .largeFile:
            let components = p.map(CleanBoundary.key)
            guard let first = components.first, !["library", "applications", "public"].contains(first),
                  !components.contains(where: { $0.hasPrefix(".") }) else { return false }
            return p.count > 1 || !["downloads", "movies", "pictures", "music"].contains(first)
        case .cacheLeaf, .browserAutomation:
            guard p.count == 3, p.starts(with: ["Library", "Caches"]) else { return false }
            let key = CleanBoundary.key(p[2])
            guard Self.validID(p[2]), !key.hasPrefix("."), !key.hasPrefix("com.apple"),
                  !key.hasPrefix("app.macpulse"), !["homebrew", "pip", "uv", "yarn", "pnpm"].contains(key)
            else { return false }
            let automation = key.hasPrefix("ms-playwright") || key == "camoufox"
            return self == .browserAutomation ? automation : !automation
        case .derivedData:
            return p.count == 5 && p.starts(with: ["Library", "Developer", "Xcode", "DerivedData"]) &&
                Self.validID(p[4]) && !p[4].hasPrefix(".")
        case .sparkle:
            return p.count == 6 && p.starts(with: ["Library", "Caches"]) && Self.thirdPartyID(p[2]) &&
                p[3...4].elementsEqual(["org.sparkle-project.Sparkle", "PersistentDownloads"])
        case .appLog:
            return p.count == 4 && p.starts(with: ["Library", "Logs"]) && Self.thirdPartyID(p[2]) && Self.rotated(p[3])
        case .ollamaManifest:
            return p.count == 7 && p.starts(with: [".ollama", "models", "manifests"]) &&
                p[3...].allSatisfy { Self.validID($0) && !$0.hasPrefix(".") }
        case .ollamaBlob:
            return p.count == 4 && p.starts(with: [".ollama", "models", "blobs"]) &&
                p[3].hasPrefix("sha256-") && Self.hex(String(p[3].dropFirst(7)), length: 64)
        case .huggingFace:
            return p.count == 4 && p.starts(with: [".cache", "huggingface", "hub"]) && Self.hubName(p[3])
        case .hubOrphan:
            return CleanHubCache.orphanBlob(at: location) != nil
        case .lmStudio:
            return p.count >= 5 && p.count <= 6 && p.starts(with: [".lmstudio", "models"]) &&
                Self.validID(p[2]) && Self.validID(p[3]) && ["gguf", "safetensors"].contains(location.url.pathExtension.lowercased())
        case .xcodeBuild:
            guard p.starts(with: ["Library", "Developer", "Xcode", "DerivedData"]) else { return false }
            return (p.count == 5 && p[4] == "ModuleCache.noindex") ||
                (p.count == 7 && p[5] == "Build" && ["Intermediates.noindex", "Products"].contains(p[6]))
        case .worktreeBuild:
            return p.count == 5 && p.starts(with: [".t3", "worktrees"]) &&
                [".build", "build"].contains(p[4])
        case .simLog:
            return p.count == 5 && p.starts(with: ["Library", "Logs", "CoreSimulator"]) &&
                UUID(uuidString: p[3]) != nil && Self.rotated(p[4])
        case .npm:
            return p.count == 3 && p.starts(with: [".npm", "_cacache"]) &&
                ["content-v2", "index-v5"].contains(p[2])
        case .pnpm:
            return p.count == 5 && p.starts(with: ["Library", "pnpm", "store"]) &&
                p[3].range(of: "^v[0-9]+$", options: .regularExpression) != nil
        case .yarnClassic:
            return p.count == 5 && p.starts(with: ["Library", "Caches", "Yarn"]) &&
                p[3].range(of: "^v[0-9]+$", options: .regularExpression) != nil && p[4].hasPrefix("npm-")
        case .yarnBerry:
            return p.count == 4 && p.starts(with: [".yarn", "berry", "cache"]) && p[3].hasSuffix(".zip")
        case .homebrew:
            return p.count == 5 && p.starts(with: ["Library", "Caches", "Homebrew", "downloads"]) &&
                Self.hex(String(p[4].prefix(64)), length: 64) && p[4].dropFirst(64).hasPrefix("--")
        case .pip:
            return p.count == 5 && p.starts(with: ["Library", "Caches", "pip"]) &&
                ["http-v2", "wheels"].contains(p[3]) && Self.hex(p[4], length: 1)
        case .uv:
            let prefixes = [[".cache", "uv"], ["Library", "Caches", "uv"]]
            return prefixes.contains { prefix in
                p.count == prefix.count + 2 && p.starts(with: prefix) &&
                    p[prefix.count].range(of: "^simple-v[0-9]+$", options: .regularExpression) != nil
            }
        case .application:
            return p.count == 2 && p[0] == "Applications" && p[1].hasSuffix(".app")
        case .appData:
            guard p.count == 3, p[0] == "Library" else { return false }
            switch p[1] {
            case "Application Support": return Self.thirdPartyID(p[2])
            case "Preferences": return p[2].hasSuffix(".plist") && Self.thirdPartyID(String(p[2].dropLast(6)))
            case "Saved Application State":
                return p[2].hasSuffix(".savedState") && Self.thirdPartyID(String(p[2].dropLast(11)))
            default: return false
            }
        case .appCache:
            return p.count == 3 && p[0] == "Library" && ["Caches", "Logs"].contains(p[1]) && Self.thirdPartyID(p[2])
        case .appContainer:
            return p.count == 3 && p[0] == "Library" && ["Containers", "Group Containers"].contains(p[1]) &&
                Self.thirdPartyID(p[2])
        case .launchAgent:
            return p.count == 3 && p.starts(with: ["Library", "LaunchAgents"]) &&
                p[2].hasSuffix(".plist") && Self.thirdPartyID(String(p[2].dropLast(6)))
        }
    }

    static func validID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 255 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    static func thirdPartyID(_ value: String) -> Bool {
        let id = CleanBoundary.key(value)
        return validID(value) && value.split(separator: ".").count >= 2 &&
            !id.hasPrefix("com.apple.") && !id.hasPrefix("app.macpulse.") &&
            !id.hasPrefix("group.com.apple.") && !id.hasSuffix(".mobileme")
    }

    static func hex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func rotated(_ name: String) -> Bool {
        name.range(of: #"^[\w.-]+\.log(?:\.[0-9]{1,8}(?:\.gz)?|\.gz)$"#,
                   options: .regularExpression) != nil
    }

    static func hubName(_ name: String) -> Bool {
        guard name.hasPrefix("models--"), validID(name) else { return false }
        let parts = name.components(separatedBy: "--")
        return parts.count == 3 && parts.dropFirst().allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }
}

struct CleanTreeStamp: Codable, Equatable, Sendable {
    let identity: CleanPathIdentity
    let descendants: Data
    let size: CleanSize
    let entries: Int
}

struct CleanReviewedObject: Codable, Equatable, Sendable {
    let rule: CleanRuleID
    let location: CleanLocation
    let parent: CleanPathIdentity
    let stamp: CleanTreeStamp
    let owner: String
}

struct CleanPolicy: Sendable {
    let home: URL
    let device: Int32

    init(home: URL) throws {
        self.home = home
        device = try CleanDirectory.open(home).identity().inode.device
    }

    func inspect(_ location: CleanLocation, rule: CleanRuleID, owner: String,
                 deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 4,
                 commands: CleanCommandRunner = .system) throws -> CleanReviewedObject {
        let parent = try reviewedParent(location, rule: rule, exact: true)
        let identity = try parent.identity()
        guard identity.uid == getuid(), identity.mode & 0o200 != 0, identity.mode & 0o022 == 0 else {
            throw CleanFailure.notOwned
        }
        let stamp = try tree(parent: parent, name: location.name, original: location.url, rule: rule, deadline: deadline) {
            try $0.verify(in: location, commands: commands, deadline: deadline)
        }
        return .init(rule: rule, location: location, parent: identity, stamp: stamp, owner: owner)
    }

    func reviewedParent(_ location: CleanLocation, rule: CleanRuleID, exact: Bool) throws -> CleanDirectory {
        guard rule.accepts(location, home: home) else { throw CleanFailure.forbidden }
        var depth = 0
        return try location.parent(device: device, exact: exact) { directory in
            let info = try directory.identity()
            // The worktree itself is the direct parent of its build output.
            let isWorktree = rule == .worktreeBuild && depth == location.components.count - 1
            guard !info.isDataless, !info.isImmutable else { throw CleanFailure.forbidden }
            if !isWorktree, try CleanBoundary.gitMetadata(in: directory) { throw CleanFailure.forbidden }
            depth += 1
        }
    }

    func revalidate(_ object: CleanReviewedObject, commands: CleanCommandRunner = .system) throws {
        let fresh = try inspect(object.location, rule: object.rule, owner: object.owner, commands: commands)
        guard fresh.stamp == object.stamp, fresh.parent.sameObject(as: object.parent) else { throw CleanFailure.changed }
    }

    func tree(parent: CleanDirectory, name: String, original: URL, rule: CleanRuleID,
              deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 4,
              verifyPackage: ((CleanWorktreePackageRepository) throws -> Void)? = nil) throws -> CleanTreeStamp {
        let first = try parent.identity(name)
        let isHub = rule == .huggingFace
        guard (!(isHub || rule == .worktreeBuild) || first.isDirectory),
              (rule != .hubOrphan || first.isFile && first.links == 1) else { throw CleanFailure.forbidden }
        var hub = CleanHubCache.Layout()
        var digest = SHA256()
        var count = 0
        var size = CleanSize()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var hardlinks = Set<CleanInode>()

        func read(_ parent: CleanDirectory, _ name: String, _ relative: [String], _ depth: Int,
                  checkoutMetadataIndex: Int? = nil) throws {
            if count % 256 == 0 {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw CleanFailure.incomplete }
            }
            count += 1
            guard count <= 60_000, depth <= 48 else { throw CleanFailure.incomplete }
            let boundaryPath = relative.enumerated().reduce(original) { url, entry in
                entry.offset == checkoutMetadataIndex ? url : url.appendingPathComponent(entry.element)
            }
            guard !CleanBoundary.protected(boundaryPath, home: home) else { throw CleanFailure.forbidden }
            let info = try parent.identity(name)
            guard info.inode.device == device else { throw CleanFailure.wrongVolume }
            guard info.uid == getuid(), info.mode & 0o022 == 0 || info.isLink else { throw CleanFailure.notOwned }
            guard !info.isImmutable, !info.isDataless else { throw CleanFailure.forbidden }
            if info.isLink {
                guard !relative.isEmpty else { throw CleanFailure.forbidden }
                let target = try parent.link(name)
                if isHub {
                    guard relative.count >= 3, relative[0] == "snapshots" else { throw CleanFailure.forbidden }
                    let blob = try CleanHubCache.blobName(target, from: relative)
                    hub.links[relative[1], default: [:]][relative.dropFirst(2).joined(separator: "/")] = blob
                } else {
                    guard [.cacheLeaf, .browserAutomation, .derivedData, .largeFile, .worktreeBuild].contains(rule)
                    else { throw CleanFailure.forbidden }
                }
                digest.update(data: Data(target.utf8))
            } else if !info.isFile && !info.isDirectory {
                throw CleanFailure.forbidden
            }
            if !relative.isEmpty {
                try Self.requireContents(relative, info: info, for: rule)
                if isHub {
                    switch relative[0] {
                    case "blobs" where info.isFile:
                        hub.blobs[name] = info.bytes
                    case "refs" where info.isFile:
                        let value = String(decoding: try parent.smallFile(name, limit: 64), as: UTF8.self)
                        hub.refs.append(value.trimmingCharacters(in: .newlines))
                    case "snapshots" where relative.count == 2:
                        hub.revisions.append(name)
                    case "trees" where info.isFile:
                        let listing = try JSONDecoder().decode(CleanHubCache.Tree.self,
                            from: parent.smallFile(name, limit: 1_048_576))
                        hub.trees[String(name.dropLast(5))] = listing
                    default: break
                    }
                }
                digest.update(data: try encoder.encode(relative))
                digest.update(data: try encoder.encode(info))
            }
            if !info.isFile || info.links == 1 || hardlinks.insert(info.inode).inserted {
                size.add(info.size)
            }
            guard info.isDirectory else { return }
            let child = try parent.directory(name)
            guard try child.identity() == info else { throw CleanFailure.forbidden }
            var hasCheckoutMetadata = false
            if checkoutMetadataIndex == relative.count - 1 {
                // The checkout's .git directory owns HEAD, objects and refs.
                guard try !child.has(".git") else { throw CleanWorktreePackageRepository.Failure.unexpected }
            } else if try CleanBoundary.gitMetadata(in: child) {
                guard rule == .worktreeBuild else { throw CleanFailure.forbidden }
                let repository = try CleanWorktreePackageRepository(relative: relative, directory: child)
                try verifyPackage?(repository)
                hasCheckoutMetadata = repository.isCheckout
            }
            let children = try child.names(limit: 60_000 - count).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            guard Set(children.map(CleanBoundary.key)).count == children.count else { throw CleanFailure.forbidden }
            for component in children {
                let metadataIndex = hasCheckoutMetadata && component == ".git" ? relative.count : checkoutMetadataIndex
                try read(child, component, relative + [component], depth + 1, checkoutMetadataIndex: metadataIndex)
            }
            guard try child.identity() == info, try parent.identity(name) == info else { throw CleanFailure.changed }
        }

        try read(parent, name, [], 0)
        if isHub { try hub.validate() }
        guard try parent.identity(name) == first else { throw CleanFailure.changed }
        return .init(identity: first, descendants: Data(digest.finalize()), size: size, entries: count)
    }

    static func validHubHash(_ name: String) -> Bool {
        CleanRuleID.hex(name, length: 40) || CleanRuleID.hex(name, length: 64)
    }

    private static func requireContents(_ path: [String], info: CleanPathIdentity, for rule: CleanRuleID) throws {
        let name = path.last ?? ""
        let lower = CleanBoundary.key(name)
        guard !lower.hasSuffix(".incomplete"), !lower.hasSuffix(".partial"), !lower.hasSuffix(".download"),
              !["cookies", "token", "tokens", "credentials", "credentials.json", "login data"].contains(lower)
        else { throw CleanFailure.forbidden }

        let allowed: Bool
        switch rule {
        case .huggingFace:
            switch path[0] {
            case "blobs": allowed = path.count == 1 ? info.isDirectory : path.count == 2 && info.isFile &&
                validHubHash(name) && info.links == 1
            case "refs": allowed = info.isDirectory || (path.count > 1 && info.isFile && info.bytes <= 64 && info.links == 1)
            case "snapshots":
                allowed = path.count == 1 ? info.isDirectory : CleanRuleID.hex(path[1], length: 40) &&
                    (info.isDirectory || (path.count >= 3 && info.isLink))
            case "trees":
                allowed = path.count == 1 ? info.isDirectory : path.count == 2 && info.isFile && info.links == 1 &&
                    name.hasSuffix(".json") && CleanRuleID.hex(String(name.dropLast(5)), length: 40)
            case ".no_exist":
                allowed = path.count == 1 ? info.isDirectory : CleanRuleID.hex(path[1], length: 40) &&
                    (info.isDirectory || (path.count >= 3 && info.isFile && info.bytes == 0 && info.links == 1))
            default: allowed = false
            }
        case .npm:
            allowed = (info.isDirectory || info.isFile) && CleanRuleID.hex(name, length: name.count) &&
                [2, 60, 64, 124].contains(name.count) || info.isDirectory && name == "sha512"
        case .pip:
            let stem = name.hasSuffix(".body") ? String(name.dropLast(5)) : name
            allowed = info.isDirectory && CleanRuleID.hex(name, length: 1) ||
                info.isFile && (CleanRuleID.hex(stem, length: 56) || name == "origin.json" || name.hasSuffix(".whl"))
        case .cacheLeaf, .browserAutomation, .appCache, .appData, .appContainer:
            // A matching bundle identifier proves the owner, not the nature
            // of a nested backup, model store, project, or document.
            let sensitiveExtensions: Set<String> = ["pdf", "doc", "docx", "xlsx", "pages", "numbers", "key",
                                                    "gguf", "safetensors", "photoslibrary", "xcodeproj", "xcworkspace"]
            allowed = !sensitiveExtensions.contains((lower as NSString).pathExtension) &&
                !["documents", "desktop", "downloads", "projects", "models", "venv", "mail", "photos"].contains(lower)
        case .derivedData:
            allowed = !["archives", "keychains"].contains(lower) && !lower.hasSuffix(".xcarchive")
        case .xcodeBuild:
            allowed = !["sourcepackages", "checkouts", "archives", "keychains"].contains(lower) &&
                !lower.hasSuffix(".xcarchive") && !lower.hasSuffix(".mobileprovision")
        case .appLog, .simLog, .ollamaManifest, .ollamaBlob, .lmStudio, .homebrew, .yarnBerry, .launchAgent:
            allowed = false
        default: allowed = true
        }
        guard allowed else { throw CleanFailure.forbidden }
    }
}
