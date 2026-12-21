import AppKit
import FinderchenKit
import UniformTypeIdentifiers

/// What a job does, for the texts of its dialogs and of its end.
enum JobKind: Equatable {
    case trash
    case transfer(TransferRequest.Kind)
    case undo
    case newFolder
    case pack
    case unpack
}

enum DialogChoice: Equatable {
    case keepBoth, replace, merge, skip, cancel, retry, delete, ok
    /// The question before quitting.
    case keepGoing, quit
}

struct DialogAnswer: Equatable {
    var choice: DialogChoice
    /// "Für alle weiteren übernehmen" was ticked; never for cancel.
    var forAll: Bool

    static let cancel = DialogAnswer(choice: .cancel, forAll: false)
}

/// Everything a dialog shows, as a value: tests read it, `DialogPanel` turns it into views.
struct DialogContent: Equatable {
    /// One of the two files of a conflict.
    struct Side: Equatable {
        var label: String
        var name: String
        var kind: FileItem.Kind
        /// For the icon, which comes from the type: no file is read for it.
        var fileExtension: String
        var date: String
        /// `nil` for folders.
        var size: String?
        var isNewer: Bool
    }

    struct Button: Equatable {
        var title: String
        var choice: DialogChoice
        /// Enter.
        var isDefault = false
        /// Esc.
        var isCancel = false
        var isDestructive = false
    }

    var title: String
    var detail: String?
    var sides: [Side] = []
    var buttons: [Button]
    /// The title of the box "for all further ones", when there is one.
    var forAllTitle: String?

    var defaultButton: Button? { buttons.first(where: \.isDefault) }
    var cancelButton: Button? { buttons.first(where: \.isCancel) }

    // MARK: Questions of a job

    static func conflict(_ conflict: Conflict, now: Date = Date()) -> DialogContent {
        func side(_ facts: FileFacts, label: String, other: FileFacts) -> Side {
            let name = facts.url.lastPathComponent
            return Side(
                label: label, name: FileNames.shown(name), kind: facts.kind,
                fileExtension: facts.kind == .folder ? "" : (name as NSString).pathExtension,
                date: Formatters.date(facts.modified, now: now),
                size: facts.kind == .folder ? nil : Formatters.size(facts.size),
                isNewer: facts.modified > other.modified)
        }
        var buttons = [
            Button(title: Strings.keepBoth, choice: .keepBoth, isDefault: true),
            Button(title: Strings.replace, choice: .replace),
        ]
        if conflict.pair == .folders { buttons.append(Button(title: Strings.merge, choice: .merge)) }
        buttons += [
            Button(title: Strings.skip, choice: .skip),
            Button(title: Strings.cancel, choice: .cancel, isCancel: true),
        ]
        return DialogContent(
            title: Strings.conflict(conflict.target.url.lastPathComponent, folders: conflict.target.kind == .folder),
            detail: Strings.conflictDetail(conflict.pair, sourceIsFolder: conflict.source.kind == .folder),
            sides: [
                side(conflict.target, label: Strings.existing, other: conflict.source),
                side(conflict.source, label: Strings.incoming, other: conflict.target),
            ],
            buttons: buttons, forAllTitle: conflict.hasMore ? Strings.forAll : nil)
    }

    /// The one place that builds the failure dialog of a job, for every kind and reason. The Trash without the rights
    /// asks nothing here: what it refused goes to the Finder, whose release by the system is the question.
    static func failure(_ failure: FileFailure, during job: JobKind) -> DialogContent {
        // An old item that changed after the new one took its place stays as it is whatever is tried again.
        let retryHelps = !(failure.reason == .changed && failure.heldAs != nil && failure.newIsPlaced)
        let buttons =
            retryHelps
            ? [
                Button(title: Strings.retry, choice: .retry, isDefault: true),
                Button(title: Strings.skip, choice: .skip),
                Button(title: Strings.cancel, choice: .cancel, isCancel: true),
            ]
            : [
                Button(title: Strings.skip, choice: .skip, isDefault: true),
                Button(title: Strings.cancel, choice: .cancel, isCancel: true),
            ]
        // The questions of packing are about what is to be packed, those of unpacking about the archive.
        let title: String
        switch job {
        case .pack: title = Strings.archiveMessage(failure, role: .source, packing: true)
        case .unpack: title = Strings.archiveMessage(failure, role: .archive, packing: false)
        default: title = Strings.message(for: failure)
        }
        return DialogContent(
            title: title, detail: retryHelps ? Strings.failureQuestion : Strings.failureQuestionWithoutRetry, buttons: buttons)
    }

