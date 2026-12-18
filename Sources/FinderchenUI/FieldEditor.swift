import AppKit

/// The field editor of a browser window. While a field is not editable (a rename waits for its answer), a key
/// that would change the text is refused through the app's one place for sounds, `Sound`, not through the beep
/// NSTextView plays itself: the user hears the same one sound per refused key, and tests hear nothing and can count
/// it. Commands still go to the field's delegate first, which takes Return, Tab and Esc while it waits.
final class FieldEditor: NSTextView {
    override func keyDown(with event: NSEvent) {
        guard !isEditable else {
            super.keyDown(with: event)
            return
        }
        // Not through super: a text view that is not editable answers typed text with its own NSBeep.
        interpretKeyEvents([event])
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isEditable else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        Sound.beep()
    }

    /// The delegate first, as NSTextView does; then the responder chain. A command nobody takes, or one that would
    /// change a text that is not editable, is refused through `Sound` instead of AppKit's own beep.
    override func doCommand(by selector: Selector) {
        if let delegate = delegate as? NSTextViewDelegate, delegate.textView?(self, doCommandBy: selector) == true { return }
        if !isEditable && Self.changesText(selector) {
            Sound.beep()
            return
        }
        if !tryToPerform(selector, with: nil) { Sound.beep() }
    }

    /// The commands that would change the text: deleting, inserting, moving text around, changing case.
    private static func changesText(_ selector: Selector) -> Bool {
        let name = NSStringFromSelector(selector)
        return ["delete", "insert", "yank", "transpose", "capitalize", "lowercase", "uppercase", "paste", "cut"]
            .contains { name.hasPrefix($0) }
    }
}
