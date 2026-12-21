import AppKit
import FinderchenKit

/// What the user can do with a job in the status bar.
enum JobCommand: Equatable {
    case pause, resume, cancel
    /// Brings the question the job waits for to the front.
    case showQuestion
}

/// One thing that goes on, as the status bar shows it: a job of the center or a reception of promised files. A value:
/// the board works it out once for all windows, the views only show it.
struct JobItem: Equatable {
    enum Key: Hashable {
        case job(Int)
        case reception(Int)
    }

    enum Content: Equatable {
        /// `kind` as the window that started it knows it; nil for jobs no window ran (rename, new folder).
        case job(OperationCenter.Job, kind: JobKind?)
        /// `ending` once its ✕ was clicked: it is being finished.
        case reception(files: Int, ending: Bool)
    }

    let key: Key
    let content: Content

    static func job(_ job: OperationCenter.Job, kind: JobKind? = nil) -> JobItem {
        JobItem(key: .job(job.id), content: .job(job, kind: kind))
    }

    static func reception(id: Int, files: Int, ending: Bool = false) -> JobItem {
        JobItem(key: .reception(id), content: .reception(files: files, ending: ending))
    }

    private var what: Strings.JobWhat {
        switch content {
        case .reception: return .receive
        case let .job(job, kind):
            switch kind {
            case .undo: return .undo
            case .transfer(.receive): return .receive
            default: break
            }
            switch job.action {
            case .copy: return .copy
            case .move: return .move
            case .trash: return .trash
            case .rename: return .rename
            case .newFolder: return .newFolder
            case .pack: return .pack
            case .unpack: return .unpack
            }
        }
    }

    var text: String {
        switch content {
        case let .reception(files, ending):
            return ending ? Strings.jobState(.receive, Strings.jobCancelling) : Strings.receiving(files)
        case let .job(job, _):
            if job.isCancelled { return Strings.jobState(what, Strings.jobCancelling) }
            switch job.state {
            case .running:
                let progress = job.progress
                return Strings.jobProgress(
                    what, items: progress.items, of: progress.totalItems,
                    bytes: progress.totalBytes > 0 ? (progress.bytes, progress.totalBytes) : nil)
            case .preparing: return Strings.jobState(what, Strings.jobPreparing)
            case .waiting: return Strings.jobState(what, Strings.jobWaiting)
            case .paused: return Strings.jobState(what, Strings.jobPaused)
            case .asking: return Strings.jobState(what, Strings.jobAsking)
            }
        }
    }

    /// Done so far, from 0 to 1, by bytes where they are known; nil without totals.
    var fraction: Double? {
        guard case let .job(job, _) = content else { return nil }
        let progress = job.progress
        if progress.totalBytes > 0 { return min(Double(progress.bytes) / Double(progress.totalBytes), 1) }
        if progress.totalItems > 0 { return min(Double(progress.items) / Double(progress.totalItems), 1) }
        return nil
    }

    /// Rename and new folder are quick: the center neither pauses nor cancels them.
    private var isQuick: Bool {
        guard case let .job(job, _) = content else { return false }
        switch job.action {
        case .rename, .newFolder: return true
        default: return false
        }
    }

    var isEnding: Bool {
        switch content {
        case let .job(job, _): return job.isCancelled
        case let .reception(_, ending): return ending
        }
    }

    /// Only where `pause` does something.
    var canPause: Bool {
        guard case .job = content else { return false }
        return !isQuick
    }

    var canCancel: Bool { !isQuick }

    var isPaused: Bool {
        guard case let .job(job, _) = content else { return false }
        return job.state == .paused
    }

    var isAsking: Bool {
        guard case let .job(job, _) = content else { return false }
        return job.state == .asking && !job.isCancelled
    }

    /// The job that runs in the queue of work that spans volumes: it leads in the status bar.
    var runsInQueue: Bool {
        guard case let .job(job, _) = content else { return false }
        return job.isQueued && job.state == .running && !job.isCancelled
    }

    /// What VoiceOver reads: the job and how far it is.
    var accessibilityText: String {
        Strings.jobAccessibility(text, percent: fraction.map { Int(($0 * 100).rounded()) })
    }
}

