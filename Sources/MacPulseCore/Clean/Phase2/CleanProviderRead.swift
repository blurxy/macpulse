import Foundation

public struct CleanProviderMetadata: Sendable, Equatable {
    public enum LocalAvailability: String, Sendable { case local, offline, unknown }

    public let availability: LocalAvailability
    public let logicalBytes: Int?
    public let canHandOffToProvider: Bool
}

public enum CleanProviderRead {
    /// Read only an explicitly selected third-party item. A provider-owned
    /// picker verifies provenance before this metadata request.
    public static func metadata(for selected: URL, providerConfirmed: Bool,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> CleanProviderMetadata {
        let cloud = home.appendingPathComponent("Library/CloudStorage").standardizedFileURL.path + "/"
        let item = selected.standardizedFileURL
        guard providerConfirmed, item.path.hasPrefix(cloud),
              CleanPhase2Files.permitted(item, home: home, providerMetadata: true) else {
            throw CleanPhase2Error.ineligible
        }
        // Foundation resource metadata; do not enumerate or open file contents.
        let values = try item.resourceValues(forKeys: [
            .isSymbolicLinkKey, .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ])
        guard values.isSymbolicLink == false, values.isUbiquitousItem != true else {
            throw CleanPhase2Error.ineligible
        }
        let availability: CleanProviderMetadata.LocalAvailability
        switch values.ubiquitousItemDownloadingStatus {
        case .notDownloaded?: availability = .offline
        case .current?, .downloaded?: availability = .local
        default: availability = .unknown
        }
        return CleanProviderMetadata(availability: availability, logicalBytes: values.fileSize,
                                     canHandOffToProvider: true)
    }
}
