import AppKit
import Darwin
import Foundation
import Security
import ServiceManagement

public struct AppIdentity: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let identifier: String
    public let name: String
    public let managed: Bool
    let executables: Set<String>
    let sparkle: Bool
    let embeddedItems: [URL]
}

public struct LaunchItemRecord: Identifiable, Equatable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let label: String
    public let owner: String?
    public let scope: String
    public let loaded: Bool?
    public let disabled: Bool?
    public let systemManaged: Bool
    public let controllable: Bool
    let executable: String?
    let identity: CleanPathIdentity?
}

public struct CleanUninstallReport: Sendable {
    public let app: AppIdentity
    public let matched: [CleanCandidate]
    public let kept: [String]
    public let external: [String]
    public let unavailable: [String]
}

struct CleanAppSignature {
    let identifier: String
    let team: String
    let entitlements: [String: Any]

    var groups: Set<String> { Set(entitlements["com.apple.security.application-groups"] as? [String] ?? []) }
    var sandboxed: Bool { entitlements["com.apple.security.app-sandbox"] as? Bool == true }
}

extension Array where Element == AppIdentity {
    func unique(_ bundleID: String) -> AppIdentity? {
        let key = CleanBoundary.key(bundleID)
        let matches = filter { CleanBoundary.key($0.identifier) == key }
        return matches.count == 1 ? matches.first : nil
    }
}