// MARK: - The board

/// Works out once for all windows which jobs and receptions the status bars show: each one after it has been there
/// for half a second (one single shot each, no repeating timer), the leading one first: the job that runs in the
/// queue, else the oldest that is shown. Main thread only.
@MainActor
final class JobBoard {
    static let delay: TimeInterval = 0.5

    var jobsSource: () -> [OperationCenter.Job]
    var receptionsSource: () -> [(id: Int, files: Int)]
    var kindOf: (Int) -> JobKind?
    /// Runs a block once after a delay; tests replace it.
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { block() } }
    }
    /// After every change of `items`.
    var onChange: (() -> Void)?

    /// What is shown, the leading one first.
    private(set) var items: [JobItem] = []
    /// Receptions whose ✕ was clicked.
    var endingReceptions: Set<Int> = []
    /// Everything present, by the order it was first seen.
    private var seen: [JobItem.Key: Int] = [:]
    private var due: Set<JobItem.Key> = []
    private var nextOrder = 0

    init(
        jobs: @escaping () -> [OperationCenter.Job], receptions: @escaping () -> [(id: Int, files: Int)],
        kind: @escaping (Int) -> JobKind?
    ) {
        jobsSource = jobs
        receptionsSource = receptions
        kindOf = kind
    }

    func refresh() {
        let present = jobsSource().map { JobItem.job($0, kind: kindOf($0.id)) }
            + receptionsSource().map { JobItem.reception(id: $0.id, files: $0.files, ending: endingReceptions.contains($0.id)) }
        let keys = Set(present.map(\.key))
        for key in seen.keys where !keys.contains(key) {
            seen[key] = nil
            due.remove(key)
        }
        endingReceptions = endingReceptions.filter { keys.contains(.reception($0)) }
        for item in present where seen[item.key] == nil {
            let key = item.key
            seen[key] = nextOrder
            nextOrder += 1
            schedule(Self.delay) { [weak self] in
                guard let self, self.seen[key] != nil else { return }
                self.due.insert(key)
                self.refresh()
            }
        }
        var shown = present.filter { due.contains($0.key) }.sorted { (seen[$0.key] ?? 0) < (seen[$1.key] ?? 0) }
        if let leading = shown.firstIndex(where: \.runsInQueue), leading > 0 {
            shown.insert(shown.remove(at: leading), at: 0)
        }
        guard shown != items else { return }
        items = shown
        onChange?()
    }
}

// MARK: - Views

/// A button that acts on the job it showed when the mouse went down, also when the row shows another one by the
/// time the mouse goes up.
final class JobButton: NSButton {
    var item: JobItem?
    var onPress: ((JobItem) -> Void)?
    private var pressed: JobItem?

    override func mouseDown(with event: NSEvent) {
        pressed = item
        super.mouseDown(with: event)
        pressed = nil
    }

    /// Like a click whose mouse went down before `during`.
    func press(during: () -> Void) {
        pressed = item
        during()
        fire()
        pressed = nil
    }

    @objc func fire() {
        guard let target = pressed ?? item else { return }
        onPress?(target)
    }
}

/// The parts of a job that can be clicked.
enum JobPart {
    case text, pause, cancel, more
}

/// One job: its text (a click brings its question to the front while it waits for one), a bar, pause and ✕. The text
/// gives way before anything else; the buttons never do.
final class JobRow: NSView {
    static let barWidth: CGFloat = 60
    static let buttonWidth: CGFloat = 20
    static let spacing: CGFloat = 6
    static let maximumTextWidth: CGFloat = 360

    var perform: ((JobCommand, JobItem.Key) -> Void)?
    /// A change of the width it would like.
    var onWidthChange: (() -> Void)?
    private(set) var item: JobItem?

