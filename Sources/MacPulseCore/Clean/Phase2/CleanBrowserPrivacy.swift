import Darwin
import Foundation

public enum CleanBrowser: String, CaseIterable, Codable, Identifiable, Sendable {
    case chrome, firefox, safari
    public var id: Self { self }
    public var title: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .firefox: return "Firefox"
        case .safari: return "Safari"
        }
    }
}

public enum CleanBrowserData: String, Codable, Sendable { case cache, history }

public struct CleanBrowserSelection: Codable, Equatable, Sendable {
    public let browser: CleanBrowser
    public let profileID: UUID
    public let data: CleanBrowserData
    public let previewID: UUID

    public init(browser: CleanBrowser, profileID: UUID, data: CleanBrowserData, previewID: UUID) {
        self.browser = browser
        self.profileID = profileID
        self.data = data
        self.previewID = previewID
    }
}

public struct CleanBrowserConsent: Sendable {
    public let selection: CleanBrowserSelection
    public let session: UUID

    public init(confirmed selection: CleanBrowserSelection, session: UUID) {
        self.selection = selection
        self.session = session
    }
}

public enum CleanBrowserState: Equatable, Sendable { case closed, running, unknown }

public struct CleanBrowserPreview: Identifiable, Sendable {
    public var id: CleanBrowser { browser }
    public let browser: CleanBrowser
    public let cacheBytes: Int64?
    public let profileCount: Int
    public let historyBytes: Int64?
    public let partial: Bool

    public init(browser: CleanBrowser, cacheBytes: Int64?, profileCount: Int, historyBytes: Int64?, partial: Bool) {
        self.browser = browser
        self.cacheBytes = cacheBytes
        self.profileCount = profileCount
        self.historyBytes = historyBytes
        self.partial = partial
    }
}

/// A version-qualified adapter must pin the exact selected profile, hold a real
/// browser exclusion lock, and prove the preview identity, policy and sync state.
public protocol CleanBrowserBackend: Sendable {
    func state(of browser: CleanBrowser) -> CleanBrowserState
    func acquireVerifiedOfflineAccess(_ selection: CleanBrowserSelection) throws -> any CleanBrowserOfflineAccess
}

public protocol CleanBrowserOfflineAccess {
    func checkSelectionAndPolicy() throws
    /// Register an opaque reference to the private recovery copy before modifying
    /// history. The journal/executor own private staging, Trash and recovery.
    func prepareRecovery(using journal: any CleanPhase2Journal) throws -> CleanPhase2Undo?
    func applyAndVerify(using journal: any CleanPhase2Journal) throws -> Int
    func close()
}

public struct CleanBrowserPrivacy: Sendable {
    private let backend: any CleanBrowserBackend
    private let executor: any CleanPhase2Executor
    private let session: UUID

    public init(backend: any CleanBrowserBackend, executor: any CleanPhase2Executor, session: UUID) {
        self.backend = backend
        self.executor = executor
        self.session = session
    }

    public func clean(_ selection: CleanBrowserSelection, consent: CleanBrowserConsent?) async throws
        -> CleanPhase2ActionResult {
        guard consent?.selection == selection, consent?.session == session else {
            throw CleanPhase2Error.consentRequired
        }
        guard selection.browser != .safari || selection.data == .cache else { throw CleanPhase2Error.ineligible }
        try Task.checkCancellation()
        return try await executor.execute { journal in
            guard backend.state(of: selection.browser) == .closed else { throw CleanPhase2Error.busy }
            let access = try backend.acquireVerifiedOfflineAccess(selection)
            defer { access.close() }
            try access.checkSelectionAndPolicy()
            let recovery = try access.prepareRecovery(using: journal)
            if selection.data == .history {
                guard case .browserBackup? = recovery else { throw CleanPhase2Error.unavailable }
            }
            return try journal.perform(.browser(selection), recovery: recovery) {
                guard backend.state(of: selection.browser) == .closed else { throw CleanPhase2Error.busy }
                try access.checkSelectionAndPolicy()
                let changed = try access.applyAndVerify(using: journal)
                return CleanPhase2ActionResult(changedCount: changed, undo: recovery)
            }
        }
    }
}

