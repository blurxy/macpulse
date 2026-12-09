import Darwin
import Foundation
import XCTest
@testable import MacPulseCore

final class CleanPhase2Tests: XCTestCase {
    func testProcessControlRejectsOtherUsersSystemProcessesAndPIDReuse() async throws {
        let backend = ProcessFixture()
        let executor = ExecutorFixture()
        let actions = CleanProcessActions(backend: backend, executor: executor, user: 501) { false }
        for (owner, excluded, pid, start) in [(UInt32(502), false, Int32(42), UInt64(9)),
                                               (0, false, 42, 9), (501, true, 42, 9),
                                               (501, false, 1, 9), (501, false, 42, 10)] {
            backend.record = process(pid: pid, start: start, owner: owner, excluded: excluded)
            let expected = CleanProcessID(pid: pid, startSeconds: 9, startMicroseconds: 0)
            await requireError(expected: start == 9 ? .ineligible : .changed) {
                _ = try await actions.perform(.quit, confirmedTarget: expected)
            }
        }
        XCTAssertEqual(backend.controls, [])
        XCTAssertTrue(executor.journal.records.isEmpty)
    }

    func testProcessPauseRequiresResumeRecordAndKeepsIdentity() async throws {
        let backend = ProcessFixture()
        backend.record = process()
        let executor = ExecutorFixture()
        let actions = CleanProcessActions(backend: backend, executor: executor, user: 501) { false }
        let id = try XCTUnwrap(backend.record?.id)
        let paused = try await actions.perform(.pause, confirmedTarget: id)
        XCTAssertEqual(paused.undo, .resume(id))
        await requireError(expected: .consentRequired) {
            _ = try await actions.perform(.resume, confirmedTarget: id)
        }
        let resumed = try await actions.perform(.resume, confirmedTarget: id, resumeRecord: paused.undo)
        XCTAssertNil(resumed.undo)
        XCTAssertEqual(backend.controls, [.pause, .resume])
    }

    func testActiveSlotAndGracefulQuitFailureNeverForceExit() async throws {
        let backend = ProcessFixture()
        backend.record = process()
        let target = try XCTUnwrap(backend.record?.id)
        let executor = ExecutorFixture()
        let busy = CleanProcessActions(backend: backend, executor: executor, user: 501) { true }
        await requireError(expected: .busy) { _ = try await busy.perform(.quit, confirmedTarget: target) }
        backend.refusesQuit = true
        let actions = CleanProcessActions(backend: backend, executor: executor, user: 501) { false }
        await requireError(expected: .verificationFailed) {
            _ = try await actions.perform(.quit, confirmedTarget: target)
        }
        XCTAssertEqual(backend.controls, [.quit])
        XCTAssertEqual(backend.record?.id, target)
    }

    func testBrowserRequiresExactConsentAndClosedState() async throws {
        let session = UUID()
        let otherSession = UUID()
        let choice = selection()
        let backend = BrowserFixture()
        let executor = ExecutorFixture()
        let privacy = CleanBrowserPrivacy(backend: backend, executor: executor, session: session)
        await requireError(expected: .consentRequired) { _ = try await privacy.clean(choice, consent: nil) }
        await requireError(expected: .consentRequired) {
            _ = try await privacy.clean(choice, consent: .init(confirmed: choice, session: otherSession))
        }
        await requireError(expected: .consentRequired) {
            _ = try await privacy.clean(choice, consent: .init(confirmed: self.selection(), session: session))
        }
        for state in [CleanBrowserState.running, .unknown] {
            backend.states = [state]
            await requireError(expected: .busy) {
                _ = try await privacy.clean(choice, consent: .init(confirmed: choice, session: session))
            }
        }
        XCTAssertEqual(backend.acquisitions, 0)
        XCTAssertTrue(executor.journal.records.isEmpty)
    }

