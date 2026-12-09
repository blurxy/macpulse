import Darwin
import Foundation

public actor CleanScanner {
    public typealias Progress = @Sendable (CleanProgress) -> Void

    private let home: URL
    private let directory: URL
    private let commands: CleanCommandRunner
    private let environment: [String: String]
    private var pass: CleanScanPass?
    private var running = false

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                directory: URL = MacPulseData.directory, commands: CleanCommandRunner = .system,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        self.directory = directory
        self.commands = commands
        self.environment = environment
    }

    public var hasCheckpoint: Bool { pass != nil && !running }

    public func scan(continuing: Bool = false, budget: TimeInterval = .infinity,
                     progress: @escaping Progress = { _ in }) async throws -> ScanSnapshot {
        guard !running else { throw CleanFailure.locked }
        running = true
        defer { running = false }
        let checkpoint = continuing ? pass : nil
        pass = nil
        let worker = Task.detached(priority: .utility) { [home, directory, commands, environment] in
            let deadline = ProcessInfo.processInfo.systemUptime + max(0, budget)
            let current = try checkpoint ?? CleanScanPass(home: home, directory: directory,
                                                          commands: commands, environment: environment)
            do {
                let snapshot = try current.advance(to: deadline, progress: progress)
                return (snapshot: Optional(snapshot), checkpoint: snapshot.canContinue ? current : nil)
            } catch is CancellationError {
                return (snapshot: nil, checkpoint: current)
            }
        }
        let result = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        pass = result.checkpoint
        guard let snapshot = result.snapshot else { throw CancellationError() }
        return snapshot
    }
}

private struct CleanScanRoot {
    let location: CleanLocation
    let label: String
    let category: CleanCategory
    var isCustom = false
}

// The scanner actor hands off exclusive access to one utility task at a time.
// Directory streams stay open in memory when work pauses.
private final class CleanScanPass: @unchecked Sendable {
    private let home: URL
    private let catalog: CleanCatalog
    private let device: Int32
    private let wide: [CleanStorageReview]
    private let fullDiskAccess: Bool
    private let homeReview: CleanStorageReview
    private let trashReview: CleanStorageReview?
    private var remainingWide: ArraySlice<CleanStorageReview>
    private var remainingRoots: ArraySlice<CleanScanRoot>
    private var cursor: CleanMapCursor?
    private let simulatorReview: CleanStorageReview?
    private var coverage = CleanCoverage()
    private var issues: [CleanScanIssue] = []
    private var map: [CleanMapRow] = []
    private var lastProgress: TimeInterval = -.infinity
    private var mapReady = false
    private let volume: VolumeAccounting
    private let catalogHardlinks = CleanStorageReview.Hardlinks()

    init(home: URL, directory: URL, commands: CleanCommandRunner, environment: [String: String]) throws {
        self.home = home
        let policy = try CleanPolicy(home: home)
        device = policy.device
        catalog = CleanCatalog(policy: policy, directory: directory, commands: commands, environment: environment)
        remainingRoots = Self.catalog(home: home, environment: environment)[...]
        volume = DiskSpace.cleanAccounting(at: home, commands: commands)
        fullDiskAccess = home.path == FileManager.default.homeDirectoryForCurrentUser.path && CleanDiskAccess.canListTrash(home: home)
        let expectedData = fullDiskAccess && volume.mountPoint == "/System/Volumes/Data"
        let hardlinks = CleanStorageReview.Hardlinks()
        let trash = home.appendingPathComponent(".Trash")
        // Count Trash first so its standalone measurement includes its linked
        // files, even when another name for the same inode is outside Trash.
        trashReview = fullDiskAccess ? try? .init(root: trash, device: device, scope: .trash, hardlinks: hardlinks) : nil
        homeReview = try .init(root: home, device: device, collectLarge: true, hardlinks: hardlinks)
        simulatorReview = try? .init(root: home.appendingPathComponent("Library/Developer/CoreSimulator/Devices"),
                                    device: device, scope: .simulators)
        let data = URL(fileURLWithPath: "/System/Volumes/Data")
        let homeInode = try CleanDirectory.open(home).identity().inode
        let dataReview: CleanStorageReview? = expectedData ? try? .init(root: data, device: device,
            omitted: [data.path + home.path], home: URL(fileURLWithPath: data.path + home.path),
            excludingInode: homeInode, hardlinks: hardlinks) : nil
        wide = [trashReview, homeReview, dataReview].compactMap { $0 }
        remainingWide = (wide + [simulatorReview].compactMap { $0 })[...]
        if (expectedData && dataReview == nil) || (fullDiskAccess && trashReview == nil) {
            coverage.reasons.insert(.metadataUnavailable)
        }
    }

