import CoreFoundation
import Foundation

public enum CleanPreferenceKey: String, CaseIterable, Codable, Identifiable, Sendable {
    case finderHiddenFiles = "finder_hidden_files"
    case dockAutohide = "dock_autohide"

    public var id: Self { self }
    public var title: String {
        switch self {
        case .finderHiddenFiles: return "Show hidden files in Finder"
        case .dockAutohide: return "Automatically hide the Dock"
        }
    }

    var address: (domain: CFString, key: CFString) {
        switch self {
        case .finderHiddenFiles: return ("com.apple.finder" as CFString, "AppleShowAllFiles" as CFString)
        case .dockAutohide: return ("com.apple.dock" as CFString, "autohide" as CFString)
        }
    }
}

public enum CleanPreferenceValue: String, Codable, Sendable {
    case absent, off, on
}

public protocol CleanPreferenceStore: Sendable {
    func value(for key: CleanPreferenceKey) throws -> CleanPreferenceValue
    func set(_ value: CleanPreferenceValue, for key: CleanPreferenceKey) throws
}

public struct CleanCFPreferences: CleanPreferenceStore {
    private let qualifiedMajorVersions: Set<Int>

    public init(qualifiedMajorVersions: Set<Int> = []) {
        self.qualifiedMajorVersions = qualifiedMajorVersions
    }

    public func value(for key: CleanPreferenceKey) throws -> CleanPreferenceValue {
        let address = key.address
        guard !CFPreferencesAppValueIsForced(address.key, address.domain) else {
            throw CleanPhase2Error.ineligible
        }
        let stored = CFPreferencesCopyValue(address.key, address.domain,
                                             kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard let stored else { return .absent }
        guard CFGetTypeID(stored) == CFBooleanGetTypeID(), let boolean = stored as? Bool else {
            throw CleanPhase2Error.unavailable
        }
        return boolean ? .on : .off
    }

    public func set(_ value: CleanPreferenceValue, for key: CleanPreferenceKey) throws {
        guard qualifiedMajorVersions.contains(ProcessInfo.processInfo.operatingSystemVersion.majorVersion) else {
            throw CleanPhase2Error.unavailable
        }
        let address = key.address
        guard !CFPreferencesAppValueIsForced(address.key, address.domain) else {
            throw CleanPhase2Error.ineligible
        }
        let encoded: CFBoolean?
        switch value {
        case .absent: encoded = nil
        case .off: encoded = kCFBooleanFalse
        case .on: encoded = kCFBooleanTrue
        }
        CFPreferencesSetValue(address.key, encoded, address.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(address.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw CleanPhase2Error.pending
        }
    }
}

public struct CleanPreferences: Sendable {
    private let store: any CleanPreferenceStore
    private let executor: any CleanPhase2Executor

    public init(store: any CleanPreferenceStore, executor: any CleanPhase2Executor) {
        self.store = store
        self.executor = executor
    }

    public func apply(
        _ key: CleanPreferenceKey, expected: CleanPreferenceValue, enabled: Bool
    ) async throws -> CleanPhase2ActionResult {
        try await change(key, expected: expected, next: enabled ? .on : .off)
    }

    public func restore(_ undo: CleanPhase2Undo) async throws -> CleanPhase2ActionResult {
        guard case let .preference(key, prior, expected) = undo else { throw CleanPhase2Error.ineligible }
        return try await change(key, expected: expected, next: prior, restoring: true)
    }

    private func change(
        _ key: CleanPreferenceKey, expected: CleanPreferenceValue, next: CleanPreferenceValue, restoring: Bool = false
    ) async throws -> CleanPhase2ActionResult {
        try Task.checkCancellation()
        return try await executor.execute { journal in
            let observed = try store.value(for: key)
            try journal.reconcilePreference(key, observed: observed)
            guard observed == expected else { throw CleanPhase2Error.changed }
            guard expected != next else { return CleanPhase2ActionResult(changedCount: 0) }
            let undo = CleanPhase2Undo.preference(key, prior: expected, expected: next)
            return try journal.perform(.preference(key, prior: expected, next: next), recovery: undo) {
                guard try store.value(for: key) == expected else { throw CleanPhase2Error.changed }
                try store.set(next, for: key)
                guard try store.value(for: key) == next else { throw CleanPhase2Error.verificationFailed }
                return CleanPhase2ActionResult(changedCount: 1, undo: restoring ? nil : undo)
            }
        }
    }
}