    /// Deleting for good is never reached by Enter or Esc.
    static func deletion(_ urls: [URL]) -> DialogContent {
        DialogContent(
            title: Strings.confirmDeletion(urls), detail: Strings.confirmDeletionDetail(urls),
            buttons: [
                Button(title: Strings.cancel, choice: .cancel, isDefault: true, isCancel: true),
                Button(title: Strings.deleteForGood, choice: .delete, isDestructive: true),
            ])
    }

    /// A sheet that only tells: after a job, for what never was a question.
    static func notice(_ title: String, detail: String? = nil) -> DialogContent {
        DialogContent(
            title: title, detail: detail,
            buttons: [Button(title: Strings.ok, choice: .ok, isDefault: true, isCancel: true)])
    }
}

// MARK: - Presenting

/// A dialog on screen. `close` takes it away without answering.
@MainActor
protocol DialogHandle: AnyObject {
    func close()
    /// Puts the dialog in front of everything else of the app: a click on the job that waits for it.
    func bringToFront()
}

/// Puts a dialog on screen: as a sheet on `window`, or as a free panel without one. `answer` runs on a click; tests
/// replace the presenter, so that nothing reaches the screen.
@MainActor
protocol DialogPresenter: AnyObject {
    func present(_ content: DialogContent, on window: NSWindow?, answer: @escaping (DialogAnswer) -> Void) -> DialogHandle
}

/// Sheets and panels of AppKit. A sheet never activates the app; a free panel comes to the front only while the
/// app is active, so no dialog takes the focus from another app.
@MainActor
final class SheetPresenter: DialogPresenter {
    private final class Shown: DialogHandle {
        let panel: DialogPanel
        init(_ panel: DialogPanel) { self.panel = panel }

        func close() {
            if let parent = panel.sheetParent {
                parent.endSheet(panel)
            } else {
                panel.orderOut(nil)
            }
        }

        func bringToFront() {
            if let parent = panel.sheetParent {
                parent.deminiaturize(nil)
                parent.makeKeyAndOrderFront(nil)
            } else {
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    func present(_ content: DialogContent, on window: NSWindow?, answer: @escaping (DialogAnswer) -> Void) -> DialogHandle {
        let panel = DialogPanel(content: content, answer: answer)
        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            if NSApp.isActive { panel.makeKeyAndOrderFront(nil) } else { panel.orderFront(nil) }
        }
        return Shown(panel)
    }
}

/// The views of one dialog. Enter presses the default button, Esc the cancel button.
final class DialogPanel: NSPanel {
    /// The panel grows with its content between these widths; longer names wrap or are cut in the middle. Only a
    /// button row that needs more widens it further.
    static let minWidth: CGFloat = 420
    static let maxWidth: CGFloat = 560

    private let answer: (DialogAnswer) -> Void
    private let content: DialogContent
    private(set) var buttons: [NSButton] = []
    private(set) var forAllBox: NSButton?
    private var answered = false

    init(content: DialogContent, answer: @escaping (DialogAnswer) -> Void) {
        self.content = content
        self.answer = answer
        // Titled, so that the panel can be key and has the frame of a sheet, but the content fills it: a free
        // panel (the question before quitting) would else carry an empty title strip on top.
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.minWidth, height: 160), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(kind)?.isHidden = true }
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        build()
    }

    /// Every text the panel shows, for tests.
    var texts: [String] {
        allViews(of: NSTextField.self).map(\.stringValue)
    }

    var images: [NSImageView] { allViews(of: NSImageView.self) }

    func press(_ button: NSButton) {
        guard let index = buttons.firstIndex(of: button) else { return }
        let choice = content.buttons[index].choice
        let forAll = choice != .cancel && forAllBox?.state == .on
        finish(DialogAnswer(choice: choice, forAll: forAll))
    }