public struct CleanAppInventory: Sendable {
    private let home: URL
    private let data: URL
    private let commands: CleanCommandRunner

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, data: URL = MacPulseData.directory,
                commands: CleanCommandRunner = .system) {
        self.home = home
        self.data = data
        self.commands = commands
    }

    public func apps(deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 4) -> [AppIdentity] {
        var roots = [home.appendingPathComponent("Applications")]
        if home.path == FileManager.default.homeDirectoryForCurrentUser.path {
            roots += [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                      URL(fileURLWithPath: "/System/Applications/Utilities")]
        }
        return roots.flatMap { base -> [AppIdentity] in
            guard let directory = try? CleanDirectory.open(base),
                  let names = try? directory.names(limit: 1024) else { return [] }
            return names.compactMap { name in
                guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline, name.hasSuffix(".app"),
                      let info = try? directory.identity(name), info.isDirectory, !info.isDataless
                else { return nil }
                return Self.app(at: base.appendingPathComponent(name))
            }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func app(at url: URL) -> AppIdentity? {
        guard let directory = try? CleanDirectory.open(url), let identity = try? directory.identity(),
              !identity.isDataless, let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
              CleanRuleID.validID(identifier), let executable = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String,
              CleanDirectory.validName(executable) else { return nil }
        let embedded = ["LoginItems", "PlugIns", "XPCServices", "Helpers"].flatMap { path -> [URL] in
            let folder = url.appendingPathComponent("Contents/Library/" + path)
            let alternate = url.appendingPathComponent("Contents/" + path)
            return [folder, alternate].flatMap { base -> [URL] in
                guard let root = try? CleanDirectory.open(base), let children = try? root.names(limit: 128) else { return [] }
                return children.filter { [".app", ".appex", ".xpc"].contains(where: $0.hasSuffix) }.compactMap { name in
                    guard let item = try? root.identity(name), item.isDirectory, !item.isDataless else { return nil }
                    return base.appendingPathComponent(name)
                }
            }
        }
        let executables = embedded.compactMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ??
            bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? url.deletingPathExtension().lastPathComponent
        let sparkle = (try? directory.directory("Contents").directory("Frameworks").identity("Sparkle.framework"))?.isDirectory == true
        let managed = !CleanRuleID.thirdPartyID(identifier) || identity.uid != getuid() ||
            url.path.hasPrefix("/System/") || identity.isImmutable
        return .init(url: url, identifier: identifier, name: name, managed: managed,
                     executables: Set(executables + [executable]), sparkle: sparkle, embeddedItems: embedded)
    }

    static func signature(at url: URL) -> CleanAppSignature? {
        guard let directory = try? CleanDirectory.open(url), let file = try? directory.identity(), !file.isDataless else { return nil }
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], let identifier = values[kSecCodeInfoIdentifier as String] as? String,
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String, CleanRuleID.validID(team),
              let certificates = values[kSecCodeInfoCertificates as String] as? [SecCertificate], !certificates.isEmpty
        else { return nil }
        return .init(identifier: identifier, team: team,
                     entitlements: values[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:])
    }

    public func uninstall(_ requested: AppIdentity) throws -> CleanUninstallReport {
        let policy = try CleanPolicy(home: home)
        let catalog = CleanCatalog(policy: policy, directory: data, commands: commands, environment: [:])
        let appList = apps()
        var kept: [String] = []
        var unavailable: [String] = []
        var external: [String] = []
        var matched: [CleanCandidate] = []
        guard let app = appList.unique(requested.identifier), app.url == requested.url,
              let signature = Self.signature(at: app.url), signature.identifier == app.identifier else {
            return .init(app: requested, matched: [], kept: ["The app's signature, exact bundle identity or ownership is ambiguous."],
                         external: ["Use the vendor's official uninstaller if one is provided."], unavailable: [])
        }
        guard catalog.context().appIdle(app), !app.managed else {
            return .init(app: app, matched: [], kept: ["Close this app and its helpers before reviewing its owned files."],
                         external: app.managed ? ["The signed or system-managed installation must use its vendor route."] : [],
                         unavailable: [])
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 8
        func consider(_ components: [String], _ rule: CleanRuleID, _ effect: String, root: URL? = nil) {
            let location = CleanLocation(root: root ?? home, components)
            if let row = catalog.candidate(location, rule: rule, owner: app.name, risk: .inspect,
                                           evidence: "Exact app ownership matched to \(app.identifier).",
                                           effect: effect, deadline: deadline) {
                matched.append(row)
            } else if catalog.identity(location) != nil {
                kept.append(location.name + " contains protected, shared or unverified data.")
            } else {
                do {
                    let parent = try location.parent(device: policy.device)
                    if try parent.has(location.name) { unavailable.append(location.name) }
                } catch CleanFailure.io(ENOENT) {
                    // An absent optional path is normal.
                } catch {
                    unavailable.append(location.name)
                }
            }
        }

        for (path, suffix) in [("Application Support", ""), ("Preferences", ".plist"), ("Saved Application State", ".savedState")] {
            if !identifierSharedByHelper(app.identifier, in: appList, except: app) {
                consider(["Library", path, app.identifier + suffix], .appData, "May contain settings or local user data. Review before selecting.")
            } else {
                kept.append(path + " is shared with another installed helper.")
            }
        }
        for folder in ["Caches", "Logs"] {
            consider(["Library", folder, app.identifier], .appCache, "Removes this app's cache or diagnostic history.")
        }
        if signature.sandboxed && !identifierSharedByHelper(app.identifier, in: appList, except: app) {
            consider(["Library", "Containers", app.identifier], .appContainer, "May contain local user data and app settings.")
        }
        for group in signature.groups.sorted() {
            if group.hasPrefix(signature.team + "."), groupIsExclusive(group, app: app, apps: appList) {
                consider(["Library", "Group Containers", group], .appContainer, "May contain local data shared with this app's own helpers.")
            } else { kept.append(group + " is shared or could not be uniquely attributed.") }
        }

        for service in launchItems(apps: appList, userOnly: true) where service.owner == app.identifier {
            if service.controllable, service.loaded == false {
                consider(["Library", "LaunchAgents", service.url.lastPathComponent], .launchAgent,
                         "Removes the already unloaded background agent. Its enabled state is retained.")
            } else { kept.append(service.label + " must be safely unloaded or managed in System Settings.") }
        }
        let appRoot = app.url.path.hasPrefix("/Applications/") ? URL(fileURLWithPath: "/") : home
        if receiptOwns(app) == false {
            consider(["Applications", app.url.lastPathComponent], .application,
                     "Removes the app bundle and its embedded helpers. Reinstall through the vendor.", root: appRoot)
        } else {
            external.append("The installation is receipt-managed or receipt ownership is unverified. Use its vendor uninstaller.")
        }
        return .init(app: app, matched: matched, kept: kept, external: external, unavailable: unavailable)
    }

    func owner(of object: CleanReviewedObject) -> AppIdentity? {
        let all = apps()
        let p = object.location.components
        let id: String?
        switch object.rule {
        case .sparkle, .appLog, .appCache: id = p[2]
        case .appData:
            id = p[1] == "Preferences" ? String(p[2].dropLast(6)) :
                p[1] == "Saved Application State" ? String(p[2].dropLast(11)) : p[2]
        case .appContainer:
            if p[1] == "Group Containers" {
                let owners = all.filter { Self.signature(at: $0.url)?.groups.contains(p[2]) == true }
                id = owners.count == 1 && groupIsExclusive(p[2], app: owners[0], apps: all) ? owners[0].identifier : nil
            } else { id = p[2] }
        case .application: id = Self.app(at: object.location.url)?.identifier
        case .launchAgent:
            id = launchItems(apps: all, userOnly: true).first(where: { $0.url.path == object.location.url.path })?.owner
        default: id = nil
        }
        guard let id, let app = all.unique(id), !app.managed, app.name == object.owner,
              Self.signature(at: app.url)?.identifier == id else { return nil }
        return app
    }

    func recheck(_ object: CleanReviewedObject, app: AppIdentity) throws {
        switch object.rule {
        case .application:
            guard receiptOwns(app) == false else { throw CleanFailure.unsupported }
        case .appData, .appContainer:
            guard !identifierSharedByHelper(app.identifier, in: apps(), except: app) else { throw CleanFailure.unsupported }
            if object.rule == .appContainer, object.location.components[1] == "Containers" {
                guard Self.signature(at: app.url)?.sandboxed == true else { throw CleanFailure.unsupported }
            }
        case .launchAgent:
            guard launchItems(userOnly: true).contains(where: { $0.url.path == object.location.url.path &&
                $0.owner == app.identifier && $0.controllable && $0.loaded == false && $0.disabled != nil })
            else { throw CleanFailure.locked }
        default: break
        }
    }

    private func receiptOwns(_ app: AppIdentity) -> Bool? {
        let result = commands("/usr/sbin/pkgutil", ["--file-info-plist", app.url.path], home: home, timeout: 0.75)
        if result.succeeded,
           let value = (try? PropertyListSerialization.propertyList(from: result.output, format: nil)) as? [String: Any] {
            return value["pkgid"] != nil || value["pkgids"] != nil || value["packages"] != nil
        }
        if result.status == 1, result.text.contains("No receipt") { return false }
        return nil
    }

    private func identifierSharedByHelper(_ identifier: String, in apps: [AppIdentity], except app: AppIdentity) -> Bool {
        apps.filter { $0.url != app.url }.flatMap(\.embeddedItems).contains { Bundle(url: $0)?.bundleIdentifier == identifier }
    }

    private func groupIsExclusive(_ group: String, app: AppIdentity, apps: [AppIdentity]) -> Bool {
        for peer in apps where peer.url != app.url && !peer.url.path.hasPrefix("/System/") {
            for url in [peer.url] + peer.embeddedItems {
                // A missing signature on an unrelated app is no declaration of this entitlement;
                // a signed peer that explicitly claims it always makes the group ineligible.
                if Self.signature(at: url)?.groups.contains(group) == true { return false }
            }
        }
        return true
    }

    public func launchItems(userOnly: Bool = false) -> [LaunchItemRecord] {
        launchItems(apps: apps(), userOnly: userOnly)
    }

    private func launchItems(apps: [AppIdentity], userOnly: Bool) -> [LaunchItemRecord] {
        let userAgents = home.appendingPathComponent("Library/LaunchAgents")
        var roots = [(userAgents, "User LaunchAgent")]
        if !userOnly {
            roots += [
                (URL(fileURLWithPath: "/Library/LaunchAgents"), "Shared LaunchAgent"),
                (URL(fileURLWithPath: "/Library/LaunchDaemons"), "Shared daemon"),
                (URL(fileURLWithPath: "/System/Library/LaunchAgents"), "Apple LaunchAgent"),
                (URL(fileURLWithPath: "/System/Library/LaunchDaemons"), "Apple daemon")
            ]
        }
        let domain = "gui/\(getuid())"
        let disabled = commands("/bin/launchctl", ["print-disabled", domain], home: home, timeout: 0.8)
        let printout = commands("/bin/launchctl", ["print", domain], home: home, timeout: 1, limit: 1_048_576)
        let parsed = disabled.succeeded ? Self.disabledLabels(disabled.text) : nil
        var items: [LaunchItemRecord] = []
        for (root, scope) in roots {
            guard let directory = try? CleanDirectory.open(root), let names = try? directory.names(limit: 1024) else { continue }
            for name in names where name.hasSuffix(".plist") && !Task.isCancelled {
                let url = root.appendingPathComponent(name)
                let identity = try? directory.identity(name)
                guard !CleanBoundary.protected(url, home: home) || name == "app.macpulse.monitor.plist",
                      let data = try? directory.smallFile(name, limit: 131_072),
                      let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                      let label = plist["Label"] as? String, CleanRuleID.validID(label) else { continue }
                let program = plist["Program"] as? String ?? (plist["ProgramArguments"] as? [String])?.first
                let owner = program.flatMap { path in
                    guard path.hasPrefix("/"), path.split(separator: "/").allSatisfy({ CleanDirectory.validName(String($0)) })
                    else { return nil as AppIdentity? }
                    let owners = apps.filter { path.hasPrefix($0.url.path + "/Contents/") }
                    return owners.count == 1 ? owners.first : nil
                }
                let appleOrManaged = root != userAgents || !CleanRuleID.thirdPartyID(label) ||
                    identity?.uid != getuid() || identity?.isImmutable != false || plist["Managed"] as? Bool == true
                let owned = owner.flatMap { Self.signature(at: $0.url) }?.identifier == owner?.identifier && owner != nil
                let safe = !appleOrManaged && owned && name == label + ".plist" && parsed != nil && printout.succeeded &&
                    identity?.isFile == true && identity.map { $0.mode & 0o022 == 0 && $0.links == 1 } == true
                let loaded = root == userAgents && printout.succeeded ? Self.loadedLabel(label, in: printout.text) : nil
                items.append(.init(url: url, label: label, owner: owner?.identifier, scope: scope, loaded: loaded,
                                   disabled: root == userAgents ? parsed.map { $0[label] ?? false } : nil,
                                   systemManaged: appleOrManaged, controllable: safe && loaded != nil,
                                   executable: program, identity: identity))
            }
        }
        if !userOnly {
            for app in apps {
                for item in app.embeddedItems where item.path.contains("/Library/LoginItems/") {
                    items.append(.init(url: item, label: Bundle(url: item)?.bundleIdentifier ?? item.lastPathComponent,
                                       owner: app.identifier, scope: "Embedded login item", loaded: nil, disabled: nil,
                                       systemManaged: app.managed, controllable: false, executable: nil, identity: nil))
                }
            }
        }
        return items.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    static func disabledLabels(_ text: String) -> [String: Bool]? {
        guard text.contains("disabled services") else { return nil }
        var results: [String: Bool] = [:]
        for line in text.split(separator: "\n") where line.contains("=>") {
            let fields = line.components(separatedBy: "=>")
            guard fields.count == 2 else { return nil }
            let key = fields[0].trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: .init(charactersIn: "\""))
            let value = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard CleanRuleID.validID(key), ["true", "false", "enabled", "disabled"].contains(value)
            else { return nil }
            results[key] = value == "true" || value == "disabled"
        }
        return results
    }

    private static func loadedLabel(_ label: String, in printout: String) -> Bool? {
        guard let start = printout.range(of: "\n\tservices = {") else { return nil }
        let suffix = printout[start.upperBound...]
        guard let end = suffix.range(of: "\n\t}") else { return nil }
        return suffix[..<end.lowerBound].split(separator: "\n").contains { line in
            line.split(whereSeparator: \.isWhitespace).last?.trimmingCharacters(in: .init(charactersIn: "\"")) == label
        }
    }
}
