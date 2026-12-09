import Darwin
import Foundation

extension CleanExecutor: CleanPhase2Executor {
    public func execute(_ operation: @escaping @Sendable (any CleanPhase2Journal) throws -> CleanPhase2ActionResult)
        async throws -> CleanPhase2ActionResult {
        try Task.checkCancellation()
        return try store.locked { root in
            let journal = CleanJournal(root: root)
            let entries = try journal.read()
            guard CleanJournal.active(entries).allSatisfy({ $0.kind == .trashed }) else {
                throw CleanPhase2Error.pending
            }
            try journal.rotateIfNeeded(entries)
            try Task.checkCancellation()
            return try operation(CleanAdvancedJournal(journal: journal, allowed: { self.allowsAdvanced($0) }))
        }
    }

    public func preferenceUndo() throws -> CleanPhase2Undo? {
        let root: CleanDirectory
        do { root = try store.open(create: false) }
        catch CleanFailure.io(ENOENT) { return nil }
        let entries = CleanJournal.latestAdvanced(try CleanJournal(root: root).read())
        return CleanJournal.reversibleAdvanced(entries).compactMap { entry in
            guard case .preference = entry.advancedUndo else { return nil }
            return entry.advancedUndo
        }.first
    }
}

private struct CleanAdvancedJournal: CleanPhase2Journal {
    let journal: CleanJournal
    let allowed: @Sendable (CleanPhase2Mutation) -> Bool

    func reconcilePreference(_ key: CleanPreferenceKey, observed: CleanPreferenceValue) throws {
        for entry in try pending() {
            guard let mutation = entry.advancedMutation,
                  case .preference(key, let prior, let next) = mutation else { continue }
            guard allowed(mutation) else { throw CleanPhase2Error.unavailable }
            if observed == prior {
                try recordOutcome(.failed, for: entry.transaction)
            } else if observed == next {
                try recordOutcome(.succeeded(.init(changedCount: 1, undo: entry.advancedUndo)), for: entry.transaction)
            } else {
                throw CleanPhase2Error.pending
            }
        }
    }

    func recordIntent(_ intent: CleanPhase2Mutation, recovery: CleanPhase2Undo?) throws -> UUID {
        try Task.checkCancellation()
        guard allowed(intent) else { throw CleanPhase2Error.unavailable }
        guard try !pending().contains(where: { $0.advancedMutation?.sameSubject(as: intent) == true }) else {
            throw CleanPhase2Error.pending
        }
        let id = UUID()
        try journal.append(.init(.advancedIntent, transaction: id, authorization: "foreground_advanced_action",
                                 advancedMutation: intent, advancedUndo: recovery))
        return id
    }

    func recordOutcome(_ outcome: CleanPhase2JournalOutcome, for action: UUID) throws {
        guard let entry = try pending().first(where: { $0.transaction == action }),
              let intent = entry.advancedMutation, allowed(intent) else { throw CleanPhase2Error.ineligible }
        let kind: CleanActionKind
        let count: Int?
        let undo: CleanPhase2Undo?
        switch outcome {
        case .succeeded(let result):
            kind = .advancedSucceeded
            count = result.changedCount
            undo = result.undo
        case .failed:
            kind = .advancedFailed
            count = nil
            undo = nil
        case .pending:
            kind = .advancedPending
            count = nil
            undo = entry.advancedUndo
        }
        try journal.append(.init(kind, transaction: action, advancedMutation: intent,
                                 advancedUndo: undo, advancedCount: count))
    }

    private func pending() throws -> [CleanJournalEntry] {
        CleanJournal.latestAdvanced(try journal.read()).filter {
            $0.kind == .advancedIntent || $0.kind == .advancedPending
        }
    }
}

private extension CleanPhase2Mutation {
    func sameSubject(as other: Self) -> Bool {
        switch (self, other) {
        case (.preference(let left, _, _), .preference(let right, _, _)): return left == right
        case (.process(let left, _), .process(let right, _)): return left == right
        case (.browser(let left), .browser(let right)): return left.browser == right.browser
        default: return false
        }
    }
}