    private var mappedBytes: Int64 { wide.reduce(0) { CleanSize.add($0, $1.size.allocated) } }

    func advance(to deadline: TimeInterval, progress: CleanScanner.Progress) throws -> ScanSnapshot {
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            if let review = remainingWide.first {
                let before = review.entries
                if !review.done {
                    let area = review === trashReview ? "Trash" : Self.display(review.currentArea, home: home)
                    publish(.systemData, area, progress: progress)
                    defer { coverage.entriesVisited += review.entries - before }
                    try review.advance(until: deadline) { [self] error, url in
                        record(error, label: "Storage map", at: url, block: false)
                    }
                }
                if review.done { _ = remainingWide.popFirst() }
            } else {
                if cursor == nil {
                    guard let root = remainingRoots.popFirst() else { mapReady = true; break }
                    do { cursor = try CleanMapCursor(root: root, device: device, home: home, hardlinks: catalogHardlinks) }
                    catch CleanFailure.io(ENOENT) { coverage.rootsMissing += 1 }
                    catch { record(error, label: root.label, at: root.location.url, block: true) }
                }
                guard let cursor else { continue }
                publish(cursor.root.category, cursor.root.label, progress: progress)
                let before = cursor.entries
                defer { coverage.entriesVisited += cursor.entries - before }
                try cursor.advance(until: deadline) { [self] error, url in
                    record(error, label: cursor.root.label, at: url, block: false)
                }
                if cursor.done {
                    map.append(cursor.row)
                    coverage.rootsScanned += 1
                    self.cursor = nil
                }
            }
        }
        try Task.checkCancellation()
        var displayedVolume = volume
        displayedVolume.mappedBytes = mappedBytes
        var shownMap = map + (cursor.map { [$0.row] } ?? [])
        let detailed = Set(shownMap.map(\.url))
        shownMap += wide.filter { $0 !== trashReview }.flatMap(\.children).filter {
            !detailed.contains($0.url) && ($0.size.allocated > 0 || !$0.complete)
        }.map {
            .init(url: $0.url, title: Self.display($0.url, home: home), category: .systemData, size: $0.size,
                  entries: 0, partial: !$0.complete, isInventorySummary: true)
        }
        if let trashReview {
            shownMap.append(.init(url: trashReview.root, title: "Trash", category: .systemData, size: trashReview.size,
                                  entries: trashReview.entries, partial: !trashReview.done || trashReview.incomplete,
                                  isInventorySummary: true))
        }
        let trashBytes = trashReview.flatMap { $0.done && !$0.incomplete ? $0.size.allocated : nil }
        var observed = coverage
        let beforeReview = ProcessInfo.processInfo.systemUptime
        guard mapReady, beforeReview < deadline else {
            observed.reasons.insert(.timeBudget)
            return .init(coverage: observed, volume: displayedVolume, map: shownMap, issues: issues, canContinue: true,
                         fullDiskAccess: fullDiskAccess, trashBytes: trashBytes)
        }

