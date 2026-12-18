import AppKit

/// Says at the rename field why a rename was refused while the field stays open. Tests put a recorder in its
/// place, so that no popover reaches the screen.
@MainActor
protocol RenameBubble: AnyObject {
    /// Shows `text` pointing at `field`, or replaces the text of the one shown. The field keeps the focus. False
    /// when it could not be shown (the window is not on screen): the caller says it elsewhere.
    func show(_ text: String, at field: NSView) -> Bool
    func close()
    var isShown: Bool { get }
}

/// A small popover under the field. It never becomes key: it holds only a label, and closing is ours
/// (`applicationDefined`), so a click elsewhere goes on to its target as usual.
@MainActor
final class PopoverBubble: RenameBubble {
    /// Internal for tests: a real one is never shown there.
    var popover: NSPopover?

    var isShown: Bool { popover?.isShown == true }

    func show(_ text: String, at field: NSView) -> Bool {
        // Closed first, also when nothing new can show: an old reason never stays next to a new one.
        close()
        // A field in a window that is not on screen has nowhere to point.
        guard field.window?.isVisible == true else { return false }
        let label = NSTextField(wrappingLabelWithString: text)
        label.preferredMaxLayoutWidth = 280
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])
        let controller = NSViewController()
        controller.view = content
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentSize = content.fittingSize
        let focus = field.window?.firstResponder
        popover.show(relativeTo: field.bounds, of: field, preferredEdge: .maxY)
        // Should the popover have taken the focus after all, it goes back to where the typing is.
        if let focus, let window = field.window, window.firstResponder !== focus { window.makeFirstResponder(focus) }
        self.popover = popover
        return true
    }

    func close() {
        popover?.close()
        popover = nil
    }
}