    let textButton = JobButton()
    let bar = NSProgressIndicator()
    let pauseButton = JobButton()
    let cancelButton = JobButton()
    /// Clicked here, not yet ended: its buttons stay off.
    private var clicked: Set<JobItem.Key> = []
    private(set) var textWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        textButton.isBordered = false
        textButton.alignment = .left
        textButton.focusRingType = .none
        (textButton.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
        textButton.setButtonType(.momentaryChange)
        textButton.onPress = { [weak self] item in
            guard item.isAsking else { return }
            self?.perform?(.showQuestion, item.key)
        }
        bar.style = .bar
        bar.controlSize = .small
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        for (button, symbol) in [(pauseButton, "pause.fill"), (cancelButton, "xmark.circle.fill")] {
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.imagePosition = .imageOnly
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.contentTintColor = .secondaryLabelColor
            button.focusRingType = .none
        }
        cancelButton.setAccessibilityLabel(Strings.cancelJob)
        cancelButton.toolTip = Strings.cancelJob
        pauseButton.onPress = { [weak self] item in
            self?.perform?(item.isPaused ? .resume : .pause, item.key)
        }
        cancelButton.onPress = { [weak self] item in
            guard let self, !item.isEnding else { return }
            clicked.insert(item.key)
            apply()
            perform?(.cancel, item.key)
        }
        for button in [textButton, pauseButton, cancelButton] {
            button.target = button
            button.action = #selector(JobButton.fire)
        }
        for view in [textButton, bar, pauseButton, cancelButton] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: JobItem) {
        self.item = item
        apply()
    }

    /// Forgets clicks on jobs that are gone.
    func keepClicks(of keys: Set<JobItem.Key>) {
        clicked.formIntersection(keys)
    }

    private func apply() {
        guard let item else { return }
        for button in [textButton, pauseButton, cancelButton] { button.item = item }
        let text = item.text
        if textButton.title != text {
            textButton.attributedTitle = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: item.isAsking ? NSColor.controlAccentColor : NSColor.secondaryLabelColor,
            ])
            textButton.toolTip = text
            let width = min(ceil(textButton.attributedTitle.size().width) + 4, Self.maximumTextWidth)
            if width != textWidth {
                textWidth = width
                onWidthChange?()
            }
        }
        if let fraction = item.fraction {
            bar.isHidden = false
            if bar.doubleValue != fraction { bar.doubleValue = fraction }
        } else {
            bar.isHidden = true
        }
        let off = item.isEnding || clicked.contains(item.key)
        pauseButton.isHidden = !item.canPause
        pauseButton.isEnabled = !off
        let resume = item.isPaused
        pauseButton.image = NSImage(systemSymbolName: resume ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        pauseButton.setAccessibilityLabel(resume ? Strings.resumeJob : Strings.pauseJob)
        pauseButton.toolTip = resume ? Strings.resumeJob : Strings.pauseJob
        cancelButton.isHidden = !item.canCancel
        cancelButton.isEnabled = !off
        bar.setAccessibilityLabel(text)
        needsLayout = true
    }

    /// Everything but the text.
    var fixedWidth: CGFloat {
        var width: CGFloat = 0
        if !bar.isHidden { width += Self.barWidth + Self.spacing }
        for button in [pauseButton, cancelButton] where !button.isHidden { width += Self.buttonWidth + Self.spacing }
        return width
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        var right = bounds.width
        for button in [cancelButton, pauseButton] where !button.isHidden {
            button.frame = NSRect(x: right - Self.buttonWidth, y: ((height - 20) / 2).rounded(), width: Self.buttonWidth, height: 20)
            right = button.frame.minX - Self.spacing
        }
        if !bar.isHidden {
            bar.frame = NSRect(x: right - Self.barWidth, y: ((height - 12) / 2).rounded(), width: Self.barWidth, height: 12)
            right = bar.frame.minX - Self.spacing
        }
        textButton.frame = NSRect(x: 0, y: ((height - 16) / 2).rounded(), width: max(right, 0), height: 16)
    }

    func press(_ part: JobPart, during: () -> Void) {
        switch part {
        case .text: textButton.press(during: during)
        case .pause: pauseButton.press(during: during)
        case .cancel: cancelButton.press(during: during)
        case .more: during()
        }
    }
}