        publish(.systemData, "Reviewing cleanup rules", force: true, progress: progress)
        var reviewCatalog = catalog
        reviewCatalog.openPaths = catalog.openFiles()
        let context = catalog.context()
        let large = homeReview.review(catalog: reviewCatalog, deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 3))
        let reviewed = reviewCatalog.review(map: map, context: context, deadline: deadline,
                                            simulatorSizes: simulatorReview?.children ?? [])
        try Task.checkCancellation()
        if reviewed.incomplete { observed.reasons.insert(.timeBudget) }
        return .init(coverage: observed, volume: displayedVolume, map: shownMap,
                     candidates: reviewed.rows, issues: issues, canContinue: reviewed.incomplete,
                     slotKinds: context.slots, largeFiles: large, fullDiskAccess: fullDiskAccess, trashBytes: trashBytes)
    }

    private func publish(_ category: CleanCategory, _ area: String, force: Bool = false,
                         progress: CleanScanner.Progress) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastProgress >= 0.25 else { return }
        lastProgress = now
        progress(.init(category: category, entries: coverage.entriesVisited, latestIssue: issues.last,
                       mappedBytes: mappedBytes, area: area))
    }

    private func record(_ error: Error, label: String, at url: URL, block: Bool) {
        let reason: CleanCoverageReason
        switch error {
        case CleanFailure.forbidden, CleanFailure.wrongVolume: reason = .protectedLocation
        case CleanFailure.io(EACCES), CleanFailure.io(EPERM): reason = .permissionDenied
        case CleanFailure.io(ENOENT), CleanFailure.changed: reason = .changed
        case CleanFailure.incomplete: reason = .scanLimit
        default: reason = .inaccessible
        }
        if block { coverage.rootsBlocked += 1 }
        coverage.reasons.insert(reason)
        guard issues.count < 48 else { return }
        let location = Self.display(url, home: home)
        if !issues.contains(where: { $0.location == location && $0.reason == reason }) {
            issues.append(.init(location: location, reason: reason, detail: "\(label) · \(error.localizedDescription)"))
        }
    }

    static func display(_ url: URL, home: URL) -> String {
        if url.path == home.path { return "~" }
        return url.path.hasPrefix(home.path + "/") ? "~" + url.path.dropFirst(home.path.count) : url.path
    }

    private static func catalog(home: URL, environment: [String: String]) -> [CleanScanRoot] {
        let known: [(String, String, CleanCategory)] = [
            (".ollama/models", "Ollama model store", .aiModels),
            (".cache/huggingface/hub/blobs", "Hugging Face shared blobs", .aiModels),
            (".cache/huggingface/hub", "Hugging Face and MLX Hub downloads", .aiModels),
            (".lmstudio/models", "LM Studio model store", .aiModels),
            (".t3/worktrees", "T3 worktree builds", .developer),
            ("Library/Developer/Xcode/DerivedData", "Xcode build artifacts", .developer),
            ("Library/Logs/CoreSimulator", "Simulator logs", .developer),
            ("Library/Developer/CoreSimulator/Devices", "Simulator device data", .developer),
            ("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", "Docker virtual disk", .developer),
            (".npm/_cacache", "npm download cache", .developer),
            ("Library/pnpm/store", "pnpm store", .developer),
            ("Library/Caches/Yarn", "Yarn classic cache", .developer),
            (".yarn/berry/cache", "Yarn global cache", .developer),
            ("Library/Caches/Homebrew", "Homebrew cache", .developer),
            ("Library/Caches/pip", "pip download cache", .developer),
            (".cache/uv", "uv download cache", .developer),
            ("Library/Caches/uv", "uv download cache", .developer),
            ("Applications", "User-installed apps", .appLeftovers),
            ("Library/Saved Application State", "App saved state", .appLeftovers),
            ("Library/Preferences", "App preferences", .appLeftovers),
            ("Library/Application Support", "App support data", .appLeftovers),
            ("Library/Logs", "User logs", .systemData),
            ("Library/Caches", "User caches", .systemData)
        ]
        var roots = known.map { path, name, category in
            CleanScanRoot(location: .init(root: home, path.split(separator: "/").map(String.init)),
                          label: name, category: category)
        }
        let systemRoots: [(String, String, CleanCategory)] = [
            ("/Applications", "Installed apps", CleanCategory.appLeftovers),
            ("/Library/Developer/CoreSimulator/Volumes", "Simulator runtime volumes", .developer),
            ("/Library/Developer/CoreSimulator/Profiles/Runtimes", "Simulator runtime images", .developer)
        ]
        for (path, label, cat) in systemRoots where home.path == FileManager.default.homeDirectoryForCurrentUser.path {
            roots.append(.init(location: .init(root: URL(fileURLWithPath: "/"), path.split(separator: "/").map(String.init)),
                               label: label, category: cat))
        }

        let hf = environment["HF_HUB_CACHE"] ?? environment["HUGGINGFACE_HUB_CACHE"] ??
            environment["HF_HOME"].map { $0 + "/hub" }
        for (name, path) in [("Custom Ollama model store", environment["OLLAMA_MODELS"]), ("Custom Hub cache", hf)] {
            guard let path, path.hasPrefix(home.path + "/") else { continue }
            let location = CleanLocation(root: home, path.dropFirst(home.path.count).split(separator: "/").map(String.init))
            guard location.components.allSatisfy(CleanDirectory.validName),
                  !roots.contains(where: { CleanBoundary.contains(location.url, inside: $0.location.url) ||
                      CleanBoundary.contains($0.location.url, inside: location.url) }) else { continue }
            roots.insert(.init(location: location, label: name, category: .aiModels, isCustom: true), at: 0)
        }
        return roots
    }
}

