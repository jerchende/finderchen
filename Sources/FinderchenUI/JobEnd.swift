import FinderchenKit
import Foundation

/// What a window says after a job of any kind, in one place: one message for the status bar with what was done
/// and what stayed, and a sheet only for a failure that never was a question. A failure the user answered with
/// cancel was shown already and is not shown again.
struct JobEnd {
    var status: String?
    var sheet: DialogContent?
    /// The end names something not done, so the message waits to be seen.
    var stays = false

    init(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) {
        var parts: [String] = []
        if let done = Self.done(kind, requested: requested, outcome: outcome) {
            parts.append(outcome.isCancelled ? "\(Strings.cancelledSoFar) \(done)" : done)
        }
        if !outcome.vanished.isEmpty { parts.append(Strings.vanished(outcome.vanished)) }
        let finderLeft = outcome.finder.map(Self.left) ?? []
        parts += finderLeft
        // What a reception skipped did not stay where it was: the window says what became of it.
        if !outcome.skipped.isEmpty, kind != .transfer(.receive) { parts.append(Strings.skipped(outcome.skipped)) }
        if !outcome.keptOriginals.isEmpty { parts.append(Strings.keptOriginals(outcome.keptOriginals)) }
        status = parts.isEmpty ? nil : parts.joined(separator: " ")
        stays = status != nil
            && (outcome.isCancelled || !outcome.vanished.isEmpty || !outcome.skipped.isEmpty || !outcome.keptOriginals.isEmpty
                || !finderLeft.isEmpty)
        if let failure = outcome.failure, !outcome.isCancelled {
            sheet = Self.sheet(for: failure, kind: kind, outcome: outcome)
        }
    }

    /// What happened, or `nil` for nothing. An undo says so only when it took back everything.
    private static func done(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) -> String? {
        switch kind {
        case .trash:
            var parts: [String] = []
            if !outcome.trashed.isEmpty {
                // ⌘Z only brings back what has a step for it.
                parts.append(Strings.trashed(outcome.trashed, undoable: outcome.undo.count >= outcome.trashed.count))
            }
            if let finder = outcome.finder, !finder.trashed.isEmpty {
                parts.append(Strings.trashedByFinder(finder.trashed, alone: outcome.trashed.isEmpty))
            }
            if !outcome.deletedForGood.isEmpty { parts.append(Strings.deletedForGood(outcome.deletedForGood.count)) }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        case let .transfer(transfer):
            let placed = outcome.placed.filter { transfer == .copy || !requested.contains($0) }
            guard !placed.isEmpty else { return nil }
            switch transfer {
            case .copy: return Strings.copied(placed)
            case .move: return Strings.moved(placed)
            case .receive: return Strings.received(placed)
            }
        case .undo:
            // What the center really took back, never the menu title at the key press.
            guard let action = outcome.undone, !outcome.isCancelled, outcome.failure == nil else { return nil }
            return Strings.undone(action)
        case .newFolder:
            return nil
        }
    }

    /// What the Finder left where it was, by what it answered; never a dialog, the system's prompts were the question.
    private static func left(_ handOver: FinderHandOver) -> [String] {
        var parts: [String] = []
        if !handOver.stayed.isEmpty {
            switch handOver.reply {
            case nil: parts.append(Strings.notHandedToFinder(handOver.stayed))
            case .cancelled: parts.append(Strings.releaseCancelled(handOver.stayed))
            case .notAllowed: parts.append(Strings.finderNotAllowed(handOver.stayed))
            case .timedOut: parts.append(Strings.finderTimedOut(handOver.stayed))
            case .notRunning: parts.append(Strings.finderNotRunning(handOver.stayed))
            case .done: parts.append(Strings.finderFailed(handOver.stayed, reason: nil))
            case let .failed(code, text): parts.append(Strings.finderFailed(handOver.stayed, code: code, reason: text))
            }
        }
        if !handOver.replaced.isEmpty { parts.append(Strings.replacedDuringFinder(handOver.replaced)) }
        if !handOver.changed.isEmpty { parts.append(Strings.changedBeforeFinder(handOver.changed)) }
        return parts
    }

    private static func sheet(for failure: FileFailure, kind: JobKind, outcome: OperationOutcome) -> DialogContent {
        // The volume is being ejected: nothing was touched, the sentence says all.
        if case .ejecting = failure.reason { return .notice(Strings.message(for: failure)) }
        switch kind {
        case .undo:
            guard let action = outcome.undone else { return .notice(Strings.message(for: failure)) }
            let partly = !outcome.moved.isEmpty || !outcome.placed.isEmpty
            var detail = Strings.message(for: failure)
            if outcome.undoGivenUp { detail += " " + Strings.undoGivenUp }
            return .notice(Strings.undoRefused(action, partly: partly), detail: detail)
        case .newFolder:
            return .notice(Strings.newFolderFailed, detail: Strings.message(for: failure))
        case .trash, .transfer:
            return .notice(Strings.message(for: failure))
        }
    }
}
