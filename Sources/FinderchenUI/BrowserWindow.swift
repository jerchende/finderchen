import AppKit

/// The window of a browser. It tells of the user's key presses and clicks in it before it handles them, so that a
/// message that waits to be seen knows the user has been there.
final class BrowserWindow: NSWindow {
    var onUserAction: (() -> Void)?
    /// The back (3) and forward (4) buttons of a mouse. The system sends a press to the window under the pointer,
    /// key or not, so it steps through the history of that window.
    var onMouseStep: ((BrowserWindowController.Direction) -> Void)?
    var onSwipe: ((CGFloat) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: onUserAction?()
        default: break
        }
        if event.type == .otherMouseDown, let direction = Self.step(ofButton: event.buttonNumber) {
            onMouseStep?(direction)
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
        onSwipe?(event.deltaX)
    }

    /// Shortcuts reach the key window here, not through `sendEvent`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow { onUserAction?() }
        return super.performKeyEquivalent(with: event)
    }
}
