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

    private init() {}

    init(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) {
        if kind == .pack || kind == .unpack {
            self = Self.archives(kind, requested: requested, outcome: outcome)
            return
        }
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
        case .newFolder, .pack, .unpack:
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
        case .trash, .transfer, .pack, .unpack:
            return .notice(Strings.message(for: failure))
        }
    }

    // MARK: - Packing and unpacking

    /// The archives that go to the default program: those the app cannot unpack (encrypted, or packed another way).
    /// Never after a cancel: the user wants nothing more to happen then.
    static func opened(by outcome: OperationOutcome) -> [URL] {
        outcome.isCancelled ? [] : outcome.archiveRefusals.filter(\.reason.opensByDefault).map(\.archive)
    }

    /// One report for the whole job: the status line has what was done, what was left and what was not reached; a
    /// sheet has the reasons, and is one sheet however many archives it is about.
    private static func archives(_ kind: JobKind, requested: [URL], outcome: OperationOutcome) -> JobEnd {
        var end = JobEnd()
        let packing = kind == .pack
        let openedPaths = Set(opened(by: outcome).map(\.path))
        let opened = outcome.archiveRefusals.filter { openedPaths.contains($0.archive.path) }
        let refused = outcome.archiveRefusals.filter { !openedPaths.contains($0.archive.path) }
        let undoable = outcome.undo.count >= outcome.placed.count
        var parts: [String] = []
        var done: String?
        if packing {
            if let archive = outcome.placed.first {
                let skipped = Set(outcome.skipped.map(\.path))
                done = Strings.packed(archive: archive, items: requested.filter { !skipped.contains($0.path) }, undoable: undoable)
            }
        } else if !outcome.placed.isEmpty {
            done = Strings.unpacked(outcome.placed, undoable: undoable)
        }
        if let done { parts.append(outcome.isCancelled ? "\(Strings.cancelledSoFar) \(done)" : done) }
        if !opened.isEmpty { parts.append(Strings.openedByDefault(opened)) }
        if !outcome.skipped.isEmpty {
            parts.append(
                packing
                    ? Strings.packSkipped(outcome.skipped, archiveMade: !outcome.placed.isEmpty)
                    : Strings.archivesSkipped(outcome.skipped))
        }
        if !refused.isEmpty { parts.append(Strings.archivesRefused(refused.map(\.archive))) }
        if !outcome.notUnpacked.isEmpty { parts.append(Strings.notUnpacked(outcome.notUnpacked)) }
        if !outcome.leftovers.isEmpty { parts.append(Strings.leftovers(outcome.leftovers)) }
        if outcome.isCancelled, done == nil, !parts.isEmpty { parts.insert(Strings.cancelledFirst, at: 0) }
        end.status = parts.isEmpty ? nil : parts.joined(separator: " ")
        end.stays = end.status != nil
            && (outcome.isCancelled || !opened.isEmpty || !outcome.skipped.isEmpty || !refused.isEmpty
                || !outcome.notUnpacked.isEmpty || !outcome.leftovers.isEmpty)
        end.sheet = archiveSheet(
            kind, requested: requested, outcome: outcome, refused: refused)
        return end
    }

    /// A failure that was not a question, and refusals, in one sheet.
    private static func archiveSheet(
        _ kind: JobKind, requested: [URL], outcome: OperationOutcome, refused: [ArchiveRefusal]
    ) -> DialogContent? {
        let packing = kind == .pack
        var title: String?
        var lines: [String] = []
        if let failure = outcome.failure, !outcome.isCancelled {
            if case .ejecting = failure.reason { return .notice(Strings.message(for: failure)) }
            title = Strings.archiveMessage(failure, role: role(of: failure, packing: packing, requested: requested), packing: packing)
            if !refused.isEmpty { lines += [Strings.alsoNotUnpacked] + Strings.refusalLines(refused) }
        } else if !refused.isEmpty {
            title = Strings.refusalTitle(refused)
            lines += refused.count == 1 ? [Strings.refusalReason(refused[0].reason)] : Strings.refusalLines(refused)
        }
        guard let title else { return nil }
        if packing {
            if !outcome.skipped.isEmpty { lines.append(Strings.packSkipped(outcome.skipped, archiveMade: !outcome.placed.isEmpty)) }
        } else {
            if !outcome.placed.isEmpty { lines.append(Strings.alsoUnpacked(outcome.placed)) }
            if !outcome.notUnpacked.isEmpty { lines.append(Strings.notUnpacked(outcome.notUnpacked)) }
        }
        return .notice(title, detail: lines.isEmpty ? nil : lines.joined(separator: "\n"))
    }

    /// What a failure is about: found by where its item lies, since a failure carries only an address.
    private static func role(of failure: FileFailure, packing: Bool, requested: [URL]) -> Strings.ArchiveRole {
        let path = failure.url.path
        let folders = Set(requested.map { $0.deletingLastPathComponent().path })
        if packing {
            if folders.contains(path) { return .folder }
            return requested.contains { path == $0.path || path.hasPrefix($0.path + "/") } ? .source : .made
        }
        if requested.contains(where: { $0.path == path }) { return .archive }
        return folders.contains(path) ? .folder : .made
    }
}

extension ArchiveRefusal.Reason {
    /// The archive is for another program: finderchen does not read encrypted data or other ways of packing.
    var opensByDefault: Bool { self == .encrypted || self == .unsupportedMethod }
}
