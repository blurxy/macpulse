import Darwin
import Foundation

public enum CleanRelease {
    // Record native Trash qualification for each enabled rule in the release report.
    static let qualifiedTrashRules: Set<CleanRuleID> = [.appLog, .huggingFace, .cacheLeaf, .browserAutomation, .largeFile, .derivedData]
    public static var liveActionsQualified: Bool { !qualifiedTrashRules.isEmpty }
    public static let serviceActionsQualified = false
    public static let advancedProcessActionsQualified = false
    public static let advancedPreferenceActionsQualified = false
    public static func canInspectHomeTrash() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        do {
            let trash = try CleanDirectory.open(home.appendingPathComponent(".Trash"), searchOnly: true)
            try trash.requirePrivate()
            guard try trash.identity().inode.device == CleanDirectory.open(home, searchOnly: true).identity().inode.device
            else { return false }
            return true
        } catch { return false }
    }

    public static let qualificationMessage = "Trash and Restore require verified access to the home Trash."
}

public struct ReviewedSelection: Sendable {
    public let scanID: UUID
    public let confirmedAt: Date
    let rows: [CleanCandidate]

    public init(snapshot: ScanSnapshot, selected: Set<UUID>, confirmedAt: Date = .now) throws {
        let rows = (snapshot.candidates + snapshot.largeFiles).filter { selected.contains($0.id) }
        guard !rows.isEmpty, rows.count == selected.count, rows.allSatisfy({ $0.selectable && $0.native == nil }),
              (0...300).contains(confirmedAt.timeIntervalSince(snapshot.scannedAt)) else { throw CleanFailure.changed }
        var paths: [URL] = []
        for row in rows {
            for object in row.objects {
                let path = object.location.url
                guard paths.allSatisfy({ !CleanBoundary.contains(path, inside: $0) &&
                    !CleanBoundary.contains($0, inside: path) }) else { throw CleanFailure.forbidden }
                paths.append(path)
            }
        }
        scanID = snapshot.id
        self.confirmedAt = confirmedAt
        self.rows = rows
    }
}

public struct CleanOperationUpdate: Sendable {
    public let processed: Int
    public let count: Int
    public let bytes: Int64
    public let current: String

    public init(processed: Int, count: Int, bytes: Int64, current: String) {
        self.processed = processed
        self.count = count
        self.bytes = bytes
        self.current = current
    }
}

public struct CleanOperation: Sendable {
    public let id: UUID
    public let moved: Int
    public let skipped: Int
    public let failed: Int
    public let bytesTrashed: Int64
    public let freeBefore: Int64?
    public let freeAtCompletion: Int64?
    public let freeAfterSettling: Int64?
    public let affectedCandidates: Set<UUID>
    public let messages: [String]

    public init(id: UUID, moved: Int, skipped: Int, failed: Int, bytesTrashed: Int64, freeBefore: Int64?,
                freeAtCompletion: Int64?, freeAfterSettling: Int64?, affectedCandidates: Set<UUID>, messages: [String]) {
        self.id = id
        self.moved = moved
        self.skipped = skipped
        self.failed = failed
        self.bytesTrashed = bytesTrashed
        self.freeBefore = freeBefore
        self.freeAtCompletion = freeAtCompletion
        self.freeAfterSettling = freeAfterSettling
        self.affectedCandidates = affectedCandidates
        self.messages = messages
    }

    public var freeChange: Int64? {
        guard let freeBefore, let after = freeAfterSettling ?? freeAtCompletion else { return nil }
        return after - freeBefore
    }
}

public struct RestoreResult: Sendable {
    public let restored: Int
    public let refused: Int
    public let messages: [String]
}

struct CleanTrash: Sendable {
    let root: URL
    let move: @Sendable (URL) throws -> URL

    static func system(home: URL) -> Self {
        .init(root: home.appendingPathComponent(".Trash", isDirectory: true)) { source in
            var result: NSURL?
            try FileManager.default.trashItem(at: source, resultingItemURL: &result)
            guard let result else { throw CleanFailure.unavailable }
            return result as URL
        }
    }
}

