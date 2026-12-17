import AppKit

/// Bottom bar: filter chip with a clear button, item counts, free space.
final class StatusBar: NSView {
    static let height: CGFloat = 30

    var onClearFilter: (() -> Void)?

    /// Free bytes of the volume, set from outside; the label is hidden for nil.
    var freeBytes: Int64? {
        didSet { if freeBytes != oldValue { updateFreeSpace() } }
    }

    static func announcement(_ text: String) -> [NSAccessibility.NotificationUserInfoKey: Any] {
        [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
    }

    /// How long a message stays.
    var messageDuration: TimeInterval = 5
    /// Replaces the announcement to VoiceOver; tests record with it.
    var announce: ((String) -> Void)?
    /// A short message that replaces the counts, or nil.
    private(set) var messageText: String?
    /// Something that goes on (files being received): shown instead of the counts while no message is.
    var activityText: String? {
        didSet { if activityText != oldValue { applyMessageVisibility() } }
    }
    /// What the bar shows instead of the counts now.
    var shownText: String? { messageText ?? activityText }

    private var messageTimer: Timer?
    private var shownFilter = ""
    private let messageLabel = NSTextField(labelWithString: "")
    private let separator = NSBox()
    private let chip = ChipView()
    private let countLabel = NSTextField(labelWithString: "")
    private let freeLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        separator.boxType = .separator
        for label in [countLabel, freeLabel, messageLabel] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
        }
        freeLabel.alignment = .right
        chip.isHidden = true
        chip.onClear = { [weak self] in self?.onClearFilter?() }
        freeLabel.isHidden = true
        messageLabel.isHidden = true
        for view in [separator, chip, countLabel, freeLabel, messageLabel] { addSubview(view) }
    }

    deinit { messageTimer?.invalidate() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// "Filter: abc" chip plus "4 von 20", "3 von 20 ausgewählt" or "20 Objekte".
    func update(filter: String, shown: Int, total: Int, selected: Int) {
        // A new filter is the next action of the user.
        if filter != shownFilter {
            shownFilter = filter
            clearMessage()
        }
        chip.isHidden = filter.isEmpty
        chip.text = filter.isEmpty ? "" : Strings.filterChip(filter)
        if !filter.isEmpty {
            countLabel.stringValue = Strings.filterCount(shown: shown, total: total)
        } else if selected >= 1 {
            countLabel.stringValue = Strings.selectedCount(selected: selected, total: total)
        } else {
            countLabel.stringValue = Strings.itemCount(total)
        }
        needsLayout = true
    }

    var countText: String { countLabel.stringValue }
    var freeSpaceText: String? { freeBytes == nil ? nil : freeLabel.stringValue }
    var chipText: String? { chip.isHidden ? nil : chip.text }
    var isChipVisible: Bool { !chip.isHidden }

    func clickClear() { chip.clear() }

    /// Shows `text` instead of the counts until the timer ends or `clearMessage` is called.
    func showMessage(_ text: String) {
        messageTimer?.invalidate()
        messageText = text
        messageLabel.stringValue = text
        messageLabel.toolTip = text
        messageLabel.setAccessibilityLabel(text)
        applyMessageVisibility()
        if let announce {
            announce(text)
        } else {
            NSAccessibility.post(element: messageLabel, notification: .announcementRequested, userInfo: Self.announcement(text))
        }
        messageTimer = Timer.scheduledTimer(withTimeInterval: messageDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearMessage() }
        }
    }

    func clearMessage() {
        messageTimer?.invalidate()
        messageTimer = nil
        guard messageText != nil else { return }
        messageText = nil
        applyMessageVisibility()
    }

    private func applyMessageVisibility() {
        let showing = shownText != nil
        if messageText == nil, let activityText {
            messageLabel.stringValue = activityText
            messageLabel.toolTip = activityText
            messageLabel.setAccessibilityLabel(activityText)
        }
        messageLabel.isHidden = !showing
        countLabel.isHidden = showing
        freeLabel.isHidden = showing || freeBytes == nil
        needsLayout = true
    }

    private func updateFreeSpace() {
        if let freeBytes { freeLabel.stringValue = Strings.freeSpace(Formatters.size(freeBytes)) }
        freeLabel.isHidden = freeBytes == nil || messageText != nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        separator.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        var x: CGFloat = 12
        if !chip.isHidden {
            let size = chip.fittingSize
            chip.frame = NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            x = chip.frame.maxX + 12
        }
        let height: CGFloat = 16
        let y = ((bounds.height - height) / 2).rounded()
        var right = bounds.width - 12
        if !freeLabel.isHidden {
            let width = ceil(freeLabel.attributedStringValue.size().width) + 4
            freeLabel.frame = NSRect(x: right - width, y: y, width: width, height: height)
            right = freeLabel.frame.minX - 12
        }
        countLabel.frame = NSRect(x: x, y: y, width: max(right - x, 0), height: height)
        messageLabel.frame = countLabel.frame
    }
}

/// Accent coloured pill: the filter text and a button that clears it.
private final class ChipView: NSView {
    var onClear: (() -> Void)?
    var text = "" {
        didSet { label.stringValue = text; needsLayout = true }
    }

    private let label = NSTextField(labelWithString: "")
    private let button = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        label.font = .systemFont(ofSize: 12)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        button.title = Strings.clearGlyph
        button.font = .systemFont(ofSize: 11)
        button.isBordered = false
        button.contentTintColor = .white
        button.focusRingType = .none
        button.setAccessibilityLabel(Strings.clearFilter)
        button.target = self
        button.action = #selector(clearPressed)
        addSubview(label)
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var fittingSize: NSSize {
        NSSize(width: 9 + min(ceil(label.attributedStringValue.size().width) + 4, 260) + 22, height: 20)
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlAccentColor.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    @objc private func clearPressed() { onClear?() }
    func clear() { onClear?() }

    override func layout() {
        super.layout()
        let labelHeight: CGFloat = 16
        label.frame = NSRect(x: 9, y: ((bounds.height - labelHeight) / 2).rounded(), width: max(bounds.width - 9 - 22, 0), height: labelHeight)
        button.frame = NSRect(x: bounds.width - 22, y: 0, width: 22, height: bounds.height)
    }
}