    func testBrowserRelaunchWhileLockedAbortsThenValidHistoryRecordsBackup() async throws {
        let session = UUID()
        let choice = selection()
        let backend = BrowserFixture()
        let journal = ExecutorFixture()
        let privacy = CleanBrowserPrivacy(backend: backend, executor: journal, session: session)
        let consent = CleanBrowserConsent(confirmed: choice, session: session)

        backend.states = [.closed, .running]
        await requireError(expected: .busy) { _ = try await privacy.clean(choice, consent: consent) }
        XCTAssertEqual(backend.access.applyCount, 0)
        XCTAssertEqual(backend.access.closeCount, 1)

        backend.states = [.closed, .closed]
        let result = try await privacy.clean(choice, consent: consent)
        XCTAssertEqual(result, .init(changedCount: 3, undo: .browserBackup(backend.access.backup)))
        XCTAssertEqual(journal.journal.recovery.last, result.undo)
        XCTAssertEqual(backend.access.closeCount, 2)
    }

    func testBrowserBlocksLockedManagedOrSyncUncertainState() async throws {
        let session = UUID()
        let choice = selection()
        let backend = BrowserFixture()
        let journal = ExecutorFixture()
        let privacy = CleanBrowserPrivacy(backend: backend, executor: journal, session: session)
        let consent = CleanBrowserConsent(confirmed: choice, session: session)

        backend.rejectLock = true
        await requireError(expected: .busy) { _ = try await privacy.clean(choice, consent: consent) }
        backend.rejectLock = false
        for policy in [CleanPhase2Error.ineligible, .unavailable] {
            backend.access.policyError = policy
            await requireError(expected: policy) { _ = try await privacy.clean(choice, consent: consent) }
        }
        XCTAssertEqual(backend.access.applyCount, 0)
        XCTAssertTrue(journal.journal.records.isEmpty)
    }

    func testPreferencesRoundTripAbsentAndBothBooleanValues() async throws {
        for initial in [CleanPreferenceValue.absent, .off, .on] {
            let store = PreferenceFixture(initial)
            let executor = ExecutorFixture()
            let preferences = CleanPreferences(store: store, executor: executor)
            let result = try await preferences.apply(.finderHiddenFiles, expected: initial, enabled: initial != .on)
            let undo = try XCTUnwrap(result.undo)
            XCTAssertEqual(store.value, initial == .on ? .off : .on)
            XCTAssertEqual(executor.journal.recovery.first, undo)
            _ = try await preferences.restore(undo)
            XCTAssertEqual(store.value, initial)
        }
    }

    func testPreferenceRestorePreservesNewValueAndIntentFailurePreventsChange() async throws {
        let store = PreferenceFixture(.absent)
        let executor = ExecutorFixture()
        let preferences = CleanPreferences(store: store, executor: executor)
        executor.journal.failIntent = true
        await requireError(expected: .unavailable) {
            _ = try await preferences.apply(.dockAutohide, expected: .absent, enabled: true)
        }
        XCTAssertEqual(store.value, .absent)
        executor.journal.failIntent = false
        let result = try await preferences.apply(.dockAutohide, expected: .absent, enabled: true)
        let undo = try XCTUnwrap(result.undo)
        store.value = .off
        await requireError(expected: .changed) { _ = try await preferences.restore(undo) }
        XCTAssertEqual(store.value, .off)
    }

