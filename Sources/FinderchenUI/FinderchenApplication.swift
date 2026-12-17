import AppKit

/// The app object. While the system waits for the answer to an earlier request to quit (`.terminateLater`), AppKit
/// does not ask the delegate again: a second ⌘Q would quit at once, with jobs running and the question open. So
/// `terminate` asks the `Quitter` first. Never call `terminate` from inside a main queue block: the main queue then
/// stands still while the answer is pending.
public final class FinderchenApplication: NSApplication {
    /// Set by the app delegate; true when the request is taken care of.
    var intercept: (() -> Bool)?

    override public func terminate(_ sender: Any?) {
        if intercept?() == true { return }
        super.terminate(sender)
    }
}