    /// A key that nothing in the panel took beeps through the app's one place for sounds.
    override func noResponder(for eventSelector: Selector) {
        if eventSelector == #selector(NSResponder.keyDown(with:)) { Sound.beep() } else { super.noResponder(for: eventSelector) }
    }

    override func cancelOperation(_ sender: Any?) {
        guard let cancel = content.cancelButton else { return }
        finish(DialogAnswer(choice: cancel.choice, forAll: false))
    }

    private func finish(_ value: DialogAnswer) {
        guard !answered else { return }
        answered = true
        answer(value)
    }

    @objc private func buttonPressed(_ sender: NSButton) { press(sender) }

    private func allViews<T: NSView>(of type: T.Type) -> [T] {
        var found: [T] = []
        var pending: [NSView] = contentView.map { [$0] } ?? []
        while !pending.isEmpty {
            let view = pending.removeFirst()
            if let match = view as? T { found.append(match) }
            pending += view.subviews
        }
        return found
    }

    private static let margin: CGFloat = 20
    private static let iconSize: CGFloat = 48
    private static let iconGap: CGFloat = 16
    /// A text field's frame reaches this far beyond its text on either side (the inset of its cell); the column
    /// keeps it so that no frame lies in the margins.
    private static let fieldInset: CGFloat = 2
    /// The widest the text beside the icon gets.
    private static let textWidth = maxWidth - 2 * margin - iconSize - iconGap - 2 * fieldInset

    /// A text as wide as one line of it, up to the widest the column gets; beyond that it wraps. The width is
    /// fixed here because a wrapping text has no width of its own for the layout, so the panel would not grow for
    /// it and the text would wrap at whatever width was left.
    private func label(_ text: String, bold: Bool = false, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: secondary ? 11 : 12)
        if secondary { field.textColor = .secondaryLabelColor }
        let line = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 1_000)).width ?? Self.textWidth
        let width = min(ceil(line), Self.textWidth)
        field.preferredMaxLayoutWidth = width
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }

    /// One line that gives way at the maximum width with "…" in the middle, so that both ends of a name stay.
    private func nameLine(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .boldSystemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }

    /// Pinned by hand: the icon and the text column hold the leading edge, the buttons the trailing one, and the
    /// panel is as wide as the wider of the two needs, between `minWidth` and `maxWidth`. (A stack aligned to the
    /// trailing edge at a fixed width pushed everything to the right and the heading against the edge.)
    private func build() {
        let icon = NSImageView(image: NSApp?.applicationIconImage ?? NSImage(named: NSImage.cautionName) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        column.addArrangedSubview(label(content.title, bold: true))
        if let detail = content.detail { column.addArrangedSubview(label(detail)) }
        for side in content.sides { column.addArrangedSubview(sideView(side)) }
        if let title = content.forAllTitle {
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            forAllBox = box
            column.addArrangedSubview(box)
        }
        // Nothing wider than the column: a long name gives way there instead of pushing past the edge.
        for view in column.arrangedSubviews { view.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor).isActive = true }

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        for button in content.buttons {
            let view = NSButton(title: button.title, target: self, action: #selector(buttonPressed(_:)))
            view.bezelStyle = .push
            if button.isDefault {
                view.keyEquivalent = "\r"
            } else if button.isCancel {
                view.keyEquivalent = "\u{1b}"
            }
            view.hasDestructiveAction = button.isDestructive
            buttons.append(view)
        }
        // As on the Mac: the others from right to left in the order given, the default button on the far right.
        let defaultIndex = content.buttons.firstIndex(where: \.isDefault)
        let order = content.buttons.indices.reversed().filter { $0 != defaultIndex } + (defaultIndex.map { [$0] } ?? [])
        for index in order { row.addArrangedSubview(buttons[index]) }
        // Space presses the button with the focus: that is the default one, never the one that deletes.
        if let defaultIndex { initialFirstResponder = buttons[defaultIndex] }

        let container = NSView()
        for view in [icon, column, row] as [NSView] { container.addSubview(view) }
        let margin = Self.margin
        // The buttons are never cut: with many of them (two folders: five) the panel grows past `maxWidth`.
        let widest = max(Self.maxWidth, ceil(row.fittingSize.width) + 2 * margin)
        for button in buttons { button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let narrow = container.widthAnchor.constraint(equalToConstant: Self.minWidth)
        // Only as narrow as the content allows.
        narrow.priority = .defaultLow
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            icon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: margin),
            icon.topAnchor.constraint(equalTo: container.topAnchor, constant: margin),
            column.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Self.iconGap + Self.fieldInset),
            column.topAnchor.constraint(equalTo: container.topAnchor, constant: margin),
            column.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -margin - Self.fieldInset),
            row.topAnchor.constraint(greaterThanOrEqualTo: column.bottomAnchor, constant: margin),
            row.topAnchor.constraint(greaterThanOrEqualTo: icon.bottomAnchor, constant: margin),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -margin),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: margin),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -margin),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minWidth),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: widest),
            narrow,
        ])
        contentView = container
        setContentSize(container.fittingSize)
    }

    private func sideView(_ side: DialogContent.Side) -> NSView {
        let type: UTType
        switch side.kind {
        case .folder: type = .folder
        case .package: type = UTType(filenameExtension: side.fileExtension) ?? .package
        case .file: type = side.fileExtension.isEmpty ? .data : (UTType(filenameExtension: side.fileExtension) ?? .data)
        }
        let icon = NSImageView(image: NSWorkspace.shared.icon(for: type))
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let lines = NSStackView()
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 2
        lines.addArrangedSubview(label(side.label, secondary: true))
        lines.addArrangedSubview(nameLine(side.name))
        let facts = NSStackView()
        facts.orientation = .horizontal
        facts.spacing = 8
        facts.addArrangedSubview(label(side.date))
        if let size = side.size { facts.addArrangedSubview(label(size)) }
        if side.isNewer {
            let newer = label(Strings.newer, bold: true)
            newer.textColor = .controlAccentColor
            facts.addArrangedSubview(newer)
        }
        lines.addArrangedSubview(facts)
        let row = NSStackView(views: [icon, lines])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return row
    }
}

