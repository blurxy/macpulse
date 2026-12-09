import Foundation

public struct CleanUpdateSource: Equatable, Sendable {
    public let url: URL
    public let installedBuild: String
    public let channel: String?

    /// Approval must be based on vendor provenance established outside the feed.
    public init?(approvedHTTPS url: URL, installedBuild: String, channel: String? = nil) {
        guard Self.origin(url) != nil, url.fragment == nil, url.query == nil,
              Self.versionParts(installedBuild) != nil else { return nil }
        self.url = url
        self.installedBuild = installedBuild
        self.channel = channel
    }

    static func origin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return host + ":" + String(url.port ?? 443)
    }

    static func versionParts(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...8).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(part)
        }
        return numbers.count == parts.count ? numbers : nil
    }
}

public struct CleanUpdateResult: Equatable, Sendable {
    public let installedBuild: String
    public let offeredBuild: String
    public let source: URL
    public var hasUpdate: Bool {
        let old = CleanUpdateSource.versionParts(installedBuild) ?? []
        let new = CleanUpdateSource.versionParts(offeredBuild) ?? []
        for index in 0..<max(old.count, new.count) {
            let a = index < old.count ? old[index] : 0
            let b = index < new.count ? new[index] : 0
            if a != b { return b > a }
        }
        return false
    }
}

public enum CleanUpdateInventory {
    public static let appStoreUpdates = URL(string: "macappstore://showUpdatesPage")!

    public static func sparkle(source: CleanUpdateSource, confirmed: Bool) async throws -> CleanUpdateResult? {
        guard confirmed else { throw CleanPhase2Error.consentRequired }
        let origin = CleanUpdateSource.origin(source.url)
        let delegate = FeedOrigin(origin: origin)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 9
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: source.url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let finalURL = response.url, CleanUpdateSource.origin(finalURL) == origin,
              response.expectedContentLength <= 1_000_000 else { throw CleanPhase2Error.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_000_000 else { throw CleanPhase2Error.unavailable }
            data.append(byte)
        }
        return try parse(data, finalURL: finalURL, source: source)
    }

    public static func parse(_ data: Data, finalURL: URL, source: CleanUpdateSource) throws -> CleanUpdateResult? {
        guard data.count <= 1_000_000, CleanUpdateSource.origin(source.url) == CleanUpdateSource.origin(finalURL),
              let xml = String(data: data, encoding: .utf8),
              !xml.localizedCaseInsensitiveContains("<!DOCTYPE") else { throw CleanPhase2Error.ineligible }
        let delegate = SparkleFeed()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { throw CleanPhase2Error.unavailable }

        var latest: CleanUpdateResult?
        for item in delegate.items where item.channel == source.channel {
            guard let build = item.build, CleanUpdateSource.versionParts(build) != nil,
                  item.minimum.map({ CleanUpdateSource.versionParts($0) != nil }) ?? true else { continue }
            let system = ProcessInfo.processInfo.operatingSystemVersion
            let version = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
            if let min = item.minimum, CleanUpdateResult(installedBuild: version, offeredBuild: min, source: finalURL).hasUpdate {
                continue
            }
            if let max = item.maximum {
                guard CleanUpdateSource.versionParts(max) != nil,
                      !CleanUpdateResult(installedBuild: max, offeredBuild: version, source: finalURL).hasUpdate else { continue }
            }
            if latest.map({ CleanUpdateResult(installedBuild: $0.offeredBuild, offeredBuild: build, source: finalURL).hasUpdate }) ?? true {
                latest = .init(installedBuild: source.installedBuild, offeredBuild: build, source: finalURL)
            }
        }
        return latest
    }
}

private final class FeedOrigin: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let origin: String?
    init(origin: String?) { self.origin = origin }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.flatMap(CleanUpdateSource.origin) == origin ? request : nil)
    }
}

private final class SparkleFeed: NSObject, XMLParserDelegate {
    struct Item {
        var build: String?
        var channel: String?
        var minimum: String?
        var maximum: String?
    }
    private let namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    var items: [Item] = []
    var current: Item?
    var field: String?
    var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if elementName == "item", namespaceURI?.isEmpty != false { current = Item() }
        guard current != nil else { return }
        if elementName == "enclosure", let attributes = attributeDict["sparkle:version"] {
            current?.build = attributes
        }
        if namespaceURI == namespace {
            field = elementName
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if field != nil, text.count < 160 { text += string.prefix(160 - text.count) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "item", let item = current {
            items.append(item)
            current = nil
        }
        guard namespaceURI == namespace, field == elementName else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "version": current?.build = value
        case "channel": current?.channel = value
        case "minimumSystemVersion": current?.minimum = value
        case "maximumSystemVersion": current?.maximum = value
        default: break
        }
        field = nil
    }
}
