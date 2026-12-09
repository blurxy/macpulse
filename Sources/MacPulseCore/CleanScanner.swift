import Darwin
import Foundation

public actor CleanScanner {
    public typealias Progress = @Sendable (CleanProgress) -> Void

    private let home: URL
    private let directory: URL
    private let commands: CleanCommandRunner
    private let environment: [String: String]
    private var pass: CleanScanPass?

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                directory: URL = MacPulseData.directory, commands: CleanCommandRunner = .system,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        self.directory = directory
        self.commands = commands
        self.environment = environment
    }

    public func scan(continuing: Bool = false, budget: TimeInterval = 30,
                     progress: Progress = { _ in }) throws -> ScanSnapshot {
        let deadline = ProcessInfo.processInfo.systemUptime + min(30, max(0, budget))
        if !continuing || pass == nil {
            pass = try CleanScanPass(home: home, directory: directory, commands: commands, environment: environment)
        }
        guard let pass else { throw CleanFailure.unavailable }
        do {
            let snapshot = try pass.advance(to: deadline, progress: progress)
            if !snapshot.canContinue { self.pass = nil }
            return snapshot
        } catch {
            self.pass = nil
            throw error
        }
    }
}

private struct CleanScanRoot {
    let location: CleanLocation
    let label: String
    let category: CleanCategory
    var isCustom = false
}

private final class CleanScanPass {
    private let home: URL
    private let catalog: CleanCatalog
    private let device: Int32
    private let roots: [CleanScanRoot]
    private var remainingRoots: ArraySlice<CleanScanRoot>
    private var volume: VolumeAccounting
    private var coverage = CleanCoverage()
    private var issues: [CleanScanIssue] = []
    private var map: [CleanMapRow] = []
    private var cursors: [CleanMapCursor] = []
    private var lastProgress: TimeInterval = -.infinity
    private var hardlinks = Set<CleanInode>()
    private var homeReview: CleanStorageReview?
    private var dataReview: CleanStorageReview?
    private var simulatorReview: CleanStorageReview?
    private let fullDiskAccess: Bool

    init(home: URL, directory: URL, commands: CleanCommandRunner, environment: [String: String]) throws {
        self.home = home
        let policy = try CleanPolicy(home: home)
        device = policy.device
        catalog = CleanCatalog(policy: policy, directory: directory, commands: commands, environment: environment)
        roots = Self.catalog(home: home, environment: environment)
        remainingRoots = roots[...]
        volume = DiskSpace.cleanAccounting(at: home, commands: commands)
        fullDiskAccess = home.path == FileManager.default.homeDirectoryForCurrentUser.path && CleanDiskAccess.canListTrash(home: home)
        let trashPath = home.appendingPathComponent(".Trash").path
        homeReview = try? .init(root: home, device: device, omitted: fullDiskAccess ? [] : [trashPath], collectLarge: true)
        simulatorReview = try? .init(root: home.appendingPathComponent("Library/Developer/CoreSimulator/Devices"), device: device)
        if fullDiskAccess, volume.mountPoint == "/System/Volumes/Data" {
            let data = URL(fileURLWithPath: "/System/Volumes/Data")
            dataReview = try? .init(root: data, device: device,
                                    omitted: [data.path + home.path])
        }
    }