// MARK: - The queue

/// Shows the dialogs of all jobs, one at a time per window: a dialog for a window that shows a sheet already (of
/// any kind) waits its turn. A dialog meant for a window that is closed or minimized goes to the front browser
/// window, without one it is a free panel. A window that closes under a dialog hands it on unanswered. Main
/// thread only; it never waits for anything.
@MainActor
final class DialogQueue {
    static let shared = DialogQueue(presenter: SheetPresenter())

    var presenter: DialogPresenter
    /// The browser window a dialog goes to when its own window is gone. The window manager sets it.
    var frontWindow: () -> NSWindow? = { nil }
    /// Whether a window shows a sheet that is not one of these dialogs; tests replace it.
    var hasOtherSheet: (NSWindow) -> Bool = { $0.attachedSheet != nil }
    /// The center's changes, handed on; `follow` takes the center's own `onChange`.
    var onJobsChanged: (() -> Void)?
    /// Jobs started by a window whose end has not been shown yet: the center is idle a turn before the window shows
    /// the end. Tests wait for both.
    private(set) var unshownEnds = 0
    func runStarted() { unshownEnds += 1 }
    func endShown() { unshownEnds = max(unshownEnds - 1, 0) }

    /// Whether the app is in front; a question that shows while it is not makes the Dock icon jump once.
    var isAppActive: () -> Bool = { true }
    /// Makes the Dock icon jump. Does nothing but in the app, which sets it; never in a test.
    var requestAttention: () -> Void = {}

    private final class Request {
        let content: DialogContent
        let window: @MainActor () -> NSWindow?
        weak var owner: OperationDialogs?
        let deliver: (DialogAnswer) -> Void
        /// Told when the user, and not the app, gave the answer.
        var byUser: ((DialogAnswer) -> Void)?
        var handle: DialogHandle?
        /// Where it is shown; `nil` while waiting or as a free panel.
        weak var target: NSWindow?
        var isShown = false
        /// Counts its presentations: a click on an earlier one, closed since, is no answer.
        var presentation = 0
        /// A window that closed under it: never again.
        weak var excluded: NSWindow?

