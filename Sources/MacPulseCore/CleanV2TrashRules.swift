import AppKit
import Foundation

extension CleanCatalog {
    func cacheOwner(_ location: CleanLocation, apps: [AppIdentity], state: CleanRunState) -> String? {
        let key = CleanBoundary.key(location.name)
        let components = key.split(separator: ".")
        let vendor = components.count > 1 ? String(components[1]) : key
        let matching = apps.filter {
            let id = CleanBoundary.key($0.identifier)
            let parts = id.split(separator: ".")
            return id == key || (parts.count > 1 && parts[1] == vendor) || CleanBoundary.key($0.name) == key
        }
        guard !matching.isEmpty, matching.allSatisfy({ !$0.managed && state.appIdle($0) }),
              state.idle([vendor, key] + matching.map { CleanBoundary.key($0.name) }),
              !NSWorkspace.shared.runningApplications.contains(where: { app in
                  guard let id = app.bundleIdentifier.map(CleanBoundary.key) else { return false }
                  return id == key || id.split(separator: ".").dropFirst().first.map(String.init) == vendor
              }) else { return nil }
        return matching.first(where: { CleanBoundary.key($0.identifier) == key })?.name ?? location.name
    }

    func cacheRows(root: CleanLocation, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        let apps = CleanAppInventory(home: home, data: directory, commands: commands).apps(deadline: deadline)
        let automators = ["playwright", "camoufox", "minibrowser"]
        return children(root, limit: 512).compactMap { child in
            let automation = CleanRuleID.browserAutomation.accepts(child, home: home)
            let rule: CleanRuleID = automation ? .browserAutomation : .cacheLeaf
            guard ProcessInfo.processInfo.systemUptime < deadline, rule.accepts(child, home: home),
                  identity(child)?.isDirectory == true, appearsClosed(child) else { return nil }
            let owner = automation
                ? (state.idle(automators) && state.noCommand(named: ["playwright", "camoufox"]) ? "Browser automation" : nil)
                : cacheOwner(child, apps: apps, state: state)
            guard let owner else { return nil }
            return candidate(child, rule: rule, owner: owner, evidence: "No matching app or open files observed.",
                             effect: "Moves cache data to Trash. The app can recreate it.", deadline: deadline)
        }
    }

    func derivedRows(root: CleanLocation, map: CleanMapRow, state: CleanRunState, deadline: TimeInterval) -> [CleanCandidate] {
        guard state.idle(CleanNativeCleanup.buildProcesses, slot: .heavyBuild) else {
            return [report(map, owner: "Xcode", reason: "Close Xcode and let active builds finish to review the cache.")]
        }
        return children(root, limit: 256).compactMap { child in
            guard identity(child)?.isDirectory == true, appearsClosed(child) else { return nil }
            return candidate(child, rule: .derivedData, owner: "Xcode", risk: .inspect,
                             evidence: "DerivedData folder. No active build or open files observed.",
                             effect: "Xcode rebuilds these files and may download dependencies again.", deadline: deadline)
        }
    }

    func recheckV2(_ object: CleanReviewedObject, state: CleanRunState) throws {
        let location = object.location
        switch object.rule {
        case .cacheLeaf:
            let inventory = CleanAppInventory(home: home, data: directory, commands: commands)
            guard cacheOwner(location, apps: inventory.apps(), state: state) == object.owner else { throw CleanFailure.locked }
        case .browserAutomation:
            guard state.idle(["playwright", "camoufox", "minibrowser"]),
                  state.noCommand(named: ["playwright", "camoufox"]) else { throw CleanFailure.locked }
        case .derivedData:
            guard state.idle(CleanNativeCleanup.buildProcesses, slot: .heavyBuild) else { throw CleanFailure.locked }
        case .largeFile: break
        default: throw CleanFailure.unsupported
        }
        guard fileActivity(location, until: ProcessInfo.processInfo.systemUptime + 5) == .idle else { throw CleanFailure.locked }
    }
}