/// Metadata-only production inventory, until a browser/version has an independently
/// qualified offline lock. History is measured without reading database contents.
public struct CleanLocalBrowserInventory: Sendable {
    public init() {}

    public func review(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [CleanBrowserPreview] {
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        let firefox = home.appendingPathComponent("Library/Application Support/Firefox")
        return [
            preview(.chrome, root: chrome, config: chrome.appendingPathComponent("Local State"),
                    history: "History", cache: home.appendingPathComponent("Library/Caches/Google/Chrome")),
            preview(.firefox, root: firefox, config: firefox.appendingPathComponent("profiles.ini"),
                    history: "places.sqlite", cache: home.appendingPathComponent("Library/Caches/Firefox")),
            .init(browser: .safari, cacheBytes: nil, profileCount: 0, historyBytes: nil, partial: true)
        ]
    }

    private func preview(_ browser: CleanBrowser, root: URL, config: URL, history: String, cache: URL)
        -> CleanBrowserPreview {
        guard let (data, _) = try? CleanPhase2Files.read(config, limit: 2_000_000) else {
            return .init(browser: browser, cacheBytes: nil, profileCount: 0, historyBytes: nil, partial: true)
        }
        let profiles: [String]
        switch browser {
        case .chrome:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let profile = json?["profile"] as? [String: Any]
            let catalog = profile?["info_cache"] as? [String: Any]
            profiles = (catalog?.keys.sorted() ?? []).filter {
                $0 == "Default" || $0.range(of: #"^Profile [0-9]{1,6}$"#, options: .regularExpression) != nil
            }
        case .firefox:
            profiles = Self.firefoxProfilePaths(data)
        case .safari:
            profiles = []
        }
        var historySizes: [Int64] = []
        var cacheSizes: [Int64] = []
        var partial = profiles.count > 32 || profiles.isEmpty
        for profile in profiles.prefix(32) {
            if Task.isCancelled { partial = true; break }
            if let info = metadata(root.appendingPathComponent(profile).appendingPathComponent(history)),
               info.st_mode & S_IFMT == S_IFREG { historySizes.append(info.st_size) }
            else { partial = true }
            for leaf in browser == .chrome ? ["Cache", "Code Cache"] : ["cache2"] {
                let url = cache.appendingPathComponent(profile).appendingPathComponent(leaf)
                if let size = CleanScopedStorage.allocatedBytes(url, entryLimit: 1_500) { cacheSizes.append(size) }
                else { partial = true }
            }
        }
        return .init(browser: browser, cacheBytes: cacheSizes.isEmpty ? nil : cacheSizes.reduce(0, +),
                     profileCount: min(profiles.count, 32), historyBytes: historySizes.isEmpty ? nil : historySizes.reduce(0, +),
                     partial: partial)
    }

    static func firefoxProfilePaths(_ data: Data) -> [String] {
        guard let ini = String(data: data, encoding: .utf8) else { return [] }
        return Array(Set(ini.components(separatedBy: "\n[").compactMap { section -> String? in
            let lines = section.split(whereSeparator: \.isNewline)
            guard lines.first?.trimmingCharacters(in: CharacterSet(charactersIn: "[")).hasPrefix("Profile") == true,
                  lines.contains("IsRelative=1"),
                  let entry = lines.first(where: { $0.hasPrefix("Path=") }) else { return nil }
            let path = String(entry.dropFirst(5))
            guard path.range(of: #"^Profiles/[a-zA-Z0-9][a-zA-Z0-9._-]{0,119}$"#, options: .regularExpression) != nil
                else { return nil }
            return path
        })).sorted()
    }

    private func metadata(_ url: URL) -> stat? {
        guard let fd = try? CleanPhase2Files.openExisting(url) else { return nil }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 ? info : nil
    }
}