        init(content: DialogContent, window: @escaping @MainActor () -> NSWindow?, owner: OperationDialogs?, deliver: @escaping (DialogAnswer) -> Void) {
            self.content = content
            self.window = window
            self.owner = owner
            self.deliver = deliver
        }
    }

    /// In the order they came; shown ones too.
    private var requests: [Request] = []
    private var isQuitting = false
    private var observers: [NSObjectProtocol] = []
    private var pumpScheduled = false

    // Binding jobs to their dialogs, for a cancel of the job.
    private weak var center: OperationCenter?
    private var binding: (token: Int, dialogs: OperationDialogs)?
    private var nextToken = 0
    private var known: Set<Int> = []
    private var bound: [Int: Weak] = [:]

    private final class Weak {
        weak var dialogs: OperationDialogs?
        init(_ dialogs: OperationDialogs) { self.dialogs = dialogs }
    }

    init(presenter: DialogPresenter) {
        self.presenter = presenter
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self?.windowWillClose(window) }
        })
        observers.append(center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedulePump() }
        })
    }

    /// Dialogs that wait for their turn, for tests.
    var waitingCount: Int { requests.filter { !$0.isShown }.count }

    /// Shows `content` once it is its turn; `deliver` gets exactly one answer: the button, or cancel when the
    /// owner's job is cancelled or the app quits.
    func show(
        _ content: DialogContent, window: @escaping @MainActor () -> NSWindow?, owner: OperationDialogs? = nil,
        byUser: ((DialogAnswer) -> Void)? = nil, deliver: @escaping (DialogAnswer) -> Void
    ) {
        if owner?.isCancelled == true {
            deliver(.cancel)
            return
        }
        if isQuitting {
            deliver(Self.answerWhileQuitting(content, owner: owner))
            return
        }
        let request = Request(content: content, window: window, owner: owner, deliver: deliver)
        request.byUser = byUser
        requests.append(request)
        pump()
    }

    /// The question that the job `id` waits for comes to the front, if it is on screen; one that waits for its turn
    /// stays where it is.
    func bringToFront(job id: Int) {
        guard let owner = bound[id]?.dialogs else { return }
        requests.first { $0.owner === owner && $0.isShown }?.handle?.bringToFront()
    }

    /// The user cancelled job `id` (its ✕): what it leaves behind is given up.
    func userCancelled(job id: Int) { bound[id]?.dialogs?.userGaveUpAll() }

    /// What the window that started job `id` asked for; nil for jobs no window's dialogs belong to.
    func kind(of id: Int) -> JobKind? { bound[id]?.dialogs?.kind }

    /// Every dialog of `owner` closes, its questions are answered with cancel.
    func withdraw(_ owner: OperationDialogs) {
        end(requests.filter { $0.owner === owner }, with: .cancel)
    }

    /// The app quits: every question is answered, and none is shown any more. Nobody can be asked now, so the
    /// questions of a reception's hand-off keep what has arrived ("Beide behalten", "Überspringen"); every other
    /// question is answered with cancel.
    func answerAll() {
        isQuitting = true
        let ending = requests
        guard !ending.isEmpty else { return }
        requests.removeAll()
        for request in ending {
            request.handle?.close()
            request.handle = nil
            request.deliver(Self.answerWhileQuitting(request.content, owner: request.owner))
        }
    }

    private static func answerWhileQuitting(_ content: DialogContent, owner: OperationDialogs?) -> DialogAnswer {
        guard owner?.kind == .transfer(.receive) else { return .cancel }
        if content.buttons.contains(where: { $0.choice == .keepBoth }) {
            return DialogAnswer(choice: .keepBoth, forAll: content.forAllTitle != nil)
        }
        if content.buttons.contains(where: { $0.choice == .skip }) { return DialogAnswer(choice: .skip, forAll: false) }
        return .cancel
    }

    private func end(_ ending: [Request], with answer: DialogAnswer) {
        guard !ending.isEmpty else { return }
        requests.removeAll { request in ending.contains { $0 === request } }
        for request in ending {
            request.handle?.close()
            request.handle = nil
            request.deliver(answer)
        }
        pump()
    }

    private func answered(_ request: Request, presentation: Int, _ answer: DialogAnswer) {
        // A click on a dialog that was closed or answered meanwhile is no answer.
        guard request.isShown, request.presentation == presentation, requests.contains(where: { $0 === request })
        else { return }
        request.byUser?(answer)
        end([request], with: answer)
    }

    private func usable(_ window: NSWindow?, for request: Request) -> NSWindow? {
        guard let window, window !== request.excluded, !window.isMiniaturized else { return nil }
        return window
    }

    private func pump() {
        var busy = Set(requests.filter(\.isShown).map { $0.target.map(ObjectIdentifier.init) })
        for request in requests where !request.isShown {
            let target = usable(request.window(), for: request) ?? usable(frontWindow(), for: request)
            let key = target.map(ObjectIdentifier.init)
            // Later dialogs for the same window keep their order.
            guard !busy.contains(key) else { continue }
            busy.insert(key)
            if let target, hasOtherSheet(target) { continue }
            request.isShown = true
            request.target = target
            request.presentation += 1
            if request.presentation == 1 { askForAttention() }
            let presentation = request.presentation
            request.handle = presenter.present(request.content, on: target) { [weak self, weak request] answer in
                guard let self, let request else { return }
                self.answered(request, presentation: presentation, answer)
            }
        }
    }

    /// Once per question, when it shows while the app is not in front.
    func askForAttention() {
        if !isAppActive() { requestAttention() }
    }

    private func schedulePump() {
        guard !pumpScheduled, !requests.isEmpty else { return }
        pumpScheduled = true
        // After the window's own handlers: a closed window then counts as closed.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pumpScheduled = false
                self?.pump()
            }
        }
    }

    private func windowWillClose(_ window: NSWindow?) {
        guard let window else { return }
        for request in requests where request.isShown && request.target === window {
            request.handle?.close()
            request.handle = nil
            request.isShown = false
            request.target = nil
            request.excluded = window
        }
        schedulePump()
    }

    // MARK: Jobs

    /// Follows the jobs of `center`, so that a job that is cancelled closes its dialogs. Takes the center's
    /// `onChange` and hands every change on to `onJobsChanged`.
    func follow(_ center: OperationCenter) {
        self.center = center
        known = Set(center.jobs.map(\.id))
        center.onChange = { [weak self] in self?.jobsChanged() }
    }

    /// Starts a job with `call`; the job it starts belongs to `dialogs`. The center makes the job and tells about
    /// it before `call` first waits, so nothing else can start a job in between.
    func run<T>(_ dialogs: OperationDialogs, _ call: () async -> T) async -> T {
        nextToken += 1
        let token = nextToken
        binding = (token, dialogs)
        let result = await call()
        if binding?.token == token { binding = nil }
        return result
    }

    private func jobsChanged() {
        if let center {
            let jobs = center.jobs
            if let (_, dialogs) = binding, let new = jobs.last(where: { !known.contains($0.id) }) {
                bound[new.id] = Weak(dialogs)
                binding = nil
            }
            known = Set(jobs.map(\.id))
            // A question never outlives its job: a job that is cancelled, or has ended in any phase, closes its
            // dialogs, and its worker gets its answer.
            var ending: [OperationDialogs] = []
            for (id, entry) in bound {
                guard let dialogs = entry.dialogs else {
                    bound[id] = nil
                    continue
                }
                guard jobs.first(where: { $0.id == id })?.isCancelled != false else { continue }
                bound[id] = nil
                ending.append(dialogs)
            }
            if !ending.isEmpty {
                // Not from inside the center's notice.
                DispatchQueue.main.async { MainActor.assumeIsolated { ending.forEach { $0.cancel() } } }
            }
        }
        onJobsChanged?()
    }
}

