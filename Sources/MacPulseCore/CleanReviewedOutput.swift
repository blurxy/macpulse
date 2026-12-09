import Darwin
import Foundation

struct CleanHubOrphans {
    let catalog: CleanCatalog
    private let owner = "Hugging Face Hub"

    func rows(root: CleanLocation, map: CleanMapRow, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        let inventory: CleanHubCache.OrphanInventory
        do {
            guard !map.partial else { throw CleanFailure.incomplete }
            inventory = try CleanHubCache.orphanInventory(root: root, device: catalog.policy.device, deadline: deadline)
        } catch {
            return [catalog.report(map, owner: owner, reason: "Clean could not check every model snapshot. Cached files stay in place.")]
        }

        return inventory.blobs.sorted { $0.url.path < $1.url.path }.map { blob in
            let reason = keepReason(for: blob, inventory: inventory, state: state, deadline: deadline)
            let size = inventory.files[blob.url.path]?.size ?? .init()
            let label = String(blob.name.prefix(12))
            let group = inventory.group(for: blob)
            if reason == nil {
                let objects = group.compactMap {
                    try? catalog.policy.inspect($0, rule: .hubOrphan, owner: owner, deadline: deadline)
                }
                if objects.count == group.count, objects.allSatisfy({ inventory.files[$0.location.url.path] == $0.stamp.identity }) {
                    return .init(category: .aiModels, title: "Unused model file · " + label, owner: owner, url: blob.url,
                                 size: objects.reduce(into: CleanSize()) { $0.add($1.stamp.size) },
                                 modified: objects.last?.stamp.identity.modified, risk: .safe,
                                 evidence: "No downloaded model uses this file.", effect: "It downloads again if needed.",
                                 objects: objects)
                }
            }
            return .kept(category: .aiModels, title: "Cached model file · " + label, owner: owner, url: blob.url, size: size,
                         evidence: reason ?? "Clean could not verify this file and its companion files.")
        }
    }

    func recheck(_ object: CleanReviewedObject, state: CleanRunState) throws {
        guard let blob = CleanHubCache.orphanBlob(at: object.location) else { throw CleanFailure.forbidden }
        let root = CleanLocation(root: catalog.home, CleanHubCache.rootPath)
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        let inventory = try CleanHubCache.orphanInventory(root: root, device: catalog.policy.device, deadline: deadline)
        guard inventory.files[object.location.url.path] == object.stamp.identity,
              keepReason(for: blob, inventory: inventory, state: state, deadline: deadline) == nil
        else { throw CleanFailure.changed }
    }

    private func keepReason(for blob: CleanLocation, inventory: CleanHubCache.OrphanInventory,
                            state: CleanRunState, deadline: TimeInterval) -> String? {
        let group = inventory.group(for: blob)
        let identities = group.compactMap { inventory.files[$0.url.path] }
        guard identities.count == group.count else { return "Clean could not verify the model file." }
        if identities.contains(where: { inventory.referenced.contains($0.inode) }) {
            return "A downloaded snapshot uses this file."
        }
        if inventory.hasIncompleteDownload(for: blob) {
            return "An incomplete download is present."
        }
        if identities.contains(where: { !$0.isFile || $0.links != 1 }) {
            return "Clean could not verify that these are independent files."
        }
        if identities.contains(where: { Date().timeIntervalSince($0.modified) < 86_400 }) {
            return "The model file or a companion file was modified within the last 24 hours."
        }
        guard state.free(of: .gpuModel) else { return "A model slot is held or could not be checked." }
        for file in group {
            switch catalog.fileActivity(file, until: deadline) {
            case .open: return "A process has this file or a companion file open."
            case .unavailable: return "Clean could not check whether these files are open."
            case .idle: continue
            }
        }
        return nil
    }
}

struct CleanWorktreeBuilds {
    let catalog: CleanCatalog
    static let rootPath = [".t3", "worktrees"]
    static let buildNames = [".build", "build"]
    private let owner = "T3 worktree"

