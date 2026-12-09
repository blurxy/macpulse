import Darwin
import Foundation

struct CleanStore: Sendable {
    let base: URL

    var url: URL { base.appendingPathComponent("Clean", isDirectory: true) }

    func open(create: Bool) throws -> CleanDirectory {
        let baseDirectory = try CleanDirectory.open(base)
        let identity = try baseDirectory.identity()
        guard identity.uid == getuid(), identity.mode & 0o022 == 0 else { throw CleanFailure.notOwned }
        let clean = create ? try baseDirectory.makeDirectory("Clean", allowExisting: true) : try baseDirectory.directory("Clean")
        try clean.requirePrivate()
        return clean
    }

    func locked<T>(_ action: (CleanDirectory) throws -> T) throws -> T {
        let root = try open(create: true)
        let fd = try root.file("clean.lock", flags: O_RDWR | O_CREAT)
        defer { close(fd) }
        let info = try CleanDirectory.identity(fd)
        guard info.uid == getuid(), info.links == 1, info.mode & 0o077 == 0 else { throw CleanFailure.notOwned }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CleanFailure.locked }
        return try action(root)
    }

    static func atomic(_ data: Data, name: String, in root: CleanDirectory, limit: Int) throws {
        guard data.count <= limit else { throw CleanFailure.incomplete }
        if try root.has(name) {
            let identity = try root.identity(name)
            guard identity.isFile, identity.links == 1, identity.uid == getuid(), identity.mode & 0o077 == 0
            else { throw CleanFailure.notOwned }
        }
        let temporary = ".clean-" + UUID().uuidString
        let descriptor = try root.file(temporary, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer {
            close(descriptor)
            _ = unlinkat(root.fd, temporary, 0)
        }
        try CleanDirectory.write(data, to: descriptor)
        guard fsync(descriptor) == 0 else { throw CleanFailure.io(errno) }
        guard renameat(root.fd, temporary, root.fd, name) == 0 else { throw CleanFailure.io(errno) }
        try root.sync()
    }
}

public enum CleanActionKind: String, Codable, Sendable {
    case scanRequested, scanFinished, scanCancelled, scanFailed
    case consent, restoreRequested, launchControl, handoff, maintenance
    case intent, staged, trashed, recovered, restored, refused, pending, purged
    case advancedIntent, advancedSucceeded, advancedFailed, advancedPending
}

struct CleanJournalEntry: Codable, Sendable {
    let version: Int
    let timestamp: Date
    let kind: CleanActionKind
    let transaction: UUID
    let item: UUID?
    let candidate: UUID?
    let reviewed: CleanReviewedObject?
    let stage: URL?
    let trash: URL?
    let note: String?
    let account: Int64?
    let authorization: String?
    let advancedMutation: CleanPhase2Mutation?
    let advancedUndo: CleanPhase2Undo?
    let advancedCount: Int?

    init(_ kind: CleanActionKind, transaction: UUID, item: UUID? = nil, candidate: UUID? = nil,
         reviewed: CleanReviewedObject? = nil, stage: URL? = nil, trash: URL? = nil, note: String? = nil,
         account: Int64? = nil, authorization: String? = nil, timestamp: Date = .now,
         advancedMutation: CleanPhase2Mutation? = nil, advancedUndo: CleanPhase2Undo? = nil,
         advancedCount: Int? = nil) {
        version = 1
        self.timestamp = timestamp
        self.kind = kind
        self.transaction = transaction
        self.item = item
        self.candidate = candidate
        self.reviewed = reviewed
        self.stage = stage
        self.trash = trash
        self.note = note
        self.account = account
        self.authorization = authorization
        self.advancedMutation = advancedMutation
        self.advancedUndo = advancedUndo
        self.advancedCount = advancedCount
    }

    func transition(_ kind: CleanActionKind, trash: URL? = nil, note: String? = nil) -> Self {
        .init(kind, transaction: transaction, item: item, candidate: candidate, reviewed: reviewed,
              stage: stage, trash: trash ?? self.trash, note: note, account: account, authorization: authorization)
    }
}

struct CleanJournal: Sendable {
    static let findInTrashGuidance = "Find it in Trash (Put Back)."
    static let rotationBytes = 8 * 1_048_576
    static let overflowLimit = 16 * 1_048_576
    private let name = "journal.jsonl"
    let root: CleanDirectory

    func read() throws -> [CleanJournalEntry] {
        do {
            let data = try root.smallFile(name, limit: Self.overflowLimit, privateFile: true)
            guard data.isEmpty || data.last == 0x0a else { throw CleanFailure.incomplete }
            let decoder = JSONDecoder()
            return try data.split(separator: 0x0a).map { line in
                let entry = try decoder.decode(CleanJournalEntry.self, from: Data(line))
                guard entry.version == 1, line.count <= 65_536 else { throw CleanFailure.unsupported }
                return entry
            }
        } catch CleanFailure.io(ENOENT) { return [] }
    }

