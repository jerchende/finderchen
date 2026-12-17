import FinderchenKit
import Foundation

/// What a window says after a job of any kind, in one place: one message for the status bar with what was done
/// and what stayed, and a sheet only for a failure that never was a question. A failure the user answered with
/// cancel was shown already and is not shown again.
struct JobEnd {
    var status: String?
    var sheet: DialogContent?

    init(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) {
        var parts: [String] = []
        if let done = Self.done(kind, requested: requested, outcome: outcome) {
            parts.append(outcome.isCancelled ? "\(Strings.cancelledSoFar) \(done)" : done)
        }
        if !outcome.skipped.isEmpty { parts.append(Strings.skipped(outcome.skipped)) }
        if !outcome.keptOriginals.isEmpty { parts.append(Strings.keptOriginals(outcome.keptOriginals)) }
        status = parts.isEmpty ? nil : parts.joined(separator: " ")
        if let failure = outcome.failure, !outcome.isCancelled {
            sheet = Self.sheet(for: failure, kind: kind, outcome: outcome)
        }
    }

    /// What happened, or `nil` for nothing (and for undo, whose result the selection shows).
    private static func done(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) -> String? {
        switch kind {
        case .trash:
            let trashed = trashedItems(requested: requested, outcome: outcome)
            var parts: [String] = []
            if !trashed.isEmpty { parts.append(Strings.trashed(trashed)) }
            // Without a failure or a cancel, everything that was neither trashed nor skipped was deleted for good.
            if !outcome.isCancelled, outcome.failure == nil {
                let deleted = requested.count - trashed.count - outcome.skipped.count
                if deleted > 0 { parts.append(Strings.deletedForGood(deleted)) }
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        case let .transfer(transfer):
            let placed = outcome.placed.filter { transfer == .copy || !requested.contains($0) }
            guard !placed.isEmpty else { return nil }
            switch transfer {
            case .copy: return Strings.copied(placed)
            case .move: return Strings.moved(placed)
            case .receive: return Strings.received(placed)
            }
        case .undo, .newFolder:
            return nil
        }
    }

    /// The items that went to the Trash: the originals its undo steps name, else as many of the requested ones.
    private static func trashedItems(requested: [URL], outcome: OperationOutcome) -> [URL] {
        let originals = outcome.undo.compactMap { step -> URL? in
            if case let .moveBack(_, original, _, _) = step { return original }
            return nil
        }
        if originals.count == outcome.undo.count { return originals }
        let remaining = requested.filter { !outcome.skipped.contains($0) }
        return Array(remaining.prefix(outcome.undo.count))
    }

    private static func sheet(for failure: FileFailure, kind: JobKind, outcome: OperationOutcome) -> DialogContent {
        switch kind {
        case let .undo(action):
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
