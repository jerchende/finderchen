import Foundation

/// Selecting what an operation placed, once a load shows it.
extension FolderModel {
    /// Selects `names` (row keys) with the first load started after this call that finishes and holds at least one
    /// of them: what is shown of them is selected, the rest is given up. A load already running at the call counts
    /// only when it holds them all. Any selection by the user, typing in the filter and any change of folder drop the
    /// wish.
    ///
    /// While searching, the folders of the keys are read again at once; once the hits shown come from that read
    /// (whatever other reads still wait), what is shown of the keys is selected, and when none is (a hit that no
    /// longer matches its new name left the list), the wish is given up and nothing is selected. A new search text,
    /// the end of the search and any selection by the user drop the wish too.
    public func select(whenShown names: Set<String>) {
        guard search != nil else {
            pendingSelection = names.isEmpty ? nil : (names, loadToken)
            return
        }
        guard !names.isEmpty else {
            pendingSelection = nil
            return
        }
        let folders = Set(names.map { SearchResults.parts($0).dropLast().joined(separator: "/") })
        pendingSelection = (names, request(reading: Array(folders)))
    }

    /// The number of the read started last; for `hasRead(after:)`.
    public var newestRead: Int { loadToken }

    /// Whether a read started after the one with this number has ended.
    public func hasRead(after read: Int) -> Bool { endedLoad > read }

    /// Whether a wish of `select(whenShown:)` is still waiting for the load that holds its names.
    public var hasSelectionWish: Bool { pendingSelection != nil }

    /// Drops the wish of `select(whenShown:)` only while it is still the one for `names`: a wish made since by
    /// someone else stays.
    public func withdrawSelectionWish(_ names: Set<String>) {
        if pendingSelection?.names == names { pendingSelection = nil }
    }

    /// Grows whenever the rows shown come from a later read: a load of the folder whose rows are committed, and the
    /// start and the end of a search. Rows shown under a larger number were read later. While searching,
    /// `showsRead(of:)` tells when the hits show a read the window asked for.
    public var shownLoad: Int { shownReads }

    /// After a load of the current folder has committed its rows.
    func applyPendingSelection(raw: [FileItem]) {
        guard let (names, after) = pendingSelection else { return }
        let present = names.intersection(raw.map(\.name))
        let startedAfter = committingLoad > after
        guard startedAfter ? !present.isEmpty : present == names else { return }
        pendingSelection = nil
        let shown = names.intersection(rows.map(\.name))
        if !shown.isEmpty { storedSelection = shown }
    }
}