    func testXProtectParsesBoundedVersionsAndRejectsUnexpectedData() throws {
        let parse: (String) -> String? = { CleanSecurityReview.parseCommandVersion(.init(state: .exited(0), output: Data($0.utf8))) }
        XCTAssertEqual(parse(" XProtect version: 5371\n"), "5371")
        XCTAssertEqual(parse("142.2"), "142.2")
        for odd in ["", "status: current", "version 54\nNot ready", "7..", "XProtect version 51 beta"] {
            XCTAssertNil(parse(odd), odd)
        }
        XCTAssertNil(CleanSecurityReview.parseCommandVersion(.init(state: .unavailable)))
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let review = CleanSecurityReview(runner: DiagnosticFixture(), inventory: SecurityFixture(), systemRoot: directory)
        let missing = review.read()
        XCTAssertTrue(missing.partial)
        XCTAssertNil(missing.xprotect.bundleVersion)
        XCTAssertNil(missing.remediator.receiptDate)

        let contents = directory.appendingPathComponent("XProtect.bundle/Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "1002"], format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        try Data("example rule".utf8).write(to: resources.appendingPathComponent("XProtect.yara"))
        let observed = review.read()
        XCTAssertEqual(observed.xprotect.bundleVersion, "1002")
        XCTAssertEqual(observed.xprotect.localArtifactSHA256?.count, 64)
        XCTAssertNotNil(observed.xprotect.localArtifactModified)
        XCTAssertNil(observed.remediator.bundleVersion)
        XCTAssertTrue(observed.partial)
    }

    func testPreferencesUseSharedJournalAndPersistUndoAcrossExecutors() async throws {
        let fixture = try CleanFixture()
        let preferences = PreferenceFixture(.absent)
        let first = fixture.executor()
        let changed = try await CleanPreferences(store: preferences, executor: first)
            .apply(.dockAutohide, expected: .absent, enabled: true)
        XCTAssertEqual(changed.changedCount, 1)

        let restarted = fixture.executor()
        let persisted = try await restarted.preferenceUndo()
        let undo = try XCTUnwrap(persisted)
        XCTAssertEqual(undo, changed.undo)
        _ = try await CleanPreferences(store: preferences, executor: restarted).restore(undo)
        XCTAssertEqual(preferences.value, .absent)
        let finished = try await restarted.preferenceUndo()
        XCTAssertNil(finished)
        let entries = try CleanJournal(root: CleanStore(base: fixture.support).open(create: false)).read()
        XCTAssertEqual(entries.map(\.kind), [.advancedIntent, .advancedSucceeded, .advancedIntent, .advancedSucceeded])
    }

    func testInterruptedPreferenceIntentReconcilesAgainstObservedValue() async throws {
        let fixture = try CleanFixture()
        let key = CleanPreferenceKey.dockAutohide
        let undo = CleanPhase2Undo.preference(key, prior: .absent, expected: .on)
        let executor = fixture.executor()
        do {
            _ = try await executor.execute { journal in
                _ = try journal.recordIntent(.preference(key, prior: .absent, next: .on), recovery: undo)
                throw CleanExecutor.Interrupted()
            }
            XCTFail("Expected interrupted operation.")
        } catch is CleanExecutor.Interrupted {}
        let preferences = PreferenceFixture(.on)
        let restarted = fixture.executor()
        _ = try await CleanPreferences(store: preferences, executor: restarted).apply(key, expected: .on, enabled: true)
        let record = try await restarted.preferenceUndo()
        XCTAssertEqual(record, undo)
    }

    func testSummaryIsPrivateFreshStaleAndRefusesSymbolicLink() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let clean = directory.appendingPathComponent("Clean")
        try FileManager.default.createDirectory(at: clean, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let now = Date()
        let stored = CleanPhase2Summary.Observation(area: .security, observedAt: now, coverage: .partial,
                                                    reviewedCount: 3, flaggedCount: 1)
        XCTAssertEqual(CleanPhase2Summary.read(.security, in: directory).status, .noReview)
        try CleanPhase2Summary(observations: [stored]).publish(in: directory)
        XCTAssertEqual(CleanPhase2Summary.read(.security, in: directory, now: now).status, .partial)
        let stale = CleanPhase2Summary.read(.security, in: directory, maxAge: 30, now: now.addingTimeInterval(45))
        XCTAssertEqual(stale.status, .stale)
        XCTAssertEqual(stale.observation?.flaggedCount, 1)
        let file = clean.appendingPathComponent("phase2-review-summary.json")
        let copy = directory.appendingPathComponent("copy")
        try FileManager.default.moveItem(at: file, to: copy)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: copy)
        XCTAssertEqual(CleanPhase2Summary.read(.security, in: directory).status, .unavailable)
    }

