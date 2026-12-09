import CryptoKit
import Darwin
import Foundation
import Security

public struct CleanSecurityProduct: Equatable, Sendable {
    public let bundleVersion: String?
    public let commandVersion: String?
    public let receiptVersion: String?
    public let receiptDate: Date?
    public let localArtifactModified: Date?
    public let localArtifactSHA256: String?
    public var available: Bool { bundleVersion != nil || commandVersion != nil }

    public var lastEvidence: Date? {
        [receiptDate, localArtifactModified].compactMap { $0 }.max()
    }
}

public struct CleanSecurityItem: Identifiable, Sendable {
    public enum Scope: String, CaseIterable, Sendable {
        case app = "App", loginItem = "Login item", userAgent = "User agent", sharedAgent = "Shared agent"
        case sharedDaemon = "Shared daemon", systemAgent = "System agent", systemDaemon = "System daemon"
    }
    public enum Signing: String, Sendable {
        case apple = "Apple signed", developer = "Developer signed", adHoc = "Ad-hoc signed"
        case unsigned = "Unsigned", invalid = "Invalid signature", unknown = "Signature unavailable"
    }
    public enum Notarization: String, Sendable {
        case notAssessed = "Notarization not checked"
        case acceptedByDistributionPolicy = "Accepted by distribution policy"
        case rejectedByDistributionPolicy = "Rejected by distribution policy"
        case missingNotarization = "Distribution check reported missing notarization"
        case unavailable = "Distribution check unavailable"
    }

    public var id: String { scope.rawValue + ":" + label + ":" + (location?.path ?? "") }
    public let label: String
    public let scope: Scope
    public let signing: Signing
    public let team: String?
    public let quarantinePresent: Bool?
    public let requestedCapabilities: [String]
    public let notarization: Notarization
    public let location: URL?

    public init(label: String, scope: Scope, signing: Signing, team: String? = nil,
                quarantinePresent: Bool? = nil, requestedCapabilities: [String] = [],
                notarization: Notarization = .notAssessed, location: URL? = nil) {
        self.label = label
        self.scope = scope
        self.signing = signing
        self.team = team
        self.quarantinePresent = quarantinePresent
        self.requestedCapabilities = requestedCapabilities
        self.notarization = notarization
        self.location = location
    }
}

/// Phase 1 may supply the already-vetted inventory, so both reviews share the
/// same app and launch item ownership evidence.
public protocol CleanSecurityInventory: Sendable {
    func items() -> (records: [CleanSecurityItem], incomplete: Bool)
}

public struct CleanSecuritySnapshot: Sendable {
    public let osBuild: String?
    public let xprotect: CleanSecurityProduct
    public let remediator: CleanSecurityProduct
    public let items: [CleanSecurityItem]
    public let partial: Bool
    public let installHistoryDate: Date?
    public let reviewedAt: Date
}

public struct CleanSecurityReview: Sendable {
    private let runner: any CleanDiagnosticRunner
    private let inventory: any CleanSecurityInventory
    private let systemRoot: URL

    public init(runner: any CleanDiagnosticRunner, inventory: any CleanSecurityInventory,
                systemRoot: URL = URL(fileURLWithPath: "/Library/Apple/System/Library/CoreServices", isDirectory: true)) {
        self.runner = runner
        self.inventory = inventory
        self.systemRoot = systemRoot
    }

    public func read(includeInstallHistory: Bool = false) -> CleanSecuritySnapshot {
        let build = runner.run(.osBuild, timeout: 2, maxBytes: 1024)
        let version = runner.run(.xprotectVersion, timeout: 2, maxBytes: 4096)
        let installed = inventory.items()
        let xprotectDirectory = systemRoot.appendingPathComponent("XProtect.bundle/Contents")
        let remediatorDirectory = systemRoot.appendingPathComponent("XProtect.app/Contents")
        let ruleURLs = ["XProtect.yara", "XProtect.plist"].map {
            xprotectDirectory.appendingPathComponent("Resources/" + $0)
        }
        let xprotect = product(contents: xprotectDirectory, commandVersion: Self.parseCommandVersion(version),
                               receipt: .xprotectReceipt, artifacts: ruleURLs)
        let remediator = product(contents: remediatorDirectory, commandVersion: nil, receipt: .remediatorReceipt,
                                 artifacts: [remediatorDirectory.appendingPathComponent("Info.plist")])
        let historyDate: Date?
        if includeInstallHistory {
            let result = runner.run(.installHistory, timeout: 9, maxBytes: 2_000_000)
            historyDate = Self.installDate(result)
        } else {
            historyDate = nil
        }
        let buildValue = build.successful ? Self.boundedToken(String(decoding: build.output, as: UTF8.self)) : nil
        return CleanSecuritySnapshot(osBuild: buildValue, xprotect: xprotect, remediator: remediator,
            items: installed.records, partial: installed.incomplete || !xprotect.available || !remediator.available,
            installHistoryDate: historyDate, reviewedAt: .now)
    }