// MARK: - The decider

/// The user's side of one job. The job's worker thread calls it and waits; the question goes to the main thread
/// and into the `DialogQueue`, and the answer comes back through a slot that takes exactly one answer: the
/// button, or cancel when the job is cancelled or the app quits. The main thread never waits for the worker.
final class OperationDialogs: TransferDecider, @unchecked Sendable {
    private let window: @MainActor () -> NSWindow?
    let kind: JobKind
    private let queue: DialogQueue
    private let lock = NSLock()
    private var cancelled = false
    private var given = GivenUp()

    /// What the user, and only the user, gave up of the job's items: by ✕ or "Abbrechen" all of them, by
    /// "Überspringen" in the question about a taken name that item (with "for all" every later one the transfer
    /// skipped by that answer). Answers the app gives (while quitting, for a cancelled job) give up nothing.
    struct GivenUp: Equatable, Sendable {
        var all = false
        /// Paths of the items the user answered "Überspringen" for.
        var paths: Set<String> = []
        /// The pairs for which the user's "Überspringen" holds for all.
        var pairsForAll: Set<Conflict.Pair> = []

        /// The paths of what `skips` (the job's skips after questions about a taken name) let go on the user's
        /// word: asked and answered by the user, or skipped by a "for all" the user gave. Nothing that failed.
        func paths(of skips: [ConflictSkip]) -> Set<String> {
            Set(skips.filter { skip in
                skip.byEarlierAnswer ? pairsForAll.contains(skip.pair) : paths.contains(skip.source.path)
            }.map(\.source.path))
        }
    }

