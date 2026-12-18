import Foundation

/// Selecting what an operation placed, once a load shows it.
extension FolderModel {
    /// Selects `names` with the first load started after this call that finishes and holds at least one of them:
    /// what is shown of them is selected, the rest is given up. A load already running at the call counts only
    /// when it holds them all. Any selection by the user, typing in the filter and any change of folder drop the
    /// wish.
    public func select(whenShown names: Set<String>) {
        pendingSelection = names.isEmpty ? nil : (names, loadToken)
    }

    /// Whether a wish of `select(whenShown:)` is still waiting for the load that holds its names.
    public var hasSelectionWish: Bool { pendingSelection != nil }

    /// Grows with every load whose rows are committed: rows shown under a larger number were read later.
    public var shownLoad: Int { committingLoad }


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
