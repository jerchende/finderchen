import AppKit

/// Source list table: a click acts on what was pressed, and the keyboard focus goes back to the
/// owner afterwards.
final class SidebarTableView: NSTableView {
    /// The mouse went down on a row (-1 for none), before the table does its own tracking.
    var onPress: ((Int) -> Void)?
    /// The mouse went up without a drag; `releasedOn` is the row under the pointer then.
    var onClick: ((_ releasedOn: Int, NSEvent.ModifierFlags) -> Void)?
    /// The press is over, whatever came of it.
    var onTrackingEnd: (() -> Void)?
    var menuProvider: ((Int) -> NSMenu?)?
    var returnFocus: (() -> Void)?
    private(set) var isTracking = false
    var didDrag = false

    override func mouseDown(with event: NSEvent) {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        let hadFocus = window?.firstResponder === self
        isTracking = true
        didDrag = false
        onPress?(row)
        super.mouseDown(with: event)
        isTracking = false
        if !hadFocus { returnFocus?() }
        if row >= 0, !didDrag { onClick?(releaseRow(), event.modifierFlags) }
        onTrackingEnd?()
    }

    /// Where the pointer is when the press ends, in window coordinates. Tests set this.
    var releasePoint: (() -> NSPoint)?

    private func releaseRow() -> Int {
        let point = releasePoint?() ?? window?.mouseLocationOutsideOfEventStream ?? .zero
        return row(at: convert(point, from: nil))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        return row >= 0 ? menuProvider?(row) : nil
    }
}
