import AppKit

/// The field in the title bar in which the search text is typed. It tells the window of every change of the text,
/// of Esc, and of ↓ or Return (the user wants to go to the hits); it never decides anything itself.
final class SearchField: NSSearchField, NSSearchFieldDelegate {
    /// The text changed by typing, by the clear button or by `append`.
    var onChange: ((String) -> Void)?
    /// Esc.
    var onEnd: (() -> Void)?
    /// ↓ or Return.
    var onMoveToList: (() -> Void)?

    /// The text the window was told last, so that a change is told once however many ways report it.
    private var reported = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        delegate = self
        sendsSearchStringImmediately = true
        sendsWholeSearchString = false
        placeholderString = Strings.searchField
        setAccessibilityLabel(Strings.searchField)
        focusRingType = .default
        target = self
        action = #selector(edited)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func edited() { report() }

    private func report() {
        guard stringValue != reported else { return }
        reported = stringValue
        onChange?(stringValue)
    }

    /// Sets the text without telling the window (it is closing or clearing the field).
    func reset(to text: String = "") {
        stringValue = text
        reported = text
    }

    /// Puts `text` after the text, tells the window, and puts the caret behind it.
    func append(_ text: String) { replace(with: stringValue + text) }

    /// Replaces the text, tells the window, and puts the caret behind it when the field is being edited.
    func replace(with text: String) {
        stringValue = text
        if let editor = currentEditor() { editor.selectedRange = NSRange(location: text.utf16.count, length: 0) }
        report()
    }

    func controlTextDidChange(_ notification: Notification) { report() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            onEnd?()
            return true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertNewline(_:)):
            onMoveToList?()
            return true
        default:
            return false
        }
    }

    /// The bar around the field sits in the title bar, where a press would move the window.
    override var mouseDownCanMoveWindow: Bool { false }
}
