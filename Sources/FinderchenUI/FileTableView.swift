import AppKit

/// The table of the file list. It hands typing and special keys to its controller and
/// leaves everything else (arrows, Page Up/Down, Command shortcuts) to the system.
final class FileTableView: NSTableView, NSTextInputClient {
    enum Key {
        case backspace, escape, space, enter, home, end, other
    }

    /// Characters typed without Command or Control, including umlauts and Option characters.
    var onText: ((String) -> Void)?
    /// Keys the list handles itself; return false to give the key to the system.
    var onKey: ((Key, NSEvent) -> Bool)?
    /// An arrow, Page Up/Down or other navigation key was pressed.
    var onNavigation: (() -> Void)?
    var onMouseDown: ((NSEvent) -> Void)?
    /// The context menu for a row, -1 for empty space.
    var menuProvider: ((Int) -> NSMenu?)?

    /// A view over the rows (the field that renames) that has to stay on top while the table makes row views.
    weak var topmost: NSView?
    /// How often the table was laid out; tests check that progress in the status bar costs none.
    private(set) var layoutCount = 0

    override func layout() {
        layoutCount += 1
        super.layout()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard let topmost, subview !== topmost, topmost.superview === self, subviews.last !== topmost else { return }
        sortSubviews({ first, second, context in
            let top = Unmanaged<NSView>.fromOpaque(context!).takeUnretainedValue()
            if first === top { return .orderedDescending }
            if second === top { return .orderedAscending }
            return .orderedSame
        }, context: Unmanaged.passUnretained(topmost).toOpaque())
    }

    private var marked: NSAttributedString?
    private var textArrived = false

    override var acceptsFirstResponder: Bool { true }

    /// Where the drop that is hovering goes, as the list last set it: -1 for the whole list.
    private(set) var dropTarget: (row: Int, operation: NSTableView.DropOperation)?

    override func setDropRow(_ row: Int, dropOperation: NSTableView.DropOperation) {
        dropTarget = (row, dropOperation)
        super.setDropRow(row, dropOperation: dropOperation)
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(row(at: convert(event.locationInWindow, from: nil)))
    }

    // MARK: - Keys

    static func key(for event: NSEvent) -> Key {
        switch event.keyCode {
        case 51: .backspace
        case 53: .escape
        case 49: .space
        case 36, 76: .enter
        case 115: .home
        case 119: .end
        default: .other
        }
    }

    /// Arrows, Page Up/Down, Tab, forward delete and function keys.
    private static func isNavigationKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 123...126, 116, 121, 48, 117: return true
        default: break
        }
        guard let first = event.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
        return (0xF700...0xF8FF).contains(first.value)
    }

    static func isPrintable(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            scalar.properties.generalCategory != .control && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }

    /// A command from a key that nobody in the responder chain takes is refused through `Sound`, not through the
    /// beep of NSResponder: the same one sound for the user, none in tests.
    override func doCommand(by selector: Selector) {
        if !tryToPerform(selector, with: nil) { Sound.beep() }
    }

    override func keyDown(with event: NSEvent) {
        if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            super.keyDown(with: event)
            return
        }
        let key = Self.key(for: event)
        if marked == nil {
            if key != .other, onKey?(key, event) == true { return }
            if key == .other && Self.isNavigationKey(event) {
                onNavigation?()
                super.keyDown(with: event)
                return
            }
        }
        // Everything else is typing: the input context resolves dead keys and Option characters.
        textArrived = false
        interpretKeyEvents([event])
        if !textArrived, marked == nil, let text = event.characters, Self.isPrintable(text) {
            onText?(text)
        }
    }

    // MARK: - NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        marked = nil
        textArrived = true
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if Self.isPrintable(text) { onText?(text) }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
        marked = text.length == 0 ? nil : text
        textArrived = true
    }

    func unmarkText() { marked = nil }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange {
        marked.map { NSRange(location: 0, length: $0.length) } ?? NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { marked != nil }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        window?.convertToScreen(convert(visibleRect, to: nil)) ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}
