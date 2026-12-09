import Darwin
import Foundation

public enum CleanPhase2Error: String, LocalizedError, Sendable {
    case unavailable, changed, busy, consentRequired, ineligible, cancelled, pending, verificationFailed

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "This action is unavailable for the current configuration."
        case .changed: return "The item changed after review. Refresh before continuing."
        case .busy: return "The item is in use or its availability could not be confirmed."
        case .consentRequired: return "Review and confirm this exact action to continue."
        case .ineligible: return "This item is outside the supported scope."
        case .cancelled: return "The action was cancelled."
        case .pending: return "The result is pending. Check the current state before trying again."
        case .verificationFailed: return "The result could not be verified. Check the activity record."
        }
    }
}

public enum CleanPhase2Mutation: Codable, Equatable, Sendable {
    case process(CleanProcessID, CleanProcessControl)
    case browser(CleanBrowserSelection)
    case preference(CleanPreferenceKey, prior: CleanPreferenceValue, next: CleanPreferenceValue)
}

public enum CleanPhase2Undo: Codable, Equatable, Sendable {
    case resume(CleanProcessID)
    case browserBackup(UUID)
    case preference(CleanPreferenceKey, prior: CleanPreferenceValue, expected: CleanPreferenceValue)
}

public struct CleanPhase2ActionResult: Equatable, Sendable {
    public let changedCount: Int
    public let undo: CleanPhase2Undo?

    public init(changedCount: Int, undo: CleanPhase2Undo? = nil) {
        self.changedCount = changedCount
        self.undo = undo
    }
}

public enum CleanPhase2JournalOutcome: Sendable {
    case succeeded(CleanPhase2ActionResult)
    case failed
    case pending
}

/// All calls occur inside the Phase 1 executor's mutation lock. Intent must reach
/// durable storage before returning, including the pre-action recovery details.
public protocol CleanPhase2Journal: Sendable {
    func reconcilePreference(_ key: CleanPreferenceKey, observed: CleanPreferenceValue) throws
    func recordIntent(_ intent: CleanPhase2Mutation, recovery: CleanPhase2Undo?) throws -> UUID
    func recordOutcome(_ outcome: CleanPhase2JournalOutcome, for action: UUID) throws
}

/// Implement with Phase 1's single executor, working off the UI actor. Gate
/// production on qualified write paths, and hold the process-wide Clean lock
/// until the synchronous operation (including its durable transitions) returns.
public protocol CleanPhase2Executor: Sendable {
    func execute(_ operation: @escaping @Sendable (any CleanPhase2Journal) throws -> CleanPhase2ActionResult)
        async throws -> CleanPhase2ActionResult
}

public extension CleanPhase2Journal {
    func reconcilePreference(_ key: CleanPreferenceKey, observed: CleanPreferenceValue) throws {}
}

extension CleanPhase2Journal {
    func perform(
        _ intent: CleanPhase2Mutation, recovery: CleanPhase2Undo? = nil,
        _ operation: () throws -> CleanPhase2ActionResult
    ) throws -> CleanPhase2ActionResult {
        let action = try recordIntent(intent, recovery: recovery)
        let result: CleanPhase2ActionResult
        do {
            result = try operation()
        } catch {
            let outcome: CleanPhase2JournalOutcome
            switch error as? CleanPhase2Error {
            case .changed, .busy, .ineligible, .consentRequired, .cancelled:
                outcome = .failed
            default:
                outcome = .pending
            }
            try recordOutcome(outcome, for: action)
            throw error
        }
        // An outcome write failure leaves the intent available for reconciliation.
        try recordOutcome(.succeeded(result), for: action)
        return result
    }
}

struct CleanPhase2FileIdentity: Equatable {
    let device: Int32
    let inode: UInt64
    let owner: UInt32
    let kind: mode_t
    let bytes: Int64
    let modifiedSeconds: Int
    let modifiedNanos: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        owner = info.st_uid
        kind = info.st_mode & mode_t(S_IFMT)
        bytes = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
    }
}

enum CleanPhase2Files {
    /// Metadata reads reject symbolic links in every component starting at /.
    /// System aliases are passed as their known physical paths by adapters.
    static func openExisting(_ url: URL, flags: Int32 = O_RDONLY) throws -> Int32 {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw CleanPhase2Error.ineligible
        }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw CleanPhase2Error.unavailable }
        let components = path.split(separator: "/")
        for (index, component) in components.enumerated() {
            guard component != ".", component != ".." else {
                close(directory)
                throw CleanPhase2Error.ineligible
            }
            let mode = index == components.count - 1 ? flags : O_RDONLY | O_DIRECTORY
            let next = openat(directory, String(component), mode | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            let failure = errno
            close(directory)
            guard next >= 0 else {
                if failure == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
                throw CleanPhase2Error.unavailable
            }
            directory = next
        }
        return directory
    }

    static func read(_ url: URL, limit: Int, privateOwner: UInt32? = nil) throws -> (Data, Date) {
        let fd = try openExisting(url)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              info.st_size >= 0 else { throw CleanPhase2Error.unavailable }
        if let privateOwner, info.st_uid != privateOwner || info.st_mode & 0o077 != 0 {
            throw CleanPhase2Error.unavailable
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        var after = stat()
        guard fstat(fd, &after) == 0, CleanPhase2FileIdentity(info) == CleanPhase2FileIdentity(after),
              data.count == info.st_size else { throw CleanPhase2Error.changed }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return (data, modified)
    }

    static func permitted(_ url: URL, home: URL, providerMetadata: Bool = false) -> Bool {
        guard url.isFileURL else { return false }
        let canonical = url.standardizedFileURL.path
        let path = canonical.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let base = home.standardizedFileURL.path.lowercased()
        let denied = [
            base + "/documents", base + "/desktop", base + "/pictures/photos library.photoslibrary",
            base + "/library/photos", base + "/library/mail", base + "/library/mobile documents",
            base + "/library/keychains", base + "/library/application support/macpulse",
            base + "/library/containers/com.apple.photos", base + "/library/containers/com.apple.mail",
            base + "/library/containers/com.apple.safari", base + "/library/safari",
            base + "/.ssh", base + "/.gnupg", base + "/library/messages", base + "/library/accounts",
            "/system", "/private/var", "/volumes/.timemachine"
        ]
        let components = path.split(separator: "/")
        guard !components.contains(where: { $0.hasSuffix(".photoslibrary") || $0 == ".git" || $0 == "mail downloads" }),
              !denied.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !path.hasPrefix(base + "/library/containers/com.apple.photos"),
              !path.hasPrefix(base + "/library/containers/com.apple.mail") else { return false }
        let cloud = base + "/library/cloudstorage"
        return (path != cloud && !path.hasPrefix(cloud + "/"))
            || (providerMetadata && path.hasPrefix(cloud + "/") && !path.contains("icloud"))
    }
}
