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
    /// Something this window waits for, shown for as long as that lasts instead of the counts and with as little room;
    /// a message covers it for its own time and neither ends the other.
    var waitingText: String? {
        didSet {
            guard waitingText != oldValue else { return }
            isWaitingSpoken = false
            updateMessageLabel()
            speakWaiting()
        }
    }
    private var isWaitingSpoken = false
    /// What stands in the place of the counts now: the message, else what the window waits for.
    var shownText: String? { messageText ?? waitingText }
    /// Called when a message has run out or was cleared; not when another message replaces it.
    var onMessageEnd: (() -> Void)?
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
    /// While searching, `search` is the whole text of the counts' place; the filter is empty then.
    func update(filter: String, shown: Int, total: Int, selected: Int, search: String? = nil) {
        // A new filter is the next action of the user.
        if filter != shownFilter {
            shownFilter = filter
            clearMessage()
        }
        chip.isHidden = filter.isEmpty
        chip.text = filter.isEmpty ? "" : Strings.filterChip(filter)
        if let search {
            countLabel.stringValue = search
        } else if !filter.isEmpty {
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

    /// Whether the window of this bar is key; tests decide it themselves.
    lazy var isKey: () -> Bool = { [weak self] in self?.window?.isKeyWindow == true }
    /// The message names something left behind: it waits for the user's next action in this window.
    private var staysUntilSeen = false
    /// A message is shown that waits for the user's next action in this window.
    var holdsStayingMessage: Bool { staysUntilSeen && messageText != nil }
    /// The usual time has run out while (or since) the window was key.
    private var seenLongEnough = false
    /// The user acted in this window before the usual time had run out.
    private var actedEarly = false

    /// Shows `text` instead of the counts until the timer ends or `clearMessage` is called. With `staysUntilSeen`
    /// (the end of a job named something not done) it stays until the user's next action in this window, and at
    /// least `messageDuration` after the window was key, so that it is not missed while the user looks elsewhere.
    func showMessage(_ text: String, staysUntilSeen: Bool = false) {
        messageTimer?.invalidate()
        messageTimer = nil
        self.staysUntilSeen = staysUntilSeen
        seenLongEnough = false
        actedEarly = false
        messageText = text
        updateMessageLabel()
        speak(text)
        if !staysUntilSeen || isKey() { startTimer() }
    }

    /// The same, but a message that waits to be seen is not replaced: `text` joins it, and the whole stays.
    func addMessage(_ text: String, staysUntilSeen: Bool) {
        if holdsStayingMessage, let shown = messageText {
            showMessage(shown + " " + text, staysUntilSeen: true)
        } else {
            showMessage(text, staysUntilSeen: staysUntilSeen)
        }
    }

    /// Once for each text, as soon as no message covers it.
    private func speakWaiting() {
        guard messageText == nil, let waitingText, !isWaitingSpoken else { return }
        isWaitingSpoken = true
        speak(waitingText)
    }

    private func speak(_ text: String) {
        if let announce {
            announce(text)
        } else {
            NSAccessibility.post(element: messageLabel, notification: .announcementRequested, userInfo: Self.announcement(text))
        }
    }

    /// The window became key: a message that waits to be seen starts its time now.
    func windowBecameKey() {
        guard staysUntilSeen, messageText != nil, messageTimer == nil, !seenLongEnough else { return }
        startTimer()
    }

    /// A key press or click in this window: a message that stays has been seen and goes, once its time is over.
    func userActed() {
        guard staysUntilSeen, messageText != nil else { return }
        if seenLongEnough { clearMessage() } else { actedEarly = true }
    }

    private func startTimer() {
        let timer = Timer(timeInterval: messageDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.timeRanOut() }
        }
        // In the common modes: also while the app waits to quit, when the run loop runs in the modal panel mode.
        RunLoop.main.add(timer, forMode: .common)
        messageTimer = timer
    }

    private func timeRanOut() {
        messageTimer = nil
        guard staysUntilSeen, !actedEarly else { return clearMessage() }
        seenLongEnough = true
    }

    func clearMessage() {
        messageTimer?.invalidate()
        messageTimer = nil
        staysUntilSeen = false
        guard messageText != nil else { return }
        messageText = nil
        updateMessageLabel()
        onMessageEnd?()
        // After the call: it may have shown the next message.
        speakWaiting()
    }

    private func updateMessageLabel() {
        if let shownText {
            messageLabel.stringValue = shownText
            messageLabel.toolTip = shownText
            messageLabel.setAccessibilityLabel(shownText)
        }
        messageLabel.isHidden = shownText == nil
        countLabel.isHidden = shownText != nil
        needsLayout = true
    }

    private func updateFreeSpace() {
        if let freeBytes { freeLabel.stringValue = Strings.freeSpace(Formatters.size(freeBytes)) }
        needsLayout = true
    }

    private static func width(of label: NSTextField) -> CGFloat {
        label.stringValue.isEmpty ? 0 : ceil(label.attributedStringValue.size().width) + 4
    }

    /// Widths that fit into `room`: first each gives way down to its `soft` width, in proportion to what it can give;
    /// when that is not enough, all of them down to nothing.
    static func shrink(_ wanted: [(width: CGFloat, soft: CGFloat)], into room: CGFloat) -> [CGFloat] {
        let total = wanted.reduce(0) { $0 + $1.width }
        guard total > room else { return wanted.map(\.width) }
        let softs = wanted.map { min($0.soft, $0.width) }
        let softTotal = softs.reduce(0, +)
        if softTotal <= room {
            let giving = total - softTotal
            let share = giving > 0 ? (room - softTotal) / giving : 0
            return zip(wanted, softs).map { item, soft in (soft + (item.width - soft) * share).rounded(.down) }
        }
        let share = softTotal > 0 ? max(room, 0) / softTotal : 0
        return softs.map { ($0 * share).rounded(.down) }
    }

    override func layout() {
        super.layout()
        separator.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        let margin: CGFloat = 12
        let gap: CGFloat = 12
        let right = bounds.width - margin
        let left = shownText == nil ? countLabel : messageLabel
        let leftWanted = Self.width(of: left)
        let chipShown = !chip.isHidden
        let chipWanted = chipShown ? chip.fittingSize.width : 0
        let chipFixed = chipShown ? ChipView.fixedWidth + gap : 0
        let jobFixed = jobView.isHidden ? 0 : jobView.fixedWidth + gap
        let jobText = jobView.isHidden ? 0 : jobView.textWidth
        let freeWanted = freeBytes == nil || messageText != nil ? 0 : Self.width(of: freeLabel) + gap
        // Never given away: the margins, the chip's clear button and the job's buttons.
        let room = max(right - margin - chipFixed - jobFixed, 0)
        let chipText = max(chipWanted - ChipView.fixedWidth, 0)
        // The free space goes first, then the counts or what the window waits for; a message, the filter and the job's text share what is left,
        // each down to a small width, then down to nothing.
        let freeShown = freeWanted > 0 && chipText + leftWanted + freeWanted + jobText <= room
        freeLabel.isHidden = !freeShown
        let soft: CGFloat = 40
        let available = room - (freeShown ? freeWanted : 0)
        let widths: [CGFloat]
        if messageText == nil {
            let counts = min(leftWanted, max(available - chipText - jobText, 0))
            let rest = Self.shrink([(chipText, soft), (jobText, soft)], into: available - counts)
            widths = [rest[0], counts, rest[1]]
        } else {
            widths = Self.shrink([(chipText, soft), (leftWanted, soft), (jobText, soft)], into: available)
        }
        let height: CGFloat = 16
        let y = ((bounds.height - height) / 2).rounded()
        var x = margin
        if chipShown {
            let width = ChipView.fixedWidth + widths[0]
            chip.frame = NSRect(x: x, y: ((bounds.height - 20) / 2).rounded(), width: width, height: 20)
            x = chip.frame.maxX + gap
        }
        left.frame = NSRect(x: x, y: y, width: widths[1], height: height)
        (left === countLabel ? messageLabel : countLabel).frame = left.frame
        var end = right
        if !jobView.isHidden {
            let width = jobView.fixedWidth + widths[2]
            jobView.frame = NSRect(x: right - width, y: 0, width: width, height: bounds.height)
            end = jobView.frame.minX - gap
        }
        if freeShown {
            let width = freeWanted - gap
            freeLabel.frame = NSRect(x: end - width, y: y, width: width, height: height)
        }
    }

    /// Frames of the parts, for tests.
    struct Frames {
        var chip: NSRect?
        var chipButton: NSRect?
        var left: NSRect
        var jobView: NSRect
        var jobText: NSRect
        var buttons: [NSRect]
        var freeSpaceHidden: Bool
    }

    var frames: Frames {
        let left = shownText == nil ? countLabel : messageLabel
        return Frames(
            chip: chip.isHidden ? nil : chip.frame,
            chipButton: chip.isHidden ? nil : chip.convert(chip.clearButtonFrame, to: self),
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
        label.lineBreakMode = .byTruncatingMiddle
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

    /// The inset before the text and the clear button: never given away.
    static let fixedWidth: CGFloat = 9 + 22

    override var fittingSize: NSSize {
        NSSize(width: Self.fixedWidth + min(ceil(label.attributedStringValue.size().width) + 4, 260), height: 20)
    }

    var clearButtonFrame: NSRect { button.frame }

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
