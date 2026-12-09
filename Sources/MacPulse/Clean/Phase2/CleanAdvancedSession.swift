import AppKit
import Foundation
import MacPulseCore
import SwiftUI

@MainActor
final class CleanAdvancedSession: ObservableObject {
    @Published var security: CleanSecuritySnapshot?
    @Published var memory: CleanMemoryReview?
    @Published var browsers: [CleanBrowserPreview]?
    @Published var disk: CleanDiskDiagnostics?
    @Published var battery: CleanBatteryState?
    @Published var discovery: CleanDiscoveryCounts?
    @Published var ports: [CleanTCPListener]?
    @Published var preferences: [CleanPreferenceKey: CleanPreferenceValue] = [:]
    @Published var assessment: [String: CleanSecurityItem.Notarization] = [:]
    @Published var pageInProgress: CleanAdvancedPage?
    @Published var notice: String?
    @Published var undoPreference: CleanPhase2Undo?

    let directory: URL
    let inventory: any CleanSecurityInventory
    let processActions: CleanProcessActions?
    let preferenceStore: any CleanPreferenceStore
    let preferenceActions: CleanPreferences?
    let publishesSummaries: Bool
    private let executor: CleanExecutor?
    private var task: Task<Void, Never>?
    private var observations: [CleanPhase2Summary.Area: CleanPhase2Summary.Observation] = [:]

    init(directory: URL, inventory: any CleanSecurityInventory = CleanLocalSecurityInventory(),
         executor: (any CleanPhase2Executor)? = nil, preferenceStore: any CleanPreferenceStore = CleanCFPreferences(),
         publishesSummaries: Bool = true, processWrites: Bool = false, preferenceWrites: Bool = false) {
        self.directory = directory
        self.inventory = inventory
        self.preferenceStore = preferenceStore
        self.publishesSummaries = publishesSummaries
        self.executor = executor as? CleanExecutor
        self.processActions = (processWrites ? executor : nil).map { executor in
            CleanProcessActions(backend: CleanLocalProcesses(), executor: executor) {
                try !SlotStore(directory: directory).status().isEmpty
            }
        }
        self.preferenceActions = (preferenceWrites ? executor : nil).map { CleanPreferences(store: preferenceStore, executor: $0) }
    }

    func refresh(_ page: CleanAdvancedPage) {
        guard task == nil else { return }
        notice = nil
        pageInProgress = page
        let directory = directory
        let inventory = inventory
        let preferenceStore = preferenceStore
        let executor = preferenceActions == nil ? nil : executor
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let runner = CleanLocalDiagnosticRunner()
            switch page {
            case .security:
                let results = CleanSecurityReview(runner: runner, inventory: inventory).read()
                if !Task.isCancelled { await self?.receiveSecurity(results) }
            case .memory:
                let results = CleanLocalProcesses().review(directory: directory)
                if !Task.isCancelled { await self?.receiveMemory(results) }
            case .browsers:
                let results = CleanLocalBrowserInventory().review()
                if !Task.isCancelled { await self?.receiveBrowsers(results) }
            case .preferences:
                let values = CleanPreferenceKey.allCases.compactMap { key in
                    (try? preferenceStore.value(for: key)).map { (key, $0) }
                }
                let undo = try? await executor?.preferenceUndo()
                if !Task.isCancelled { await self?.receivePreferences(Dictionary(uniqueKeysWithValues: values), undo: undo) }
            case .diagnostics:
                let diagnostics = CleanDiagnostics(runner: runner)
                let disk = diagnostics.startupDisk()
                let battery = CleanDiagnostics.battery()
                let ports = diagnostics.listeners()
                let discovery = CleanDiscovery(runner: runner).packages()
                if !Task.isCancelled { await self?.receiveDiagnostics(disk, battery, ports, discovery) }
            case .overview, .updates:
                break
            }
            await self?.finished()
        }
    }

    func cancelReview() {
        task?.cancel()
    }

    func verify(_ item: CleanSecurityItem) {
        guard task == nil else { return }
        pageInProgress = .security
        let inventory = inventory
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = CleanSecurityReview(runner: CleanLocalDiagnosticRunner(), inventory: inventory)
                .assessDistribution(for: item, approved: true)
            if !Task.isCancelled { await self?.receiveAssessment(result, for: item.id) }
            await self?.finished()
        }
    }

    func quit(_ item: CleanProcessRecord) async {
        guard let processActions else { return }
        do {
            _ = try await processActions.perform(.quit, confirmedTarget: item.id)
            refresh(.memory)
        } catch {
            notice = error.localizedDescription
        }
    }

    func change(_ key: CleanPreferenceKey, prior: CleanPreferenceValue, enabled: Bool) async {
        guard let preferenceActions else { return }
        do {
            undoPreference = try await preferenceActions.apply(key, expected: prior, enabled: enabled).undo
            refresh(.preferences)
        } catch {
            notice = error.localizedDescription
        }
    }

    func restorePreference() async {
        guard let preferenceActions, let undoPreference else { return }
        do {
            _ = try await preferenceActions.restore(undoPreference)
            self.undoPreference = nil
            refresh(.preferences)
        } catch {
            notice = error.localizedDescription
        }
    }

    private func finished() {
        pageInProgress = nil
        task = nil
    }

    private func receiveSecurity(_ snapshot: CleanSecuritySnapshot) {
        security = snapshot
        publish(.init(area: .security, observedAt: snapshot.reviewedAt,
                      coverage: snapshot.partial ? .partial : .complete, reviewedCount: snapshot.items.count,
                      flaggedCount: snapshot.items.filter { $0.signing == .unsigned || $0.signing == .invalid }.count))
    }

    private func receiveMemory(_ result: CleanMemoryReview) {
        memory = result
        publish(.init(area: .memory, coverage: result.swapBytes == nil ? .partial : .complete,
                      reviewedCount: result.processes.count, pressureLevel: result.pressure))
    }

    private func receiveBrowsers(_ result: [CleanBrowserPreview]) {
        browsers = result
        publish(.init(area: .browsers, coverage: result.contains(where: \.partial) ? .partial : .complete,
                      reviewedCount: result.reduce(0) { $0 + $1.profileCount }))
    }

    private func receiveDiagnostics(_ disk: CleanDiskDiagnostics, _ battery: CleanBatteryState,
                                    _ ports: [CleanTCPListener]?, _ discovery: CleanDiscoveryCounts) {
        self.disk = disk
        self.battery = battery
        self.ports = ports
        self.discovery = discovery
        publish(.init(area: .diagnostics, coverage: disk.snapshotCount == nil || ports == nil ? .partial : .complete,
                      reviewedCount: [disk.space != nil, battery.percent != nil, ports != nil,
                                      discovery.installerReceipts != nil].filter { $0 }.count))
    }

    private func receivePreferences(_ values: [CleanPreferenceKey: CleanPreferenceValue], undo: CleanPhase2Undo?) {
        preferences = values
        undoPreference = undo
    }

    private func receiveAssessment(_ result: CleanSecurityItem.Notarization, for itemID: String) {
        assessment[itemID] = result
    }

    private func publish(_ observation: CleanPhase2Summary.Observation) {
        guard publishesSummaries else { return }
        observations[observation.area] = observation
        // App-owned publication. The MCP process only reads it.
        try? CleanPhase2Summary(observations: Array(observations.values)).publish(in: directory)
    }
}