    public func assessDistribution(for item: CleanSecurityItem, approved: Bool) -> CleanSecurityItem.Notarization {
        guard approved, item.scope == .app, let location = item.location,
              CleanLocalSecurityInventory.approvedApp(location),
              (try? CleanPhase2Files.openExisting(location, flags: O_RDONLY | O_DIRECTORY)).map({ close($0) }) == 0 else {
            return .notAssessed
        }
        let review = runner.run(.verifyNotarization(location), timeout: 10, maxBytes: 32_768)
        switch review.state {
        case .exited(0): return .acceptedByDistributionPolicy
        case .exited(1):
            let output = String(decoding: review.output, as: UTF8.self).lowercased()
            if output.contains("not notarized") || output.contains("notarization required") {
                return .missingNotarization
            }
            return .rejectedByDistributionPolicy
        default: return .unavailable
        }
    }

    static func parseCommandVersion(_ result: CleanDiagnosticOutput) -> String? {
        guard result.successful, let line = String(data: result.output, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !line.contains( where: \.isNewline) else { return nil }
        guard let match = line.range(of: #"(?i)^(?:(?:active )?xprotect(?: version)?[ :]+|version[ :]+)?([0-9]{1,10}(?:\.[0-9]{1,10}){0,3})$"#,
                                     options: .regularExpression), match == line.startIndex..<line.endIndex else { return nil }
        return line.split(whereSeparator: { $0 == " " || $0 == ":" }).last.map(String.init)
    }

    private func product(contents: URL, commandVersion: String?, receipt: CleanDiagnosticCommand,
                         artifacts: [URL]) -> CleanSecurityProduct {
        let bundle = (try? CleanPhase2Files.read(contents.appendingPathComponent("Info.plist"), limit: 262_144))
            .flatMap { Self.plist($0.0) }
        let receiptOutput = runner.run(receipt, timeout: 2, maxBytes: 65_536)
        let metadata = receiptOutput.successful ? Self.plist(receiptOutput.output) : nil
        let receiptSeconds = (metadata?["install-time"] as? NSNumber)?.doubleValue
        let installed = receiptSeconds.flatMap { $0 > 0 && $0 <= Date().timeIntervalSince1970 + 86_400 ? Date(timeIntervalSince1970: $0) : nil }
        let artifact = artifacts.lazy.compactMap { try? CleanPhase2Files.read($0, limit: 16 * 1024 * 1024) }.first
        return CleanSecurityProduct(
            bundleVersion: (bundle?["CFBundleShortVersionString"] as? String).flatMap(Self.boundedToken)
                ?? (bundle?["CFBundleVersion"] as? String).flatMap(Self.boundedToken),
            commandVersion: commandVersion,
            receiptVersion: (metadata?["pkg-version"] as? String).flatMap(Self.boundedToken),
            receiptDate: installed,
            localArtifactModified: artifact?.1,
            localArtifactSHA256: artifact.map { SHA256.hash(data: $0.0).map { String(format: "%02x", $0) }.joined() })
    }

    private static func installDate(_ result: CleanDiagnosticOutput) -> Date? {
        guard result.successful, let decoded = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let rows = decoded["SPInstallHistoryDataType"] as? [[String: Any]] else { return nil }
        let formats = ["yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZZZZZ"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return rows.prefix(10_000).compactMap { row -> Date? in
            guard let name = row["_name"] as? String, name.hasPrefix("XProtect"),
                  let date = row["install_date"] as? String else { return nil }
            for format in formats {
                formatter.dateFormat = format
                if let parsed = formatter.date(from: date) { return parsed }
            }
            return nil
        }.max()
    }

    static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    private static func boundedToken(_ value: String) -> String? {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.count <= 40,
              token.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 46 || $0 == 45 }) else { return nil }
        return token
    }
}

public struct CleanLocalSecurityInventory: CleanSecurityInventory {
    public init() {}

