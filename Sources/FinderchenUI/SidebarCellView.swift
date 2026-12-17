import AppKit

/// One row: symbol, name and, for ejectable devices, the eject control at the right edge.
final class SidebarCellView: NSTableCellView {
    struct Eject {
        let label: String
        let volumeName: String
        let isBusy: Bool
        /// What the control belongs to; a press only counts if it is still the same at the release.
        let token: AnyHashable
        let action: () -> Void
    }

    /// The mouse went down on the eject symbol, and the press ended.
    var onPressBegan: (() -> Void)?
    var onPressEnded: (() -> Void)?

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let ejectButton = EjectButton()
    private let spinner = NSProgressIndicator()
    private var ejectAction: (() -> Void)?
    private var ejectToken: AnyHashable?
    private var pressedToken: AnyHashable?
    private var isHeader = false
    private var hasEject = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        icon.imageScaling = .scaleNone
        label.lineBreakMode = .byTruncatingTail
        ejectButton.isBordered = false
        ejectButton.bezelStyle = .regularSquare
        ejectButton.imagePosition = .imageOnly
        ejectButton.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .regular))
        ejectButton.focusRingType = .none
        ejectButton.target = self
        ejectButton.action = #selector(ejectPressed)
        ejectButton.onPressBegan = { [weak self] in
            guard let self else { return }
            self.pressedToken = self.ejectToken
            self.onPressBegan?()
        }
        ejectButton.onPressEnded = { [weak self] in
            self?.pressedToken = nil
            self?.onPressEnded?()
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        for view in [icon, label, ejectButton, spinner] { addSubview(view) }
        // `imageView` and `textField` stay unset: on macOS 26 the cell then lays them out itself with constraints, which
        // overrule `layout()` and let a long name run under the eject symbol.
        updateTint()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configureHeader(_ title: String) {
        isHeader = true
        label.stringValue = title
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        alphaValue = 1
        icon.isHidden = true
        setEject(nil)
        toolTip = nil
        setAccessibilityLabel(title)
        needsLayout = true
    }

    func configure(title: String, symbol: String, dimmed: Bool) {
        isHeader = false
        label.stringValue = title
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.isHidden = false
        alphaValue = dimmed ? 0.4 : 1
        needsLayout = true
    }

    /// Symbols follow the accent colour, and turn white on a highlighted row.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateTint() }
    }

    private func updateTint() {
        icon.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .controlAccentColor
        ejectButton.contentTintColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    func setEject(_ eject: Eject?) {
        ejectAction = eject?.action
        ejectToken = eject?.token
        hasEject = eject != nil
        ejectButton.isHidden = eject == nil || eject?.isBusy == true
        ejectButton.toolTip = eject?.label
        ejectButton.setAccessibilityLabel(eject?.label)
        spinner.setAccessibilityLabel(eject.map { Strings.ejectingVolume($0.volumeName) })
        // Hidden and not only stopped: on macOS 26 a stopped spinner still takes the clicks meant for
        // the symbol below it.
        spinner.isHidden = eject?.isBusy != true
        if eject?.isBusy == true { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        ejectLabel = eject?.label
        isEjectBusy = eject?.isBusy == true
        needsLayout = true
    }

    private(set) var ejectLabel: String?
    private(set) var isEjectBusy = false
    var isEjectVisible: Bool { hasEject && !ejectButton.isHidden }

    func pressEject() {
        guard isEjectVisible else { return }
        pressedToken = nil
        ejectPressed()
    }

    /// The control itself, for tests.
    var ejectControlForTests: NSButton { ejectButton }
    /// The eject symbol and the spinner, for tests that draw the name alone.
    var ejectControlsForTests: [NSView] { [ejectButton, spinner] }

    @objc private func ejectPressed() {
        // The row may have been given to another volume since the press: then nothing happens.
        guard pressedToken == nil || pressedToken == ejectToken else { return }
        ejectAction?()
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        var right = bounds.width
        if hasEject {
            let side: CGFloat = 16
            let frame = NSRect(x: right - side - 4, y: ((height - side) / 2).rounded(), width: side, height: side)
            ejectButton.frame = frame
            spinner.frame = frame
            right = frame.minX - 4
        }
        var left: CGFloat = 0
        if !isHeader {
            icon.frame = NSRect(x: 0, y: ((height - 20) / 2).rounded(), width: 20, height: 20)
            left = 28
        }
        let size = label.intrinsicContentSize.height
        label.frame = NSRect(x: left, y: ((height - size) / 2).rounded(), width: max(right - left, 0), height: size)
    }
}

/// The eject symbol: reports where a press starts and ends, so the owner can tell whether it still
/// means the same volume at the release.
final class EjectButton: NSButton {
    var onPressBegan: (() -> Void)?
    var onPressEnded: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onPressBegan?()
        super.mouseDown(with: event)
        onPressEnded?()
    }
}