    func testScopeKeepsProtectedRootsAndExactDuplicatesDistinguishInodes() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("copy-a.txt")
        let b = folder.appendingPathComponent("copy-b.txt")
        let hardlink = folder.appendingPathComponent("copy-c.txt")
        let different = folder.appendingPathComponent("different.txt")
        try Data("abc".utf8).write(to: a)
        try Data("abc".utf8).write(to: b)
        try Data("xyz".utf8).write(to: different)
        try FileManager.default.linkItem(at: b, to: hardlink)
        let reviewed = try CleanScopedStorage.scan(folder, home: home)
        let groups = try CleanDuplicateSearch.exact(in: reviewed)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].copies.count, 1)
        XCTAssertThrowsError(try CleanScopedStorage.scan(home.appendingPathComponent("Documents"), home: home))
        XCTAssertThrowsError(try CleanProviderRead.metadata(for: home.appendingPathComponent("Library/Mobile Documents"),
                                                           providerConfirmed: true, home: home))
    }

    func testUpdateFeedNeedsApprovedOriginAndHonorsChannel() throws {
        let url = try XCTUnwrap(URL(string: "https://vendor.example/appcast.xml"))
        let source = try XCTUnwrap(CleanUpdateSource(approvedHTTPS: url, installedBuild: "2.0"))
        let xml = Data("""
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><sparkle:version>2.2</sparkle:version></item>
        <item><sparkle:version>99</sparkle:version><sparkle:channel>beta</sparkle:channel></item>
        </channel></rss>
        """.utf8)
        let result = try XCTUnwrap(CleanUpdateInventory.parse(xml, finalURL: url, source: source))
        XCTAssertEqual(result.offeredBuild, "2.2")
        XCTAssertTrue(result.hasUpdate)
        XCTAssertThrowsError(try CleanUpdateInventory.parse(xml, finalURL: URL(string: "https://elsewhere.example/")!,
                                                           source: source))
    }

    func testDiagnosticArgsRejectUnqualifiedVolumeAndListenerParserOmitsAddresses() throws {
        XCTAssertThrowsError(try CleanDiagnosticCommand.verifyVolume("disk2; ignored").invocation())
        XCTAssertEqual(try CleanDiagnosticCommand.verifyVolume("disk2s1").invocation().1, ["verifyVolume", "disk2s1"])
        let details = Data("p999\ncExample\nn127.0.0.1:1234\nn[::1]:1234\n".utf8)
        XCTAssertEqual(CleanDiagnostics.parseListeners(details), [CleanTCPListener(pid: 999, port: 1234)])
    }

    private func scratch() throws -> URL {
        // The system temp folder sits under the /var -> /private/var alias, and
        // standardizedFileURL strips /private, which the no-symlink guard rejects.
        // Use a fixture root inside the package's .build folder instead (no aliases).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/clean-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = root.appendingPathComponent("CleanFixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        return fixture
    }

    private func process(pid: Int32 = 42, start: UInt64 = 9, owner: UInt32 = 501, excluded: Bool = false) -> CleanProcessRecord {
        .init(id: .init(pid: pid, startSeconds: start, startMicroseconds: 0), owner: owner, name: "Fixture",
              bytes: 100, memoryKind: .physicalFootprint, isUserApplication: true,
              isRegisteredIndependentLeaf: true, isExcluded: excluded, isStopped: false)
    }

    private func selection() -> CleanBrowserSelection {
        .init(browser: .chrome, profileID: UUID(), data: .history, previewID: UUID())
    }

    private func requireError(expected: CleanPhase2Error, file: StaticString = #filePath, line: UInt = #line,
                              _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected refusal", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CleanPhase2Error, expected, file: file, line: line)
        }
    }
}

private final class JournalFixture: CleanPhase2Journal, @unchecked Sendable {
    var records: [CleanPhase2Mutation] = []
    var recovery: [CleanPhase2Undo?] = []
    var failIntent = false

