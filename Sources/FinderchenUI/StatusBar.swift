import AppKit

/// Bottom bar: filter chip with a clear button, item counts or a message, free space, and the jobs at the right.
/// When room runs short the free space goes first, then the counts, then the texts of message and job; the job's
/// buttons always stay.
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
    /// The jobs and receptions that go on.
    let jobView = JobView(frame: .zero)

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
        for view in [separator, chip, countLabel, freeLabel, messageLabel, jobView] { addSubview(view) }
        jobView.onWidthChange = { [weak self] in self?.needsLayout = true }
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
        let showing = messageText != nil
        messageLabel.isHidden = !showing
        countLabel.isHidden = showing
        needsLayout = true
    }

    private func updateFreeSpace() {
        if let freeBytes { freeLabel.stringValue = Strings.freeSpace(Formatters.size(freeBytes)) }
        needsLayout = true
    }

    private static func width(of label: NSTextField) -> CGFloat {
        label.stringValue.isEmpty ? 0 : ceil(label.attributedStringValue.size().width) + 4
    }

    override func layout() {
        super.layout()
        separator.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        let margin: CGFloat = 12
        let gap: CGFloat = 12
        var x = margin
        if !chip.isHidden {
            let size = chip.fittingSize
            chip.frame = NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            x = chip.frame.maxX + gap
        }
        let right = bounds.width - margin
        let left = messageText == nil ? countLabel : messageLabel
        let leftWanted = Self.width(of: left)
        let jobFixed = jobView.isHidden ? 0 : jobView.fixedWidth
        let jobText = jobView.isHidden ? 0 : jobView.textWidth
        let jobGap: CGFloat = jobView.isHidden ? 0 : gap
        let freeWanted = freeBytes == nil || messageText != nil ? 0 : Self.width(of: freeLabel) + gap
        // The free space goes first.
        let room = right - x
        let freeSpaceCrowded = freeWanted > 0 && leftWanted + freeWanted + jobGap + jobFixed + jobText > room
        let freeWidth = freeWanted > 0 && !freeSpaceCrowded ? freeWanted : 0
        freeLabel.isHidden = freeWanted == 0 || freeSpaceCrowded
        // Then the counts; a message shares the room with the job's text.
        let flexible = max(room - freeWidth - jobGap - jobFixed, 0)
        var jobTextWidth = min(jobText, flexible)
        var leftWidth = max(flexible - jobTextWidth, 0)
        if messageText != nil, leftWidth < leftWanted, jobText > 0 {
            let half = (flexible / 2).rounded(.down)
            leftWidth = min(leftWanted, max(half, flexible - jobText))
            jobTextWidth = min(jobText, flexible - leftWidth)
        }
        leftWidth = min(leftWidth, leftWanted)
        let height: CGFloat = 16
        let y = ((bounds.height - height) / 2).rounded()
        left.frame = NSRect(x: x, y: y, width: leftWidth, height: height)
        (left === countLabel ? messageLabel : countLabel).frame = left.frame
        if !jobView.isHidden {
            let width = jobFixed + jobTextWidth
            jobView.frame = NSRect(x: max(right - width, x + leftWidth + jobGap), y: 0, width: width, height: bounds.height)
        }
        if freeWidth > 0 {
            let width = freeWidth - gap
            let end = jobView.isHidden ? right : jobView.frame.minX - gap
            freeLabel.frame = NSRect(x: end - width, y: y, width: width, height: height)
        }
    }

    /// Frames of the parts, for tests.
    struct Frames {
        var left: NSRect
        var jobView: NSRect
        var jobText: NSRect
        var buttons: [NSRect]
        var freeSpaceHidden: Bool
    }

    var frames: Frames {
        let left = messageText == nil ? countLabel : messageLabel
        return Frames(
            left: left.frame, jobView: jobView.frame, jobText: jobView.textFrame(in: self),
            buttons: jobView.buttonFrames(in: self), freeSpaceHidden: freeLabel.isHidden)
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