/// The jobs behind the leading one, in the list that "+ 2 weitere" opens. Rows keep their job: a row never acts on
/// another one, whatever the order becomes. The rows scroll; the list is at most `maximumRows` high and tells its new
/// size while it is open.
final class JobListView: NSView {
    static let width: CGFloat = 340
    static let rowHeight: CGFloat = 26
    static let maximumRows = 10
    static let inset: CGFloat = 6
    /// The rows leave room for a scroller that is always shown ("Rollbalken immer anzeigen"), so it never covers ✕.
    static var rowsWidth: CGFloat {
        width - 2 * inset - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    }

    var perform: ((JobCommand, JobItem.Key) -> Void)?
    /// After a change of the size; the popover follows.
    var onSizeChange: ((NSSize) -> Void)?
    private(set) var rows: [JobRow] = []
    let scrollView = NSScrollView()
    private let content = FlippedView()

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = content
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ items: [JobItem]) {
        var kept: [JobRow] = []
        for item in items {
            let row = rows.first { $0.item?.key == item.key } ?? {
                let made = JobRow(frame: .zero)
                made.perform = { [weak self] in self?.perform?($0, $1) }
                content.addSubview(made)
                return made
            }()
            row.show(item)
            row.keepClicks(of: Set(items.map(\.key)))
            kept.append(row)
        }
        for row in rows where !kept.contains(where: { $0 === row }) { row.removeFromSuperview() }
        rows = kept
        let contentHeight = CGFloat(max(rows.count, 1)) * Self.rowHeight
        content.frame = NSRect(x: 0, y: 0, width: Self.rowsWidth, height: contentHeight)
        for (index, row) in rows.enumerated() {
            row.frame = NSRect(x: 4, y: CGFloat(index) * Self.rowHeight, width: content.frame.width - 8, height: Self.rowHeight)
        }
        let visible = CGFloat(min(max(rows.count, 1), Self.maximumRows)) * Self.rowHeight
        let size = NSSize(width: Self.width, height: visible + 2 * Self.inset)
        if frame.size != size {
            setFrameSize(size)
            onSizeChange?(size)
        }
        needsLayout = true
    }

    var texts: [String] { rows.compactMap { $0.item?.text } }

    func row(_ key: JobItem.Key) -> JobRow? { rows.first { $0.item?.key == key } }

    /// The height of all rows, also those scrolled out of view.
    var contentHeight: CGFloat { content.frame.height }

    override func layout() {
        super.layout()
        scrollView.frame = bounds.insetBy(dx: Self.inset, dy: Self.inset)
    }
}

/// The jobs at the right of the status bar of every window: the leading one with its bar, pause and ✕, and
/// "+ 2 weitere", which lists the others. VoiceOver can read job and percent at any time; changes are not announced.
final class JobView: NSView {
    var perform: ((JobCommand, JobItem.Key) -> Void)? {
        didSet {
            row.perform = perform
            list.perform = perform
        }
    }
    /// Shows the list next to the button; nil shows it in a popover. Tests replace both.
    var presentList: ((JobListView, NSView) -> Void)?
    var closeList: (() -> Void)?
    /// A change of the width it would like; the status bar lays out again.
    var onWidthChange: (() -> Void)?