    func recordIntent(_ intent: CleanPhase2Mutation, recovery: CleanPhase2Undo?) throws -> UUID {
        if failIntent { throw CleanPhase2Error.unavailable }
        records.append(intent)
        self.recovery.append(recovery)
        return UUID()
    }

    func recordOutcome(_ outcome: CleanPhase2JournalOutcome, for action: UUID) throws {}
}

private actor TestSerialization {
    func run(_ journal: JournalFixture,
             _ operation: @Sendable (any CleanPhase2Journal) throws -> CleanPhase2ActionResult) throws
        -> CleanPhase2ActionResult { try operation(journal) }
}

private struct ExecutorFixture: CleanPhase2Executor {
    let journal = JournalFixture()
    private let serialization = TestSerialization()

    func execute(_ operation: @escaping @Sendable (any CleanPhase2Journal) throws -> CleanPhase2ActionResult)
        async throws -> CleanPhase2ActionResult { try await serialization.run(journal, operation) }
}

private final class ProcessFixture: CleanProcessBackend, @unchecked Sendable {
    var record: CleanProcessRecord?
    var controls: [CleanProcessControl] = []
    var refusesQuit = false

    func lookup(_ pid: Int32) -> CleanProcessRecord? { record?.id.pid == pid ? record : nil }

    func perform(_ control: CleanProcessControl, on target: CleanProcessID) throws {
        controls.append(control)
        if control == .quit {
            if refusesQuit { throw CleanPhase2Error.verificationFailed }
            record = nil
        } else if let row = record {
            record = .init(id: row.id, owner: row.owner, name: row.name, bytes: row.bytes, memoryKind: row.memoryKind,
                           isUserApplication: row.isUserApplication, isRegisteredIndependentLeaf: row.isRegisteredIndependentLeaf,
                           isExcluded: row.isExcluded, isStopped: control == .pause)
        }
    }
}

private final class BrowserAccessFixture: CleanBrowserOfflineAccess {
    let backup = UUID()
    var applyCount = 0
    var closeCount = 0
    var policyError: CleanPhase2Error?

    func checkSelectionAndPolicy() throws { if let policyError { throw policyError } }
    func prepareRecovery(using journal: any CleanPhase2Journal) throws -> CleanPhase2Undo? { .browserBackup(backup) }
    func applyAndVerify(using journal: any CleanPhase2Journal) throws -> Int { applyCount += 1; return 3 }
    func close() { closeCount += 1 }
}

private final class BrowserFixture: CleanBrowserBackend, @unchecked Sendable {
    var states: [CleanBrowserState] = [.closed]
    var acquisitions = 0
    var rejectLock = false
    let access = BrowserAccessFixture()

    func state(of browser: CleanBrowser) -> CleanBrowserState { states.count > 1 ? states.removeFirst() : states[0] }
    func acquireVerifiedOfflineAccess(_ selection: CleanBrowserSelection) throws -> any CleanBrowserOfflineAccess {
        if rejectLock { throw CleanPhase2Error.busy }
        acquisitions += 1
        return access
    }
}

private final class PreferenceFixture: CleanPreferenceStore, @unchecked Sendable {
    var value: CleanPreferenceValue
    init(_ value: CleanPreferenceValue) { self.value = value }
    func value(for key: CleanPreferenceKey) throws -> CleanPreferenceValue { value }
    func set(_ value: CleanPreferenceValue, for key: CleanPreferenceKey) throws { self.value = value }
}

private struct DiagnosticFixture: CleanDiagnosticRunner {
    func run(_ command: CleanDiagnosticCommand, timeout: TimeInterval, maxBytes: Int) -> CleanDiagnosticOutput {
        .init(state: .unavailable)
    }
}

private struct SecurityFixture: CleanSecurityInventory {
    func items() -> (records: [CleanSecurityItem], incomplete: Bool) { ([], false) }
}