    public func items() -> (records: [CleanSecurityItem], incomplete: Bool) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var rows: [CleanSecurityItem] = []
        var partial = false
        for root in [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")] {
            for app in children(root, suffix: "app", partial: &partial) {
                if Task.isCancelled { return (rows, true) }
                guard Self.approvedApp(app) else { continue }
                rows.append(Self.item(app.lastPathComponent, scope: .app, location: app))
                let helpers = app.appendingPathComponent("Contents/Library/LoginItems")
                rows += children(helpers, suffix: "app", partial: &partial).map {
                    Self.item($0.lastPathComponent, scope: .loginItem, location: $0)
                }
            }
        }
        let roots: [(URL, CleanSecurityItem.Scope)] = [
            (home.appendingPathComponent("Library/LaunchAgents"), .userAgent),
            (URL(fileURLWithPath: "/Library/LaunchAgents"), .sharedAgent),
            (URL(fileURLWithPath: "/Library/LaunchDaemons"), .sharedDaemon),
            (URL(fileURLWithPath: "/System/Library/LaunchAgents"), .systemAgent),
            (URL(fileURLWithPath: "/System/Library/LaunchDaemons"), .systemDaemon)
        ]
        for (root, scope) in roots {
            for plist in children(root, suffix: "plist", partial: &partial) {
                if Task.isCancelled { return (rows, true) }
                let metadata = (try? CleanPhase2Files.read(plist, limit: 262_144))
                    .flatMap { CleanSecurityReview.plist($0.0) }
                if metadata == nil { partial = true }
                let program = metadata?["Program"] as? String ?? (metadata?["ProgramArguments"] as? [String])?.first
                let location = program.flatMap(Self.inspectedProgram)
                let label = (metadata?["Label"] as? String).flatMap { $0.count <= 255 ? $0 : nil }
                    ?? plist.deletingPathExtension().lastPathComponent
                rows.append(Self.item(label, scope: scope, location: location))
            }
        }
        return (rows, partial)
    }

    static func approvedApp(_ app: URL) -> Bool {
        let directory = app.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser
        return app.pathExtension == "app" && (directory == "/Applications"
            || directory == home.appendingPathComponent("Applications").path)
    }

    private static func inspectedProgram(_ raw: String) -> URL? {
        guard raw.hasPrefix("/"), !raw.utf8.contains(0), raw.count < 4096,
              !raw.split(separator: "/").contains("..") else { return nil }
        let executable = URL(fileURLWithPath: raw)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = ["/Applications/", "/System/Library/", "/usr/libexec/", "/usr/bin/",
                     "/Library/PrivilegedHelperTools/", "/Library/Application Support/",
                     home.appendingPathComponent("Applications").path + "/"]
        return roots.contains { executable.path.hasPrefix($0) } ? executable : nil
    }

    private func children(_ root: URL, suffix: String, partial: inout Bool) -> [URL] {
        let fd: Int32
        do { fd = try CleanPhase2Files.openExisting(root, flags: O_RDONLY | O_DIRECTORY) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch { partial = true; return [] }
        guard let directory = fdopendir(fd) else { close(fd); partial = true; return [] }
        defer { closedir(directory) }
        var result: [URL] = []
        for _ in 0..<2_048 {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { partial = true }
                return result
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name, name.hasSuffix("." + suffix), !name.hasPrefix(".") else { continue }
            result.append(root.appendingPathComponent(name))
        }
        partial = true
        return result
    }

    private static func item(_ label: String, scope: CleanSecurityItem.Scope, location: URL?) -> CleanSecurityItem {
        let cleanLabel = String(label.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(255))
        guard let location, let fd = try? CleanPhase2Files.openExisting(location) else {
            return .init(label: cleanLabel, scope: scope, signing: .unknown)
        }
        defer { close(fd) }
        let size = fgetxattr(fd, "com.apple.quarantine", nil, 0, 0, 0)
        let quarantine = size >= 0 ? true : (errno == ENOATTR ? false : nil)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(location as CFURL, [], &code) == errSecSuccess, let code else {
            return .init(label: cleanLabel, scope: scope, signing: .unknown, quarantinePresent: quarantine, location: location)
        }
        let status = SecStaticCodeCheckValidityWithErrors(code, [], nil, nil)
        var info: CFDictionary?
        SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        let data = info as? [String: Any]
        let flags = (data?[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let team = data?[kSecCodeInfoTeamIdentifier as String] as? String
        let signing: CleanSecurityItem.Signing
        if status == errSecCSUnsigned { signing = .unsigned }
        else if status == errSecCSStaticCodeChanged || status == errSecCSSignatureFailed { signing = .invalid }
        else if status != errSecSuccess { signing = .unknown }
        else if flags & 0x2 != 0 { signing = .adHoc }
        else {
            var requirement: SecRequirement?
            if SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
               let requirement, SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess {
                signing = .apple
            } else {
                signing = team != nil ? .developer : .unknown
            }
        }
        let entitlements = data?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let known = ["com.apple.security.device.camera", "com.apple.security.device.audio-input",
                     "com.apple.security.files.user-selected.read-write", "com.apple.security.network.client",
                     "com.apple.security.automation.apple-events", "com.apple.security.app-sandbox"]
        return .init(label: cleanLabel, scope: scope, signing: signing, team: team, quarantinePresent: quarantine,
                     requestedCapabilities: known.filter { entitlements?[$0] as? Bool == true }, location: location)
    }
}
