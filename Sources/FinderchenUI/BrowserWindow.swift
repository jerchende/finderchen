import AppKit

/// The window of a browser. It tells of the user's key presses and clicks in it before it handles them, so that a
/// message that waits to be seen knows the user has been there.
final class BrowserWindow: NSWindow {
    var onUserAction: (() -> Void)?
    /// The back (3) and forward (4) buttons of a mouse. The system sends a press to the window under the pointer,
    /// key or not, so it steps through the history of that window.
    var onMouseStep: ((BrowserWindowController.Direction) -> Void)?
    var onSwipe: ((CGFloat) -> Void)?
    /// A sheet blocks the window's commands, so the buttons and the swipe wait too. A seam: attaching a real sheet
    /// puts the window on screen, which no test does.
    lazy var hasSheet: () -> Bool = { [unowned self] in attachedSheet != nil }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: onUserAction?()
        default: break
        }
        if event.type == .otherMouseDown, let direction = Self.step(ofButton: event.buttonNumber) {
            if !hasSheet() { onMouseStep?(direction) }
            return
        }
        super.sendEvent(event)
    }

    static func step(ofButton number: Int) -> BrowserWindowController.Direction? {
        switch number {
        case 3: .back
        case 4: .forward
        default: nil
        }
    }

    /// A three-finger swipe that the system hands on as a swipe, when no view took it.
    override func swipe(with event: NSEvent) {
        swiped(deltaX: event.deltaX)
    }

    /// What a swipe does, apart from the event: a test cannot make a swipe event without a trackpad.
    func swiped(deltaX: CGFloat) {
        guard !hasSheet() else { return }
        onSwipe?(deltaX)
    }

    /// One field editor for all text fields of the window, so that a refused key sounds through `Sound`.
    private lazy var ownFieldEditor: FieldEditor = {
        let editor = FieldEditor()
        editor.isFieldEditor = true
        return editor
    }()

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        guard object is NSTextField else { return super.fieldEditor(createFlag, for: object) }
        return ownFieldEditor
    }

    /// A key that nothing in the window took: AppKit's beep, through the app's one place for sounds.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { Sound.beep() } else { super.noResponder(for: eventSelector) }
    }

    /// Shortcuts reach the key window here, not through `sendEvent`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow { onUserAction?() }
        return super.performKeyEquivalent(with: event)
    }
}
