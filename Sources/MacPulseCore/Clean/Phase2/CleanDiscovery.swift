import Darwin
import Foundation

public struct CleanDiscoveryCounts: Sendable {
    public let installerReceipts: Int?
    public let brewInstallations: Int?
    public let systemExtensions: Int?
    public let selectedDownloads: Int?
}

public struct CleanBundleResources: Sendable {
    public let architectureSliceBytes: [UInt64]
    public let localizations: Int
}

public struct CleanDiscovery: Sendable {
    private let runner: any CleanDiagnosticRunner

    public init(runner: any CleanDiagnosticRunner = CleanLocalDiagnosticRunner()) { self.runner = runner }

    public func packages() -> CleanDiscoveryCounts {
        let receipts = runner.run(.packages, timeout: 4, maxBytes: 524_288)
        let brew = runner.run(.brewInventory, timeout: 6, maxBytes: 131_072)
        let extensions = runner.run(.extensions, timeout: 3, maxBytes: 65_536)
        return .init(installerReceipts: lineCount(receipts), brewInstallations: lineCount(brew),
                     systemExtensions: extensionCount(extensions), selectedDownloads: nil)
    }

    public func downloads(_ selected: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser)
        throws -> [CleanStorageEntry] {
        let downloads = home.appendingPathComponent("Downloads").standardizedFileURL
        guard selected.standardizedFileURL.path == downloads.path else { throw CleanPhase2Error.ineligible }
        return try CleanScopedStorage.scan(downloads, home: home).entries
            .filter { $0.url.deletingLastPathComponent().path == downloads.path }
            .sorted { ($0.logicalBytes, $0.modified) > ($1.logicalBytes, $1.modified) }
    }

    public func resources(for app: URL) throws -> CleanBundleResources {
        guard CleanLocalSecurityInventory.approvedApp(app), let bundle = Bundle(url: app),
              let executable = bundle.executableURL,
              executable.deletingLastPathComponent().path == app.appendingPathComponent("Contents/MacOS").path else {
            throw CleanPhase2Error.ineligible
        }
        let fd = try CleanPhase2Files.openExisting(executable)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 4096) ?? Data()
        let slices = Self.sliceSizes(header)
        let resources = app.appendingPathComponent("Contents/Resources")
        let localizations: Int
        if let fd = try? CleanPhase2Files.openExisting(resources, flags: O_RDONLY | O_DIRECTORY) {
            var count = 0
            if let directory = fdopendir(fd) {
                defer { closedir(directory) }
                for _ in 0..<4_096 {
                    guard let item = readdir(directory) else { break }
                    let bytes = withUnsafeBytes(of: &item.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                    if bytes.hasSuffix(".lproj") { count += 1 }
                }
            } else { close(fd) }
            localizations = count
        } else { localizations = 0 }
        return .init(architectureSliceBytes: slices, localizations: localizations)
    }

    static func sliceSizes(_ header: Data) -> [UInt64] {
        func read(_ offset: Int, length: Int) -> UInt64 {
            header[offset..<offset + length].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        guard header.count >= 8 else { return [] }
        let magic = read(0, length: 4)
        guard magic == 0xcafe_babe || magic == 0xcafe_babf else { return [] }
        let entryLength = magic == 0xcafe_babe ? 20 : 32
        let count = Int(read(4, length: 4))
        guard count <= 64, header.count >= 8 + count * entryLength else { return [] }
        return (0..<count).map { read(8 + $0 * entryLength + (entryLength == 20 ? 12 : 16), length: entryLength == 20 ? 4 : 8) }
    }

    private func lineCount(_ result: CleanDiagnosticOutput) -> Int? {
        guard result.successful else { return nil }
        return String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isNewline).count
    }

    private func extensionCount(_ result: CleanDiagnosticOutput) -> Int? {
        guard result.successful,
              let first = String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isNewline).first,
              first.contains("extension(s)") else { return nil }
        return first.split(separator: " ").first.flatMap { Int($0) }
    }
}