    func rows(root: CleanLocation, map: CleanMapRow, deadline: TimeInterval) -> [CleanCandidate] {
        let workingDirectories = buildWorkingDirectories(deadline: deadline)
        var rows: [CleanCandidate] = []
        do {
            let projects = try CleanDirectory.open(root.url)
            for project in try projects.names(limit: 512).sorted() {
                guard try projects.identity(project).isDirectory else { continue }
                let projectFolder = try projects.directory(project)
                for name in try projectFolder.names(limit: 512).sorted() {
                    try Task.checkCancellation()
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw CleanFailure.incomplete }
                    guard try projectFolder.identity(name).isDirectory else { continue }
                    let worktree = root.child(project).child(name)
                    let builds = Self.buildNames.compactMap { name -> (CleanLocation, CleanPathIdentity)? in
                        let build = worktree.child(name)
                        guard let info = catalog.identity(build) else { return nil }
                        return (build, info)
                    }
                    guard !builds.isEmpty else { continue }
                    let worktreeReason = keepReason(for: worktree, workingDirectories: workingDirectories, deadline: deadline)
                    for (build, info) in builds {
                        let title = "Worktree build · " + worktree.name + "/" + build.name
                        let reason: String
                        if let keep = worktreeReason ?? keepReason(forBuild: build, identity: info, deadline: deadline) {
                            reason = keep
                        } else {
                            do {
                                let object = try catalog.policy.inspect(build, rule: .worktreeBuild, owner: owner,
                                                                        deadline: deadline, commands: catalog.commands)
                                guard object.stamp.identity == info else { throw CleanFailure.changed }
                                rows.append(.init(category: .developer, title: title, owner: owner, url: build.url,
                                    size: object.stamp.size, modified: info.modified, risk: .safe,
                                    evidence: "Older build output from a clean Git worktree.",
                                    effect: "It is regenerated the next time the project builds.", objects: [object]))
                                continue
                            } catch let failure as CleanWorktreePackageRepository.Failure {
                                reason = failure.localizedDescription
                            } catch {
                                reason = "Clean could not verify the build folder contents."
                            }
                        }
                        rows.append(.kept(category: .developer, title: title, owner: owner, url: build.url, size: info.size,
                            evidence: reason))
                    }
                }
            }
        } catch {
            rows.append(catalog.report(map, owner: owner, reason: "Clean could not check every worktree for build output."))
        }
        return rows
    }

    func recheck(_ object: CleanReviewedObject) throws {
        let build = object.location
        let worktree = CleanLocation(root: build.root, Array(build.components.dropLast()))
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        guard keepReason(for: worktree, workingDirectories: buildWorkingDirectories(deadline: deadline), deadline: deadline) == nil,
              keepReason(forBuild: build, identity: object.stamp.identity, deadline: deadline) == nil
        else { throw CleanFailure.changed }
    }

    private func keepReason(for worktree: CleanLocation, workingDirectories: [URL]?, deadline: TimeInterval) -> String? {
        guard !CleanBoundary.protected(worktree.url, home: catalog.home),
              let parent = try? CleanDirectory.open(worktree.url), let git = try? parent.identity(".git"),
              git.isDirectory || git.isFile,
              let top = gitCommand(["rev-parse", "--show-toplevel"],
                                   in: worktree, commands: catalog.commands, deadline: deadline),
              top.succeeded, top.text == worktree.url.path + "\n"
        else { return "Clean could not verify this Git worktree." }
        guard let status = gitCommand(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"],
                                      in: worktree, commands: catalog.commands, deadline: deadline), status.succeeded
        else { return "Clean could not check this worktree for changes." }
        guard status.output.isEmpty else { return "This worktree has uncommitted changes." }
        guard let workingDirectories else { return "Clean could not check for active builds." }
        if workingDirectories.contains(where: { CleanBoundary.contains($0, inside: worktree.url) }) {
            return "A build process is active in this worktree."
        }
        return nil
    }

    private func keepReason(forBuild build: CleanLocation, identity: CleanPathIdentity, deadline: TimeInterval) -> String? {
        guard identity.isDirectory else { return "Clean could not verify this build folder." }
        let worktree = CleanLocation(root: build.root, Array(build.components.dropLast()))
        guard let tracked = gitCommand(["ls-files", "-z", "--", build.name], in: worktree,
                                       commands: catalog.commands, deadline: deadline), tracked.succeeded
        else { return "Clean could not check the build folder for tracked files." }
        guard tracked.output.isEmpty else { return "Git tracks files in this build folder." }
        guard Date().timeIntervalSince(identity.modified) >= 86_400 else {
            return "This build folder was modified within the last 24 hours."
        }
        switch catalog.fileActivity(build, until: deadline) {
        case .idle: return nil
        case .open: return "A process has files open in this build folder."
        case .unavailable: return "Clean could not check whether files in this build folder are open."
        }
    }

    private func buildWorkingDirectories(deadline: TimeInterval) -> [URL]? {
        let budget = min(2, deadline - ProcessInfo.processInfo.systemUptime)
        guard budget > 0 else { return nil }
        let result = catalog.commands("/usr/sbin/lsof", ["-nP", "-a", "-d", "cwd", "-c",
            "/^(swift-build|swift-frontend|xcodebuild)$/", "-F0n"], home: catalog.home, timeout: budget, limit: 262_144)
        if result.status == 1, result.output.isEmpty, !result.cancelled, !result.timedOut { return [] }
        guard result.succeeded else { return nil }

        let dataPrefix = "/System/Volumes/Data/"
        var directories: [URL] = []
        var awaitingPath = false
        for field in result.text.split(separator: "\0") {
            let line = field.drop(while: { $0 == "\n" })
            if line.first == "p", Int32(line.dropFirst()) != nil, !awaitingPath {
                awaitingPath = true
            } else if line == "fcwd", awaitingPath {
                continue
            } else if line.hasPrefix("n/"), awaitingPath {
                let path = String(line.dropFirst())
                let rootPath = path.hasPrefix(dataPrefix) ? String(path.dropFirst(dataPrefix.count - 1)) : path
                directories.append(URL(fileURLWithPath: rootPath, isDirectory: true))
                awaitingPath = false
            } else if !line.isEmpty {
                return nil
            }
        }
        return !awaitingPath && !directories.isEmpty ? directories : nil
    }
}