    func advance(to deadline: TimeInterval, progress: CleanScanner.Progress) throws -> ScanSnapshot {
        // Reserve a slice of the pass for reviewing the roots already measured,
        // including when the rest of the map will need another pass.
        let remainingTime = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        let walkDeadline = deadline - min(15, remainingTime / 2)
        while ProcessInfo.processInfo.systemUptime < walkDeadline {
            try Task.checkCancellation()
            if let root = remainingRoots.popFirst() {
                do { cursors.insert(try CleanMapCursor(root: root, device: device, home: home), at: 0) }
                catch CleanFailure.io(ENOENT) { coverage.rootsMissing += 1 }
                catch { record(error, root: root, at: root.location.url, block: true) }
            }
            guard !cursors.isEmpty else {
                if remainingRoots.isEmpty {
                    try advanceWide(until: walkDeadline)
                    if [homeReview, dataReview, simulatorReview].compactMap({ $0 }).allSatisfy(\.done) { break }
                }
                continue
            }
            let cursor = cursors.removeFirst()
            let latest = issues.count
            let done = try cursor.batch(limit: 256, add: { [self] info in
                if info.isFile && info.links > 1 {
                    guard hardlinks.count < 150_000 else {
                        coverage.reasons.insert(.scanLimit)
                        return false
                    }
                    return hardlinks.insert(info.inode).inserted
                }
                return true
            }, issue: { [self] error, url in
                record(error, root: cursor.root, at: url, block: false)
            })
            coverage.entriesVisited += cursor.lastBatchCount
            let time = ProcessInfo.processInfo.systemUptime
            if time - lastProgress >= 0.2 {
                lastProgress = time
                progress(.init(category: cursor.root.category, entries: coverage.entriesVisited,
                               latestIssue: latest < issues.count ? issues.last : nil))
            }
            try advanceWide(until: walkDeadline, limit: 128)
            if done {
                map.append(cursor.row)
                coverage.rootsScanned += 1
            } else { cursors.append(cursor) }
        }
        try Task.checkCancellation()
        var observed = coverage
        var shownMap = map
        let wide = [homeReview, dataReview, simulatorReview].compactMap { $0 }
        let isPartial = !remainingRoots.isEmpty || !cursors.isEmpty || wide.contains { !$0.done }
        if wide.contains(where: \.incomplete) { observed.reasons.insert(.inaccessible) }
        if fullDiskAccess && dataReview == nil { observed.reasons.insert(.metadataUnavailable) }
        if isPartial {
            observed.reasons.insert(.timeBudget)
            shownMap.append(contentsOf: cursors.map(\.row))
        }
        let trash = homeReview?.children.first { $0.url.path == home.appendingPathComponent(".Trash").path }
        let broad = (homeReview?.children ?? []) + (dataReview?.children ?? [])
        var displayedVolume = volume
        let knownBytes = shownMap.reduce(0) { CleanSize.add($0, $1.size.allocated) }
        if fullDiskAccess {
            displayedVolume.mappedBytes = broad.reduce(0) { CleanSize.add($0, $1.size.allocated) }
            let detailed = Set(shownMap.map(\.url))
            shownMap += broad.filter { !detailed.contains($0.url) && ($0.size.allocated > 0 || !$0.complete) }.map { item in
                .init(url: item.url, title: item.url == trash?.url ? "Trash" : Self.display(item.url, home: home),
                      category: .systemData, size: item.size, entries: 0, partial: !item.complete)
            }
        } else {
            displayedVolume.mappedBytes = knownBytes
        }
        var reviewCatalog = catalog
        reviewCatalog.openPaths = catalog.openFiles()
        let context = catalog.context()
        let large = homeReview?.review(catalog: reviewCatalog, deadline: min(deadline, ProcessInfo.processInfo.systemUptime + 3)) ?? []
        let priority = ["Library/Caches", "Library/Developer/CoreSimulator/Devices", ".cache/huggingface/hub"]
        let eligibleMap = (map + cursors.map(\.row)).sorted { left, right in
            let a = priority.firstIndex { left.url.path == home.appendingPathComponent($0).path } ?? priority.count
            let b = priority.firstIndex { right.url.path == home.appendingPathComponent($0).path } ?? priority.count
            return a < b
        }
        let reviewed = reviewCatalog.review(map: eligibleMap, context: context, deadline: deadline,
                                            simulatorSizes: simulatorReview?.children ?? [])
        if reviewed.incomplete { observed.reasons.insert(.timeBudget) }
        return .init(coverage: observed, volume: displayedVolume, map: shownMap,
                     candidates: reviewed.rows, issues: issues, canContinue: isPartial || reviewed.incomplete,
                     slotKinds: context.slots, largeFiles: large, fullDiskAccess: fullDiskAccess,
                     trashBytes: fullDiskAccess && trash?.complete == true ? trash?.size.allocated : nil)
    }

    private func advanceWide(until deadline: TimeInterval, limit: Int = 2048) throws {
        for review in [homeReview, simulatorReview, dataReview].compactMap({ $0 }) where !review.done {
            let before = review.entries
            try review.advance(until: deadline, limit: limit)
            coverage.entriesVisited += review.entries - before
        }
    }

