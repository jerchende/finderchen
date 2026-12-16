import AppKit

/// The left column of every window, full height with the sidebar material. Empty for now: the
/// favorites and volumes are placed in `view` later.
final class SidebarContainerController: NSViewController {
    override func loadView() {
        let effect = NSVisualEffectView()
        effect.material = .sidebar
        effect.blendingMode = .behindWindow
        effect.state = .followsWindowActiveState
        view = effect
    }
}