    func append(_ entry: CleanJournalEntry) throws {
        let fd = try root.file(name, flags: O_WRONLY | O_CREAT | O_APPEND)
        defer { close(fd) }
        let info = try CleanDirectory.identity(fd)
        guard info.uid == getuid(), info.links == 1, info.mode & 0o077 == 0 else { throw CleanFailure.notOwned }
        var line = try JSONEncoder().encode(entry)
        line.append(0x0a)
        guard line.count <= 65_536, info.bytes + Int64(line.count) <= Self.overflowLimit
        else { throw CleanFailure.incomplete }
        try CleanDirectory.write(line, to: fd)
        guard fsync(fd) == 0 else { throw CleanFailure.io(errno) }
        try root.sync()
    }

    func rotateIfNeeded(_ entries: [CleanJournalEntry]) throws {
        guard let info = try? root.identity(name) else { return }
        let cutoff = Date.now.addingTimeInterval(-90 * 86_400)
        guard info.bytes >= Self.rotationBytes || entries.first.map({ $0.timestamp < cutoff }) == true else { return }
        let outstanding = Set(Self.active(entries).compactMap(\.item))
        let advanced = Self.latestAdvanced(entries)
        let advancedOutstanding = Set((advanced.filter {
            $0.kind == .advancedIntent || $0.kind == .advancedPending
        } + Self.reversibleAdvanced(advanced)).map(\.transaction))
        let retained = entries.filter {
            $0.timestamp >= cutoff || $0.item.map(outstanding.contains) == true ||
                advancedOutstanding.contains($0.transaction)
        }
        let encoder = JSONEncoder()
        var data = Data()
        for entry in retained {
            data.append(try encoder.encode(entry))
            data.append(0x0a)
        }
        // Keep the existing durable log if all recent or outstanding entries
        // still exceed the rotation size. The hard limit stops new mutations.
        if data.count < info.bytes {
            try CleanStore.atomic(data, name: name, in: root, limit: Self.overflowLimit)
        }
    }

    static func latestAdvanced(_ entries: [CleanJournalEntry]) -> [CleanJournalEntry] {
        var seen = Set<UUID>()
        return entries.reversed().filter { entry in
            entry.advancedMutation != nil && seen.insert(entry.transaction).inserted
        }
    }

    static func reversibleAdvanced(_ newestFirst: [CleanJournalEntry]) -> [CleanJournalEntry] {
        var seen = Set<CleanPreferenceKey>()
        return newestFirst.filter { entry in
            guard entry.kind == .advancedSucceeded else { return false }
            if case .preference(let key, _, _) = entry.advancedMutation, !seen.insert(key).inserted { return false }
            return entry.advancedUndo != nil
        }
    }

    static func active(_ entries: [CleanJournalEntry]) -> [CleanJournalEntry] {
        var last: [UUID: CleanJournalEntry] = [:]
        for entry in entries {
            if let item = entry.item { last[item] = entry }
        }
        return last.values.filter { [.intent, .staged, .trashed, .pending].contains($0.kind) }
            .sorted { $0.timestamp > $1.timestamp }
    }
}

public struct CleanActivity: Identifiable, Sendable {
    public let id: UUID
    public let transaction: UUID
    public let name: String
    public let date: Date
    public let bytes: Int64
    public let canRestore: Bool
    public let detail: String
}

public struct CleanRecords: Sendable {
    private let store: CleanStore

    public init(directory: URL) { store = .init(base: directory) }

    public func log(_ kind: CleanActionKind, operation: UUID, detail: String? = nil) throws {
        try store.locked { root in
            let journal = CleanJournal(root: root)
            try journal.rotateIfNeeded(journal.read())
            try journal.append(.init(kind, transaction: operation, note: detail))
        }
    }

    public func activity() throws -> [CleanActivity] {
        let root: CleanDirectory
        do { root = try store.open(create: false) }
        catch CleanFailure.io(ENOENT) { return [] }
        let records = try CleanJournal(root: root).read()
        let active = CleanJournal.active(records).compactMap { entry -> CleanActivity? in
            guard let item = entry.item, let object = entry.reviewed else { return nil }
            return .init(id: item, transaction: entry.transaction, name: object.location.name, date: entry.timestamp,
                         bytes: entry.account ?? 0, canRestore: entry.kind == .trashed,
                         detail: entry.kind == .trashed ? "Moved to Trash" : entry.note ?? "Recovery needs attention")
        }
        return active + records.reversed().filter { $0.item == nil }.prefix(40).map { event in
            let name: String
            switch event.kind {
            case .scanRequested: name = "Scan requested"
            case .scanFinished: name = "Scan finished"
            case .scanCancelled: name = "Scan cancelled"
            case .scanFailed: name = "Scan failed"
            case .consent: name = "Selection confirmed"
            case .restoreRequested: name = "Restore requested"
            case .launchControl: name = "Background service"
            case .handoff: name = "Opened external control"
            case .maintenance: name = "Maintenance"
            case .advancedIntent: name = "Advanced action confirmed"
            case .advancedSucceeded: name = "Advanced action verified"
            case .advancedFailed: name = "Advanced action refused"
            case .advancedPending: name = "Advanced action needs attention"
            default: name = "Clean activity"
            }
            return .init(id: UUID(), transaction: event.transaction, name: name, date: event.timestamp,
                         bytes: 0, canRestore: false, detail: event.note ?? "")
        }
    }
}
