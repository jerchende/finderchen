import Foundation

/// Selecting what an operation placed, once a load shows it.
extension FolderModel {
    /// Selects `names` with the next load that has them all. Names that exist but stay out of the rows (hidden,
    /// or not matching the filter) do not block: what is shown of them is taken, if anything. Any selection by
    /// the user and any change of folder drops the wish.
    public func select(whenShown names: Set<String>) {
        pendingSelection = names.isEmpty ? nil : names
    }

    /// After a load of the current folder: takes the wish once every name lies in the folder.
    func applyPendingSelection(raw: [FileItem]) {
        guard let names = pendingSelection else { return }
        let present = Set(raw.map(\.name))
        guard names.isSubset(of: present) else { return }
        pendingSelection = nil
        let shown = names.intersection(rows.map(\.name))
        if !shown.isEmpty { storedSelection = shown }
    }
}