struct CleanWorktreePackageRepository {
    enum Failure: LocalizedError {
        case unexpected, workspaceState, unknownCheckout, checkoutCheck, dirtyCheckout, mirrorCheck

        var errorDescription: String? {
            switch self {
            case .unexpected: return "Clean could not verify a nested Git repository in this build folder."
            case .workspaceState: return "Clean could not read the package workspace state for this build folder."
            case .unknownCheckout: return "A package checkout is missing from the workspace state."
            case .checkoutCheck: return "Clean could not check a package checkout for local changes."
            case .dirtyCheckout: return "A package checkout in this build folder has local changes."
            case .mirrorCheck: return "Clean could not verify that a package repository is a bare mirror."
            }
        }
    }

    private struct WorkspaceState: Decodable {
        struct Workspace: Decodable {
            struct Dependency: Decodable { let subpath: String }
            let dependencies: [Dependency]
        }
        let object: Workspace
    }

    private let relative: [String]
    let isCheckout: Bool

    init(relative: [String], directory: CleanDirectory) throws {
        guard relative.count >= 2 else { throw Failure.unexpected }
        let packagePath = relative.dropLast(2)
        guard packagePath.isEmpty || packagePath.last == "SourcePackages" else { throw Failure.unexpected }
        switch relative[relative.count - 2] {
        case "checkouts":
            guard let metadata = try? directory.identity(".git"), metadata.isDirectory || metadata.isFile else {
                throw Failure.unexpected
            }
            isCheckout = true
        case "repositories":
            guard try !directory.has(".git") else { throw Failure.mirrorCheck }
            isCheckout = false
        default:
            throw Failure.unexpected
        }
        self.relative = relative
    }

    func verify(in build: CleanLocation, commands: CleanCommandRunner, deadline: TimeInterval) throws {
        let package = CleanLocation(root: build.root, build.components + relative.dropLast(2))
        guard let directory = try? CleanDirectory.open(package.url),
              let data = try? directory.smallFile("workspace-state.json", limit: 1_048_576),
              let state = try? JSONDecoder().decode(WorkspaceState.self, from: data)
        else { throw Failure.workspaceState }

        let repository = CleanLocation(root: build.root, build.components + relative)
        if !isCheckout {
            guard let result = gitCommand(["rev-parse", "--is-bare-repository"], in: repository,
                                          commands: commands, deadline: deadline),
                  result.succeeded, result.text == "true\n" else { throw Failure.mirrorCheck }
        } else {
            guard state.object.dependencies.contains(where: { $0.subpath == repository.name }) else {
                throw Failure.unknownCheckout
            }
            guard let top = gitCommand(["rev-parse", "--show-toplevel"], in: repository,
                                       commands: commands, deadline: deadline),
                  top.succeeded, top.text == repository.url.path + "\n",
                  let status = gitCommand(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"],
                                          in: repository, commands: commands, deadline: deadline),
                  status.succeeded
            else { throw Failure.checkoutCheck }
            guard status.output.isEmpty else { throw Failure.dirtyCheckout }
        }
    }
}

private func gitCommand(_ arguments: [String], in repository: CleanLocation,
                        commands: CleanCommandRunner, deadline: TimeInterval) -> CleanCommandResult? {
    let budget = min(2, deadline - ProcessInfo.processInfo.systemUptime)
    guard budget > 0 else { return nil }
    return commands("/usr/bin/git", ["-C", repository.url.path, "-c", "core.fsmonitor=false",
                            "-c", "core.hooksPath=/dev/null"] + arguments, home: repository.root, timeout: budget, limit: 262_144)
}