private struct CleanMapCursor {
    let root: CleanScanRoot
    let inventory: CleanStorageReview?
    private let rootSize: CleanSize

    init(root: CleanScanRoot, device: Int32, home: URL, hardlinks: CleanStorageReview.Hardlinks) throws {
        self.root = root
        let url = root.location.url
        guard !CleanBoundary.protected(url, home: home) else { throw CleanFailure.forbidden }
        let parent: CleanDirectory
        if root.location.root.path == "/" {
            parent = try CleanDirectory.open(url.deletingLastPathComponent())
        } else {
            parent = try root.location.parent(device: device) { directory in
                guard !(try CleanBoundary.gitMetadata(in: directory)) else { throw CleanFailure.forbidden }
            }
        }
        let identity = try parent.identity(root.location.name)
        guard identity.inode.device == device, !identity.isDataless, !identity.isLink else { throw CleanFailure.forbidden }
        if identity.isDirectory {
            let nested = [".cache/huggingface/hub/blobs", "Library/Logs/CoreSimulator", "Library/Caches/Homebrew",
                          "Library/Caches/Yarn", "Library/Caches/pip", "Library/Caches/uv"]
            let scope: CleanStorageReview.Scope = root.location.components == CleanWorktreeBuilds.rootPath
                ? .worktreeBuilds : .catalog
            inventory = try .init(root: url, device: device, omitted: Set(nested.map { home.path + "/" + $0 }),
                                  scope: scope, home: home, hardlinks: hardlinks)
            rootSize = .init()
        } else {
            inventory = nil
            rootSize = hardlinks.count(identity.inode, links: UInt32(identity.links)) ? identity.size : .init()
        }
    }

    var done: Bool { inventory?.done ?? true }
    var entries: Int { inventory?.entries ?? 1 }
    var row: CleanMapRow {
        .init(url: root.location.url, title: root.label, category: root.category, size: inventory?.size ?? rootSize,
              entries: entries, partial: !done || inventory?.incomplete == true)
    }

    func advance(until deadline: TimeInterval, issue: (Error, URL) -> Void) throws {
        try inventory?.advance(until: deadline, issue: issue)
    }
}

extension DiskSpace {
    public static func cleanAccounting(at home: URL, commands: CleanCommandRunner = .system) -> VolumeAccounting {
        let disk = read(at: home)
        let options = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeUUIDStringKey])
        let important = options?.volumeAvailableCapacityForImportantUsage.flatMap { bytes in
            disk.map { max(0, bytes - $0.freeBytes) }
        }
        var info = statfs()
        let mounted: String? = statfs(home.path, &info) == 0 ? withUnsafeBytes(of: &info.f_mntonname) {
            String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
        } : nil
        var accounting = VolumeAccounting(disk: disk, mountPoint: mounted,
                                          volumeUUID: options?.volumeUUIDString,
                                          potentiallyAvailableBytes: important)
        guard let mounted, ["/", "/System/Volumes/Data"].contains(mounted) else { return accounting }
        func plist(_ args: [String]) -> [String: Any]? {
            let result = commands("/usr/sbin/diskutil", args, home: home, timeout: 1.5)
            guard result.succeeded else { return nil }
            return (try? PropertyListSerialization.propertyList(from: result.output, format: nil)) as? [String: Any]
        }
        if let meta = plist(["info", "-plist", mounted]) {
            accounting.containerBytes = (meta["APFSContainerSize"] as? NSNumber)?.int64Value
            if accounting.containerBytes == nil, let reference = meta["APFSContainerReference"] as? String,
               reference.range(of: "^disk[0-9]{1,4}$", options: .regularExpression) != nil,
               let containers = plist(["apfs", "list", "-plist", reference])?["Containers"] as? [[String: Any]],
               let match = containers.first(where: { $0["ContainerReference"] as? String == reference }) {
                accounting.containerBytes = (match["CapacityCeiling"] as? NSNumber)?.int64Value
            }
        }
        accounting.snapshotCount = (plist(["apfs", "listSnapshots", "-plist", mounted])?["Snapshots"] as? [Any])?.count
        let tm = commands("/usr/bin/tmutil", ["listlocalsnapshots", "/"], home: home, timeout: 1.5, limit: 65_536)
        if tm.succeeded {
            accounting.timeMachineSnapshotCount = tm.text.split(separator: "\n").filter { $0.hasPrefix("com.apple.TimeMachine.") }.count
        }
        return accounting
    }
}