    private func record(_ error: Error, root: CleanScanRoot, at url: URL, block: Bool) {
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
            issues.append(.init(location: location, reason: reason, detail: "\(root.label) · \(error.localizedDescription)"))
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

private final class CleanMapCursor {
    private struct Frame {
        let directory: CleanDirectory
        let stream: CleanDirectoryEntries
        let url: URL
    }

    let root: CleanScanRoot
    private let device: Int32
    private let home: URL
    private var stack: [Frame] = []
    private var size = CleanSize()
    private var entries = 1
    private var countedRoot = false
    private var partial = false
    private(set) var lastBatchCount = 1

    init(root: CleanScanRoot, device: Int32, home: URL) throws {
        self.root = root
        self.device = device
        self.home = home
        guard !CleanBoundary.protected(root.location.url, home: home) else { throw CleanFailure.forbidden }
        // The system Applications and Library paths have a signed/system root
        // ancestor and end on the Data volume through Apple's fixed firmlinks.
        let parent: CleanDirectory
        if root.location.root.path == "/" {
            parent = try CleanDirectory.open(root.location.url.deletingLastPathComponent())
        } else {
            parent = try root.location.parent(device: device) { directory in
                guard !(try CleanBoundary.gitMetadata(in: directory)) else { throw CleanFailure.forbidden }
            }
        }
        let identity = try parent.identity(root.location.name)
        guard identity.inode.device == device, !identity.isDataless, !identity.isLink else { throw CleanFailure.forbidden }
        size.add(identity.size)
        if identity.isDirectory {
            let directory = try parent.directory(root.location.name)
            guard !(try CleanBoundary.gitMetadata(in: directory)) else { throw CleanFailure.forbidden }
            try push(directory, url: root.location.url)
        }
    }

    var row: CleanMapRow {
        .init(url: root.location.url, title: root.label, category: root.category, size: size,
              entries: entries, partial: partial || !stack.isEmpty)
    }

    func batch(limit: Int, add: (CleanPathIdentity) -> Bool, issue: (Error, URL) -> Void) throws -> Bool {
        try Task.checkCancellation()
        lastBatchCount = countedRoot ? 0 : 1
        countedRoot = true
        for _ in 0..<limit {
            guard let frame = stack.last else { return true }
            let name: String?
            do { name = try frame.stream.next() }
            catch {
                partial = true
                issue(error, frame.url)
                stack.removeLast()
                continue
            }
            guard let name else { stack.removeLast(); continue }
            entries += 1
            lastBatchCount += 1
            if entries >= 1_000_000 {
                partial = true
                issue(CleanFailure.incomplete, root.location.url)
                stack.removeAll()
                return true
            }
            let url = frame.url.appendingPathComponent(name)
            if CleanBoundary.protectedChild(name, in: frame.url, home: home) { continue }
            if isAnotherRoot(url) { continue }
            do {
                let info = try frame.directory.identity(name)
                guard info.inode.device == device, !info.isDataless else { continue }
                if info.isLink { continue }
                if add(info) { size.add(info.size) }
                if info.isDirectory, !isPackage(name), !isProvider(frame, name: name) {
                    guard stack.count < 48 else { throw CleanFailure.incomplete }
                    let child = try frame.directory.directory(name)
                    guard !(try CleanBoundary.gitMetadata(in: child)) else { continue }
                    try push(child, url: url)
                }
            } catch {
                partial = true
                issue(error, url)
            }
        }
        return stack.isEmpty
    }

    private func push(_ directory: CleanDirectory, url: URL) throws {
        guard try directory.identity().inode.device == device else { throw CleanFailure.wrongVolume }
        stack.append(.init(directory: directory, stream: try directory.entries(), url: url))
    }

    private func isAnotherRoot(_ url: URL) -> Bool {
        let partialPath = url.path.dropFirst(home.path.count + 1)
        let known: Set<String> = [".cache/huggingface/hub/blobs", "Library/Logs/CoreSimulator", "Library/Caches/Homebrew",
                                  "Library/Caches/Yarn", "Library/Caches/pip", "Library/Caches/uv"]
        return url.path.hasPrefix(home.path + "/") && known.contains(String(partialPath))
    }

    private func isPackage(_ name: String) -> Bool {
        ["app", "bundle", "framework", "plugin", "xcodeproj", "xcworkspace", "simruntime", "pkg", "appex"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    private func isProvider(_ frame: Frame, name: String) -> Bool {
        // Skip well-known provider homes without inspecting their contents.
        if frame.url.path == home.appendingPathComponent("Library/Application Support").path {
            let providers = ["dropbox", "onedrive", "box", "googledrive", "fileprovider", "cloudstorage", "icloud"]
            return providers.contains { CleanBoundary.key(name).contains($0) }
        }
        return false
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
