import AppKit
import QuickLookUI

/// The split view controller of a window. It sits in the responder chain behind the list, the
/// path bar and the sidebar, so Quick Look finds the window's preview from wherever the focus is.
final class BrowserSplitController: NSSplitViewController {
    weak var preview: PreviewController?

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { preview?.acceptsControl ?? false }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { preview?.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { preview?.end(panel) }
}

/// Path bar on top of the list; the bar sits in the transparent title bar.
final class BrowserContentController: NSViewController {
    private let pathBar: PathBar
    private let list: FileListController

    init(pathBar: PathBar, list: FileListController) {
        self.pathBar = pathBar
        self.list = list
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = ContentView()
        container.pathBar = pathBar
        addChild(list)
        container.list = list.view
        container.addSubview(list.view)
        container.addSubview(container.separator)
        container.addSubview(pathBar)
        view = container
    }
}

final class ContentView: NSView {
    var pathBar: PathBar!
    var list: NSView!
    let separator = NSBox()

    override init(frame: NSRect) {
        super.init(frame: frame)
        separator.boxType = .separator
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        var barHeight = PathBar.height
        var inset: CGFloat = 12
        if let zoom = window?.standardWindowButton(.zoomButton), zoom.superview != nil {
            let frame = convert(zoom.bounds, from: zoom)
            // The bar is as tall as it takes to centre it on the window buttons.
            barHeight = max(barHeight - 4, ((bounds.height - frame.midY) * 2).rounded())
            // Without a sidebar the buttons are above the bar: leave them room.
            if frame.maxX > 0 { inset = frame.maxX + 12 }
        }
        pathBar.leadingInset = inset
        pathBar.frame = NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight)
        separator.frame = NSRect(x: 0, y: bounds.height - barHeight - 1, width: bounds.width, height: 1)
        list.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - barHeight - 1, 0))
    }
}