public actor CleanExecutor {
    enum Checkpoint: Sendable { case intent, staged, trashed, restored }
    struct Interrupted: Error {}
    private let checkpoint: (@Sendable (Checkpoint) throws -> Void)?
    let home: URL
    let store: CleanStore
    private let enabled: Bool
    private let trash: CleanTrash
    let isolated: Bool
    let fixtureValidation: (@Sendable (CleanReviewedObject) throws -> Void)?

    public init(directory: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser, isolated: Bool) {
        self.home = home
        self.isolated = isolated
        store = .init(base: directory)
        enabled = CleanRelease.liveActionsQualified && !isolated
        trash = .system(home: home)
        fixtureValidation = nil
        checkpoint = nil
    }

    init(directory: URL, home: URL, trash: CleanTrash,
         checkpoint: (@Sendable (Checkpoint) throws -> Void)? = nil,
         validation: @escaping @Sendable (CleanReviewedObject) throws -> Void) {
        self.home = home
        isolated = true
        store = .init(base: directory)
        enabled = true
        self.trash = trash
        fixtureValidation = validation
        self.checkpoint = checkpoint
    }

    nonisolated func allowsAdvanced(_ mutation: CleanPhase2Mutation) -> Bool {
        if fixtureValidation != nil { return true }
        guard !isolated else { return false }
        switch mutation {
        case .process(_, .quit): return CleanRelease.advancedProcessActionsQualified
        case .preference: return CleanRelease.advancedPreferenceActionsQualified
        case .process, .browser: return false
        }
    }

    public func move(_ selection: ReviewedSelection,
                     update: @Sendable (CleanOperationUpdate) -> Void = { _ in }) async throws -> CleanOperation {
        guard enabled else { throw CleanFailure.unsupported }
        guard (0...60).contains(Date.now.timeIntervalSince(selection.confirmedAt)) else { throw CleanFailure.changed }
        let policy = try CleanPolicy(home: home)
        let catalog = CleanCatalog(policy: policy, directory: store.base, commands: .system,
                                   environment: ProcessInfo.processInfo.environment)
        let operation = UUID()
        let freeBefore = DiskSpace.read(at: home)?.freeBytes
        let result = try store.locked { root in
            _ = try verifiedTrashRoot(device: policy.device)
            let journal = CleanJournal(root: root)
            try reconcile(journal, policy: policy)
            let entries = try journal.read()
            guard CleanJournal.active(entries).allSatisfy({ $0.kind == .trashed }) else { throw CleanFailure.incomplete }
            try journal.rotateIfNeeded(entries)
            try journal.append(.init(.consent, transaction: operation, note: selection.scanID.uuidString,
                                     authorization: "foreground_selection"))
            var moved = 0
            var skipped = 0
            var failed = 0
            var bytes: Int64 = 0
            var removed = Set<UUID>()
            var messages: [String] = []
            let total = selection.rows.reduce(0) { $0 + $1.objects.count }
            var processed = 0

            for row in selection.rows {
                if Task.isCancelled {
                    skipped += row.objects.count
                    continue
                }
                var completed: [CleanJournalEntry] = []
                do {
                    // Verify a reviewed group in full before touching any of it.
                    for object in row.objects { try verify(object, catalog: catalog) }
                    for object in row.objects {
                        try Task.checkCancellation()
                        update(.init(processed: processed, count: total, bytes: bytes, current: object.location.name))
                        let transfer = {
                            try self.verify(object, catalog: catalog)
                            return try self.move(object, row: row.id, transaction: operation, journal: journal, policy: policy)
                        }
                        if object.rule == .huggingFace, fixtureValidation == nil {
                            completed.append(try CleanHubCache.withLocks(for: object.location, create: true, action: transfer))
                        } else {
                            completed.append(try transfer())
                        }
                        processed += 1
                    }
                    moved += completed.count
                    for event in completed { bytes = CleanSize.add(bytes, event.account ?? 0) }
                    removed.insert(row.id)
                } catch let interruption as Interrupted {
                    throw interruption
                } catch {
                    failed += 1
                    skipped += max(0, row.objects.count - completed.count - 1)
                    messages.append(row.title + " · " + Self.safeMessage(error))
                    // If one member fails, recover the rest of its group. A
                    // candidate from a different review row remains independent.
                    for event in completed.reversed() {
                        do { try restore(event, journal: journal, policy: policy) }
                        catch {
                            moved += 1
                            bytes = CleanSize.add(bytes, event.account ?? 0)
                            messages.append("Part of the group is still in Trash. Open Activity for recovery.")
                        }
                    }
                    removed.insert(row.id)
                    if let current = try? journal.read(),
                       CleanJournal.active(current).contains(where: { $0.kind != .trashed }) {
                        messages.append("A recovery needs attention before other items can move.")
                        skipped += max(0, total - moved - failed - skipped)
                        break
                    }
                }
            }
            update(.init(processed: moved + failed, count: total, bytes: bytes, current: "Measuring disk space"))
            return (moved, skipped, failed, bytes, removed, messages)
        }
        let freeAtCompletion = DiskSpace.read(at: home)?.freeBytes
        try? await Task.sleep(for: .seconds(2))
        return .init(id: operation, moved: result.0, skipped: result.1, failed: result.2,
                     bytesTrashed: result.3, freeBefore: freeBefore, freeAtCompletion: freeAtCompletion,
                     freeAfterSettling: DiskSpace.read(at: home)?.freeBytes, affectedCandidates: result.4, messages: result.5)
    }

    public func restore(item: UUID? = nil, transaction: UUID? = nil) throws -> RestoreResult {
        guard enabled, (item == nil) != (transaction == nil) else { throw CleanFailure.unsupported }
        let policy = try CleanPolicy(home: home)
        return try store.locked { root in
            let journal = CleanJournal(root: root)
            try reconcile(journal, policy: policy)
            let entries = try journal.read()
            let targets = CleanJournal.active(entries).filter { entry in
                if let item { return entry.item == item }
                return entry.transaction == transaction
            }
            let request = UUID()
            try journal.append(.init(.restoreRequested, transaction: request, authorization: "foreground_restore"))
            guard !targets.isEmpty else { return .init(restored: 0, refused: 1, messages: ["No restorable item was found."]) }
            var restored = 0
            var messages: [String] = []
            for target in targets where target.kind == .trashed {
                do {
                    try restore(target, journal: journal, policy: policy)
                    restored += 1
                } catch let interruption as Interrupted {
                    throw interruption
                } catch {
                    let message = Self.safeMessage(error)
                    try journal.append(.init(.refused, transaction: request, note: message, authorization: "foreground_restore"))
                    messages.append(message)
                }
            }
            messages.append(contentsOf: targets.filter { $0.kind != .trashed }.map {
                $0.note ?? "An item needs manual recovery before it can be restored."
            })
            return .init(restored: restored, refused: targets.count - restored, messages: messages)
        }
    }

    public func recoverIfNeeded() throws {
        guard enabled else { return }
        let policy = try CleanPolicy(home: home)
        try store.locked { try reconcile(CleanJournal(root: $0), policy: policy) }
    }

    private func verify(_ object: CleanReviewedObject, catalog: CleanCatalog) throws {
        if let fixtureValidation {
            try catalog.policy.revalidate(object)
            try fixtureValidation(object)
        } else {
            guard CleanRelease.qualifiedTrashRules.contains(object.rule) else { throw CleanFailure.unsupported }
            try catalog.recheck(object)
        }
    }

    private func move(_ object: CleanReviewedObject, row: UUID, transaction: UUID, journal: CleanJournal,
                      policy: CleanPolicy) throws -> CleanJournalEntry {
        let item = UUID()
        let stage = try staging(journal.root, transaction: transaction, item: item, create: true)
        let stagePath = stagingURL(transaction: transaction, item: item).appendingPathComponent(object.location.name)
        let parent = try originalParent(object, policy: policy, exact: true)
        let trashParent = try verifiedTrashRoot(device: policy.device)
        guard try stage.identity().inode.device == policy.device,
              try parent.identity(object.location.name) == object.stamp.identity else { throw CleanFailure.changed }

        let intent = CleanJournalEntry(.intent, transaction: transaction, item: item, candidate: row, reviewed: object,
                                       stage: stagePath, account: object.stamp.size.allocated,
                                       authorization: "foreground_selection")
        try journal.append(intent)
        try checkpoint?(.intent)
        var wasStaged = false
        var attemptedTrash = false
        var returnedTrashPath = false
        do {
            try parent.renameExclusive(object.location.name, to: stage, name: object.location.name)
            wasStaged = true
            try parent.sync()
            try stage.sync()
            let staged = try policy.tree(parent: stage, name: object.location.name, original: object.location.url, rule: object.rule)
            guard staged.identity.sameContentsAfterRename(as: object.stamp.identity),
                  staged.descendants == object.stamp.descendants else { throw CleanFailure.changed }
            try journal.append(intent.transition(.staged))
            try checkpoint?(.staged)
            guard try stage.identity(object.location.name) == staged.identity,
                  try verifiedTrashRoot(device: policy.device).identity().sameObject(as: trashParent.identity())
            else { throw CleanFailure.changed }
            attemptedTrash = true
            let destination = try trash.move(stagePath)
            returnedTrashPath = true
            let receipt = intent.transition(.pending, trash: destination, note: "The Trash move needs verification.")
            try journal.append(receipt)
            try checkpoint?(.trashed)
            let checkedTrash = try verifyTrash(destination, object: object, policy: policy)
            guard try checkedTrash.identity().sameObject(as: trashParent.identity()) else { throw CleanFailure.changed }
            try checkedTrash.sync()
            try stage.sync()
            let completed = receipt.transition(.trashed)
            try journal.append(completed)
            return completed
        } catch let interruption as Interrupted {
            throw interruption
        } catch {
            // Once Foundation returns a path, recovery uses the recorded receipt.
            if returnedTrashPath { throw error }
            if !wasStaged {
                try? journal.append(intent.transition(.refused, note: Self.safeMessage(error)))
            } else if !attemptedTrash || (try? stage.has(object.location.name)) == true {
                do {
                    let current = try stage.identity(object.location.name)
                    guard current.sameObject(as: object.stamp.identity) else { throw CleanFailure.changed }
                    let checked = try originalParent(object, policy: policy)
                    try stage.renameExclusive(object.location.name, to: checked, name: object.location.name)
                    try checked.sync()
                    try stage.sync()
                    try journal.append(intent.transition(.recovered, note: Self.safeMessage(error)))
                } catch {
                    try? journal.append(intent.transition(.pending, note: "The staged item needs recovery."))
                }
            } else {
                try? journal.append(intent.transition(.pending, note: CleanJournal.findInTrashGuidance))
            }
            throw error
        }
    }

    private func restore(_ event: CleanJournalEntry, journal: CleanJournal, policy: CleanPolicy) throws {
        guard let object = event.reviewed, let url = event.trash,
              object.rule.accepts(object.location, home: home) else { throw CleanFailure.forbidden }
        let source = try verifyTrash(url, object: object, policy: policy)
        let destination = try originalParent(object, policy: policy)
        guard !(try destination.has(object.location.name)) else { throw CleanFailure.occupied }

        try journal.append(event.transition(.trashed, note: "Restore intent recorded."))
        try source.renameExclusive(url.lastPathComponent, to: destination, name: object.location.name)
        try destination.sync()
        try source.sync()
        guard try destination.identity(object.location.name).sameContentsAfterRename(as: object.stamp.identity) else {
            throw CleanFailure.changed
        }
        try checkpoint?(.restored)
        try journal.append(event.transition(.restored))
    }

    func reconcile(_ journal: CleanJournal, policy: CleanPolicy) throws {
        for event in CleanJournal.active(try journal.read()) {
            guard let item = event.item, let object = event.reviewed,
                  object.rule.accepts(object.location, home: home) else { throw CleanFailure.incomplete }
            let parent = try? originalParent(object, policy: policy)
            if let parent, let info = try? parent.identity(object.location.name), info.sameObject(as: object.stamp.identity) {
                if event.kind != .trashed || (event.trash.flatMap { try? verifyTrash($0, object: object, policy: policy) }) == nil {
                    try journal.append(event.transition(.recovered))
                }
                continue
            }
            if event.kind == .trashed { continue }
            if let stage = try? staging(journal.root, transaction: event.transaction, item: item, create: false),
               let info = try? stage.identity(object.location.name), info.sameObject(as: object.stamp.identity) {
                guard let parent else { continue }
                do {
                    try stage.renameExclusive(object.location.name, to: parent, name: object.location.name)
                    try parent.sync()
                    try stage.sync()
                    try journal.append(event.transition(.recovered))
                } catch CleanFailure.occupied {
                    // Preserve the staged file and its last record for manual recovery.
                }
                continue
            }
            if let destination = event.trash {
                if let source = try? verifyTrash(destination, object: object, policy: policy) {
                    try source.sync()
                    try journal.append(event.transition(.trashed))
                }
            } else if event.note != CleanJournal.findInTrashGuidance {
                try journal.append(event.transition(.pending, note: CleanJournal.findInTrashGuidance))
            }
        }
    }

    private func originalParent(_ object: CleanReviewedObject, policy: CleanPolicy, exact: Bool = false) throws -> CleanDirectory {
        guard object.rule.accepts(object.location, home: home) else { throw CleanFailure.forbidden }
        let parent = try object.location.parent(device: policy.device, exact: exact) { folder in
            let info = try folder.identity()
            guard !info.isImmutable, !info.isDataless, !(try CleanBoundary.gitMetadata(in: folder))
            else { throw CleanFailure.forbidden }
        }
        let info = try parent.identity()
        guard info.sameObject(as: object.parent), info.uid == getuid(), info.mode & 0o022 == 0 else { throw CleanFailure.changed }
        return parent
    }

    private func staging(_ root: CleanDirectory, transaction: UUID, item: UUID, create: Bool) throws -> CleanDirectory {
        if create {
            let stages = try root.makeDirectory("staging", allowExisting: true)
            let run = try stages.makeDirectory(transaction.uuidString, allowExisting: true)
            let itemDirectory = try run.makeDirectory(item.uuidString)
            try run.sync()
            try stages.sync()
            try root.sync()
            return itemDirectory
        }
        let stages = try root.directory("staging")
        let run = try stages.directory(transaction.uuidString)
        let itemDirectory = try run.directory(item.uuidString)
        for directory in [stages, run, itemDirectory] { try directory.requirePrivate() }
        return itemDirectory
    }

    private func stagingURL(transaction: UUID, item: UUID) -> URL {
        store.url.appendingPathComponent("staging").appendingPathComponent(transaction.uuidString)
            .appendingPathComponent(item.uuidString)
    }

    func verifiedTrashRoot(device: Int32) throws -> CleanDirectory {
        let parent = try CleanDirectory.open(trash.root, searchOnly: true)
        try parent.requirePrivate()
        guard try parent.identity().inode.device == device else { throw CleanFailure.wrongVolume }
        return parent
    }

    @discardableResult
    private func verifyTrash(_ url: URL, object: CleanReviewedObject, policy: CleanPolicy) throws -> CleanDirectory {
        guard url.isFileURL, url.deletingLastPathComponent().path.utf8.elementsEqual(trash.root.path.utf8)
        else { throw CleanFailure.forbidden }
        let parent = try verifiedTrashRoot(device: policy.device)
        guard try parent.identity(url.lastPathComponent).sameContentsAfterRename(as: object.stamp.identity)
        else { throw CleanFailure.changed }
        return parent
    }

    private static func safeMessage(_ error: Error) -> String {
        if let clean = error as? CleanFailure { return clean.localizedDescription }
        if error is CancellationError { return "Stopped before the next item." }
        return "macOS could not verify the operation."
    }
}
