import Darwin
import Foundation

public actor CleanLaunchControl {
    private let home: URL
    private let directory: URL
    private let commands: CleanCommandRunner
    private let enabled: Bool

    public init(directory: URL, isolated: Bool) {
        self.init(directory: directory, home: FileManager.default.homeDirectoryForCurrentUser,
                  commands: .system, enabled: CleanRelease.serviceActionsQualified && !isolated)
    }

    init(directory: URL, home: URL, commands: CleanCommandRunner, enabled: Bool) {
        self.home = home
        self.directory = directory
        self.commands = commands
        self.enabled = enabled
    }

    public func setDisabled(_ disabled: Bool, item: LaunchItemRecord, confirmed: Bool) throws -> LaunchItemRecord {
        guard enabled, confirmed, item.controllable, let oldDisabled = item.disabled, let oldLoaded = item.loaded,
              let owner = item.owner, CleanRuleID.thirdPartyID(item.label) else { throw CleanFailure.unsupported }
        let inventory = CleanAppInventory(home: home, data: directory, commands: commands)
        let domain = "gui/\(getuid())"
        func current() -> LaunchItemRecord? {
            inventory.launchItems(userOnly: true).first {
                $0.label == item.label && $0.url == item.url && $0.identity == item.identity &&
                    $0.owner == owner && $0.controllable
            }
        }
        func launchctl(_ args: [String]) throws {
            guard commands("/bin/launchctl", args, home: home, timeout: 2, limit: 32_768).succeeded
            else { throw CleanFailure.unavailable }
        }
        func setService(_ value: Bool) throws {
            try launchctl([value ? "disable" : "enable", domain + "/" + item.label])
        }
        func setLoaded(_ value: Bool) throws {
            try launchctl([value ? "bootstrap" : "bootout", domain, item.url.path])
        }

        return try CleanStore(base: directory).locked { root in
            let event = UUID()
            let journal = CleanJournal(root: root)
            guard current() == item else { throw CleanFailure.changed }
            try journal.append(.init(.launchControl, transaction: event,
                note: "Confirmed user service change from loaded=\(oldLoaded), disabled=\(oldDisabled)",
                authorization: "foreground_service_control"))
            do {
                try setService(disabled)
                if oldLoaded == disabled { try setLoaded(!disabled) }
                guard let verified = current(), verified.disabled == disabled, verified.loaded == !disabled
                else { throw CleanFailure.changed }
                try journal.append(.init(.launchControl, transaction: event, note: "Service state verified"))
                return verified
            } catch {
                do {
                    try setService(oldDisabled)
                    if let current = current(), current.loaded != oldLoaded { try setLoaded(oldLoaded) }
                    guard let verified = current(), verified.loaded == oldLoaded, verified.disabled == oldDisabled
                    else { throw CleanFailure.changed }
                    try journal.append(.init(.launchControl, transaction: event, note: "Original service state restored"))
                } catch {
                    try journal.append(.init(.launchControl, transaction: event, note: "Service state needs manual verification"))
                }
                throw error
            }
        }
    }
}