    var givenUp: GivenUp {
        lock.lock()
        defer { lock.unlock() }
        return given
    }

    @MainActor
    func userGaveUpAll() {
        lock.lock()
        given.all = true
        lock.unlock()
    }

    @MainActor
    private func userAnswered(_ answer: DialogAnswer, about conflict: Conflict?) {
        lock.lock()
        defer { lock.unlock() }
        switch answer.choice {
        case .cancel:
            given.all = true
        case .skip:
            // Only the question about a taken name; "Überspringen" after a failure gives up nothing.
            guard let conflict else { return }
            given.paths.insert(conflict.source.url.path)
            // The first "for all" of a pair is the one the transfer keeps; it asks no more for that pair.
            if answer.forAll { given.pairsForAll.insert(conflict.pair) }
        default:
            break
        }
    }

    /// `window` is the window the job was started from, `nil` once it is closed.
    @MainActor
    init(window: @escaping @MainActor () -> NSWindow?, kind: JobKind = .trash, queue: DialogQueue? = nil) {
        self.window = window
        self.kind = kind
        self.queue = queue ?? .shared
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// The job is cancelled: its dialogs close, waiting and later questions are answered with cancel.
    @MainActor
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        queue.withdraw(self)
    }

    func resolve(_ conflict: Conflict) -> (choice: ConflictChoice, forAll: Bool)? {
        let answer = ask(about: conflict) { .conflict(conflict) }
        switch answer.choice {
        case .keepBoth: return (.keepBoth, answer.forAll)
        case .replace: return (.replace, answer.forAll)
        case .merge: return (.merge, answer.forAll)
        case .skip: return (.skip, answer.forAll)
        default: return nil
        }
    }

    func handle(_ failure: FileFailure) -> FailureChoice {
        let kind = kind
        switch ask({ .failure(failure, during: kind) }).choice {
        case .retry: return .retry
        case .skip: return .skip
        default: return .cancel
        }
    }

    func confirmPermanentDeletion(of urls: [URL]) -> Bool {
        ask { .deletion(urls) }.choice == .delete
    }

    /// On the job's thread: blocks until the one answer.
    private func ask(about conflict: Conflict? = nil, _ content: @escaping @MainActor () -> DialogContent) -> DialogAnswer {
        if isCancelled { return .cancel }
        let slot = AnswerSlot()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.queue.show(
                    content(), window: self.window, owner: self,
                    byUser: { self.userAnswered($0, about: conflict) }
                ) { slot.answer($0) }
            }
        }
        return slot.wait()
    }
}

/// Takes the first answer and hands it to the one thread that waits for it; later answers are dropped.
final class AnswerSlot: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: DialogAnswer?

    func answer(_ answer: DialogAnswer) {
        lock.lock()
        guard value == nil else {
            lock.unlock()
            return
        }
        value = answer
        lock.unlock()
        semaphore.signal()
    }

    func wait() -> DialogAnswer {
        semaphore.wait()
        lock.lock()
        defer { lock.unlock() }
        return value ?? .cancel
    }
}