    let row = JobRow(frame: .zero)
    let list = JobListView(frame: .zero)
    private let moreButton = NSButton()
    private var popover: NSPopover?
    private(set) var isListOpen = false
    /// Updates it took, for tests.
    private(set) var updates = 0
    private var items: [JobItem] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        moreButton.isBordered = false
        moreButton.focusRingType = .none
        moreButton.target = self
        moreButton.action = #selector(moreClicked)
        moreButton.isHidden = true
        row.onWidthChange = { [weak self] in self?.onWidthChange?() }
        addSubview(row)
        addSubview(moreButton)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ jobs: [OperationCenter.Job]) {
        update(jobs.map { JobItem.job($0) })
    }

    /// `items` as the board worked them out, the leading one first.
    func update(_ items: [JobItem]) {
        updates += 1
        self.items = items
        let keys = Set(items.map(\.key))
        row.keepClicks(of: keys)
        guard let leading = items.first else {
            if !isHidden {
                isHidden = true
                onWidthChange?()
            }
            closeListIfOpen()
            return
        }
        if isHidden {
            isHidden = false
            onWidthChange?()
        }
        row.show(leading)
        setAccessibilityLabel(leading.accessibilityText)
        let others = Array(items.dropFirst())
        let title = others.isEmpty ? nil : Strings.moreJobs(others.count)
        if moreButton.title != title ?? "" || moreButton.isHidden != (title == nil) {
            moreButton.isHidden = title == nil
            moreButton.attributedTitle = NSAttributedString(string: title ?? "", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.controlAccentColor,
            ])
            needsLayout = true
            onWidthChange?()
        }
        if others.isEmpty {
            closeListIfOpen()
        } else if isListOpen {
            list.update(others)
        }
    }

    // MARK: Reading, for tests and VoiceOver

    var text: String? { isHidden ? nil : row.item?.text }
    var waitingText: String? { moreButton.isHidden ? nil : moreButton.title }
    var fraction: Double? { isHidden || row.bar.isHidden ? nil : row.bar.doubleValue }
    var isBarShown: Bool { !row.bar.isHidden }
    var isPauseShown: Bool { !row.pauseButton.isHidden }
    var isPauseEnabled: Bool { row.pauseButton.isEnabled }
    var pauseLabel: String? { row.pauseButton.accessibilityLabel() }
    var isCancelShown: Bool { !row.cancelButton.isHidden }
    var isCancelEnabled: Bool { row.cancelButton.isEnabled }
    var textWidth: CGFloat { row.textWidth }

    /// Everything but the text.
    var fixedWidth: CGFloat {
        row.fixedWidth + (moreButton.isHidden ? 0 : moreWidth + JobRow.spacing)
    }

    private var moreWidth: CGFloat { ceil(moreButton.attributedTitle.size().width) + 6 }

    func press(_ part: JobPart, during: () -> Void) {
        if part == .more {
            during()
            moreClicked()
        } else {
            row.press(part, during: during)
        }
    }

    // MARK: The list

    @objc private func moreClicked() {
        let others = Array(items.dropFirst())
        guard !others.isEmpty else { return }
        list.update(others)
        isListOpen = true
        if let presentList {
            presentList(list, moreButton)
            return
        }
        let controller = NSViewController()
        controller.view = list
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.contentSize = list.frame.size
        self.popover = popover
        list.onSizeChange = { [weak popover] size in popover?.contentSize = size }
        NotificationCenter.default.addObserver(
            self, selector: #selector(popoverClosed(_:)), name: NSPopover.didCloseNotification, object: popover)
        popover.show(relativeTo: moreButton.bounds, of: moreButton, preferredEdge: .maxY)
    }

    @objc private func popoverClosed(_ note: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSPopover.didCloseNotification, object: note.object)
        if (note.object as? NSPopover) === popover {
            popover = nil
            isListOpen = false
        }
    }

    private func closeListIfOpen() {
        guard isListOpen else { return }
        isListOpen = false
        if let closeList {
            closeList()
        } else {
            popover?.performClose(nil)
            popover = nil
        }
    }

    override func layout() {
        super.layout()
        var right = bounds.width
        if !moreButton.isHidden {
            moreButton.frame = NSRect(x: right - moreWidth, y: ((bounds.height - 18) / 2).rounded(), width: moreWidth, height: 18)
            right = moreButton.frame.minX - JobRow.spacing
        }
        row.frame = NSRect(x: 0, y: 0, width: max(right, row.fixedWidth), height: bounds.height)
    }

    /// Frames of the buttons in `view`'s coordinates, for tests.
    func buttonFrames(in view: NSView) -> [NSRect] {
        var buttons = [row.pauseButton, row.cancelButton].filter { !$0.isHidden }.map { $0 as NSView }
        if !moreButton.isHidden { buttons.append(moreButton) }
        return buttons.map { $0.convert($0.bounds, to: view) }
    }

    func textFrame(in view: NSView) -> NSRect { row.textButton.convert(row.textButton.bounds, to: view) }
}
