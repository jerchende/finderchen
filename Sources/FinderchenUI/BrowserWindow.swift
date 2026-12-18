import AppKit

/// The window of a browser. It tells of the user's key presses and clicks in it before it handles them, so that a
/// message that waits to be seen knows the user has been there.
final class BrowserWindow: NSWindow {
    var onUserAction: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: onUserAction?()
        default: break
        }
        super.sendEvent(event)
    }

    /// Shortcuts reach the key window here, not through `sendEvent`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow { onUserAction?() }
        return super.performKeyEquivalent(with: event)
    }
}
