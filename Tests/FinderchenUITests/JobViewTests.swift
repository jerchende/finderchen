import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// The jobs in the status bar: what is shown is worked out once by the board, the views only show it.
@MainActor
final class JobViewTests: XCTestCase {
    private func job(
        _ id: Int, _ action: UndoEntry.Action = .copy(12), _ state: OperationCenter.State = .running,
        items: Int = 3, total totalItems: Int = 12, bytes: Int64 = 1_200_000_000, totalBytes: Int64 = 4_500_000_000,
        cancelled: Bool = false, queued: Bool = false
    ) -> OperationCenter.Job {
        OperationCenter.Job(
            id: id, action: action, folder: URL(fileURLWithPath: "/ziel"), state: state,
            progress: TransferProgress(items: items, totalItems: totalItems, bytes: bytes, totalBytes: totalBytes),
            isCancelled: cancelled, isQueued: queued)
    }

    // MARK: - Texts

    func testARunningCopyShowsItemsAndBytesWithBarPauseAndCancel() {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        view.update([job(1)])
        XCTAssertEqual(view.text, "Kopiere 3 von 12 · 1,2 von 4,5 GB")
        XCTAssertEqual(try XCTUnwrap(view.fraction), 1.2 / 4.5, accuracy: 0.001)
        XCTAssertTrue(view.isBarShown)
        XCTAssertTrue(view.isPauseShown)
        XCTAssertEqual(view.pauseLabel, "Pause")
        XCTAssertTrue(view.isCancelShown)
        XCTAssertNil(view.waitingText)
        XCTAssertFalse(view.isHidden)
        view.update([OperationCenter.Job]())
        XCTAssertTrue(view.isHidden)
        XCTAssertNil(view.text)
    }

    func testEveryKindAndStateHasItsText() {
        func text(_ item: JobItem) -> String { item.text }
        XCTAssertEqual(text(.job(job(1, bytes: 0, totalBytes: 0))), "Kopiere 3 von 12")
        XCTAssertEqual(text(.job(job(1, .move(12)))), "Verschiebe 3 von 12 · 1,2 von 4,5 GB")
        XCTAssertEqual(text(.job(job(1, .trash(12), bytes: 0, totalBytes: 0))), "In den Papierkorb: 3 von 12")
        XCTAssertEqual(text(.job(job(1, .copy(2), items: 0, total: 0, bytes: 0, totalBytes: 0), kind: .undo)), "Nehme zurück …")
        XCTAssertEqual(text(.job(job(1, .copy(12), bytes: 0, totalBytes: 0), kind: .undo)), "Nehme zurück 3 von 12")
        XCTAssertEqual(text(.job(job(1, .rename, items: 0, total: 0, bytes: 0, totalBytes: 0))), "Benenne um …")
        XCTAssertEqual(text(.job(job(1, .newFolder, items: 0, total: 0, bytes: 0, totalBytes: 0))), "Lege Ordner an …")
        XCTAssertEqual(text(.job(job(1, .copy(1), items: 0, total: 1, bytes: 512_000, totalBytes: 900_000))), "Kopiere 0 von 1 · 512 von 900 KB")
        XCTAssertEqual(text(.job(job(1, .copy(1), items: 0, total: 1, bytes: 300, totalBytes: 800))), "Kopiere 0 von 1 · 300 von 800 Byte")
        XCTAssertEqual(text(.job(job(1, state: .preparing))), "Kopieren: Bereite vor …")
        XCTAssertEqual(text(.job(job(1, state: .waiting))), "Kopieren: Wartet")
        XCTAssertEqual(text(.job(job(1, state: .paused))), "Kopieren: Pausiert")
        XCTAssertEqual(text(.job(job(1, .move(2), state: .asking))), "Verschieben: Wartet auf deine Antwort")
        XCTAssertEqual(text(.job(job(1, cancelled: true))), "Kopieren: Wird abgebrochen …")
        XCTAssertEqual(text(.reception(id: 1, files: 3)), "Empfange 3 Dateien …")
        XCTAssertEqual(text(.reception(id: 1, files: 1, ending: true)), "Empfangen: Wird abgebrochen …")
    }

    private func job(_ id: Int, _ action: UndoEntry.Action = .copy(12), state: OperationCenter.State) -> OperationCenter.Job {
        job(id, action, state)
    }

    func testPauseOnlyWherePauseDoesSomethingAndNothingAfterACancel() {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        view.update([job(1, .rename, items: 0, total: 0, bytes: 0, totalBytes: 0)])
        XCTAssertFalse(view.isPauseShown, "a rename cannot be paused")
        XCTAssertFalse(view.isCancelShown, "nor cancelled")
        view.update([job(1, state: .paused)])
        XCTAssertTrue(view.isPauseShown)
        XCTAssertEqual(view.pauseLabel, "Fortsetzen")
        view.update([.reception(id: 4, files: 2)])
        XCTAssertFalse(view.isPauseShown)
        XCTAssertTrue(view.isCancelShown)
        XCTAssertFalse(view.isBarShown)
        view.update([job(1, cancelled: true)])
        XCTAssertFalse(view.isCancelEnabled)
        XCTAssertFalse(view.isPauseEnabled)
    }

    // MARK: - Buttons

    func testTheButtonsActOnTheJobThatWasMeantAlsoWhenTheListChangesUnderTheMouse() {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        var done: [(JobCommand, JobItem.Key)] = []
        view.perform = { done.append(($0, $1)) }
        view.update([job(1), job(2, state: .waiting)])
        view.press(.pause) { view.update([job(2), job(1, state: .waiting)]) }
        view.press(.cancel) { view.update([job(3)]) }
        XCTAssertEqual(done.map(\.0), [.pause, .cancel])
        XCTAssertEqual(done.map(\.1), [.job(1), .job(2)])
        XCTAssertTrue(view.isCancelEnabled, "job 3 was not meant")
        view.press(.cancel) {}
        XCTAssertEqual(done.last?.1, .job(3))
        XCTAssertFalse(view.isCancelEnabled, "off from the click on")
        XCTAssertFalse(view.isPauseEnabled)
        view.update([job(3)])
        XCTAssertFalse(view.isCancelEnabled, "also before the center says it is cancelled")
        view.update([job(4)])
        XCTAssertTrue(view.isCancelEnabled, "another job has its own buttons")
        view.update([job(4, state: .paused)])
        view.press(.pause) {}
        XCTAssertEqual(done.last?.0, .resume)
        view.update([.reception(id: 7, files: 2)])
        view.press(.cancel) {}
        XCTAssertEqual(done.last?.0, .cancel)
        XCTAssertEqual(done.last?.1, .reception(7))
    }

    func testAClickOnAQuestionThatWaitsBringsItToTheFront() {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        var done: [(JobCommand, JobItem.Key)] = []
        view.perform = { done.append(($0, $1)) }
        view.update([job(1)])
        view.press(.text) {}
        XCTAssertTrue(done.isEmpty, "only a question can be brought to the front")
        view.update([job(1, state: .asking)])
        view.press(.text) {}
        XCTAssertEqual(done.map(\.0), [.showQuestion])
        XCTAssertEqual(done.map(\.1), [.job(1)])
    }

    // MARK: - The list of the others

    func testTheOthersAreInAListThatUpdatesWhileOpenAndClosesWhenNothingIsLeft() throws {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        var presented = 0
        var closed = 0
        view.presentList = { _, _ in presented += 1 }
        view.closeList = { closed += 1 }
        var done: [(JobCommand, JobItem.Key)] = []
        view.perform = { done.append(($0, $1)) }
        view.update([job(1), job(2, state: .waiting), job(3, .move(1), state: .waiting)])
        XCTAssertEqual(view.waitingText, "+ 2 weitere")
        view.press(.more) {}
        XCTAssertEqual(presented, 1)
        XCTAssertTrue(view.isListOpen)
        XCTAssertEqual(view.list.texts, ["Kopieren: Wartet", "Verschieben: Wartet"])
        // Every row cancels its own job, whatever happens to the list meanwhile.
        let row = try XCTUnwrap(view.list.row(.job(3)))
        row.press(.cancel) { view.update([job(1), job(3, .move(1), state: .waiting), job(2, state: .waiting)]) }
        XCTAssertEqual(done.map(\.1), [.job(3)])
        XCTAssertEqual(view.list.texts, ["Verschieben: Wartet", "Kopieren: Wartet"])
        try XCTUnwrap(view.list.row(.job(2))).press(.pause) {}
        XCTAssertEqual(done.last?.0, .pause)
        XCTAssertEqual(done.last?.1, .job(2))
        view.update([job(1), job(2, state: .waiting)])
        XCTAssertEqual(view.waitingText, "+ 1 weitere")
        XCTAssertEqual(view.list.texts, ["Kopieren: Wartet"])
        view.update([job(1)])
        XCTAssertNil(view.waitingText)
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(view.isListOpen)
    }

    // MARK: - VoiceOver

    func testVoiceOverCanReadJobAndPercentAndIsNotToldEveryChange() {
        let bar = StatusBar(frame: NSRect(x: 0, y: 0, width: 600, height: StatusBar.height))
        var announced: [String] = []
        bar.announce = { announced.append($0) }
        bar.jobView.update([job(1)])
        XCTAssertEqual(bar.jobView.accessibilityLabel(), "Kopiere 3 von 12 · 1,2 von 4,5 GB, 27 Prozent")
        XCTAssertEqual(bar.jobView.accessibilityRole(), .group)
        for done in 4...12 { bar.jobView.update([job(1, items: done)]) }
        XCTAssertEqual(announced, [])
        bar.jobView.update([job(1, bytes: 0, totalBytes: 0)])
        XCTAssertEqual(bar.jobView.accessibilityLabel(), "Kopiere 3 von 12, 25 Prozent")
    }

    // MARK: - Layout

    func testInANarrowBarTheFreeSpaceGoesFirstThenTheTextNeverTheButtons() throws {
        let bar = StatusBar(frame: NSRect(x: 0, y: 0, width: 900, height: StatusBar.height))
        bar.update(filter: "", shown: 20, total: 20, selected: 0)
        bar.freeBytes = 4_321_000
        bar.jobView.update([job(1), job(2, state: .waiting)])
        bar.layoutSubtreeIfNeeded()
        let wide = bar.frames
        XCTAssertEqual(wide.jobText.width, bar.jobView.textWidth, accuracy: 1, "room for all")
        XCTAssertFalse(wide.freeSpaceHidden)

        for width: CGFloat in [520, 400, 320, 240] {
            bar.frame.size.width = width
            bar.layoutSubtreeIfNeeded()
            let f = bar.frames
            for button in f.buttons {
                XCTAssertGreaterThanOrEqual(button.minX, 0, "\(width)")
                XCTAssertLessThanOrEqual(button.maxX, width, "\(width)")
                XCTAssertGreaterThan(button.width, 10, "\(width): buttons keep their size")
            }
            XCTAssertLessThanOrEqual(f.left.maxX, f.jobView.minX + 0.5, "\(width): the counts never cover the jobs")
        }
        bar.frame.size.width = 520
        bar.layoutSubtreeIfNeeded()
        XCTAssertTrue(bar.frames.freeSpaceHidden, "the counts give way first")
        XCTAssertEqual(bar.frames.jobText.width, bar.jobView.textWidth, accuracy: 1)

        // A message and a job stand side by side; with too little room both are cut, neither hidden.
        bar.messageDuration = 60
        bar.showMessage("„Ein ziemlich langer Name.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück.")
        bar.frame.size.width = 420
        bar.layoutSubtreeIfNeeded()
        let f = bar.frames
        XCTAssertGreaterThan(f.left.width, 60, "the message stays")
        XCTAssertGreaterThan(f.jobText.width, 60, "the job stays")
        XCTAssertLessThanOrEqual(f.left.maxX, f.jobView.minX + 0.5)
        XCTAssertFalse(bar.jobView.isHidden)
        XCTAssertNotNil(bar.messageText)
    }

    func testAtTheSmallestWidthWithALongFilterAMessageAndTwoJobsEveryButtonIsInReach() throws {
        let width: CGFloat = 320  // the smallest width of the list
        let bar = StatusBar(frame: NSRect(x: 0, y: 0, width: width, height: StatusBar.height))
        bar.update(filter: "Urlaubsfotos Sommer am Meer mit allen Kindern", shown: 3, total: 20, selected: 0)
        bar.freeBytes = 4_321_000
        bar.messageDuration = 60
        bar.showMessage("„Ein ziemlich langer Name.txt“ in den Papierkorb gelegt. ⌘Z holt es zurück.")
        bar.jobView.update([job(1), job(2, state: .waiting)])
        for current in [width, 400, 600, 900] {
            bar.frame.size.width = current
            bar.layoutSubtreeIfNeeded()
            let f = bar.frames
            let chip = try XCTUnwrap(f.chip)
            let clear = try XCTUnwrap(f.chipButton)
            var buttons = f.buttons
            buttons.append(clear)
            XCTAssertEqual(f.buttons.count, 3, "pause, ✕ and the others")
            for button in buttons {
                XCTAssertGreaterThanOrEqual(button.minX, 0, "\(current)")
                XCTAssertLessThanOrEqual(button.maxX, current, "\(current)")
                XCTAssertGreaterThanOrEqual(button.width, 18, "\(current): buttons keep their size")
            }
            XCTAssertLessThanOrEqual(chip.maxX, f.left.minX + 0.5, "\(current)")
            XCTAssertLessThanOrEqual(f.left.maxX, f.jobView.minX + 0.5, "\(current)")
            for (index, a) in buttons.enumerated() {
                for b in buttons[(index + 1)...] { XCTAssertFalse(a.intersects(b), "\(current): \(a) \(b)") }
            }
        }
        bar.frame.size.width = width
        bar.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(bar.frames.chip?.width ?? 0, 31, "the chip keeps a little of its text")
        bar.clearMessage()
        bar.frame.size.width = 900
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.frames.jobText.width, bar.jobView.textWidth, accuracy: 1, "the counts give way before the job")
    }

    // MARK: - The board

    private final class Clock {
        var pending: [(TimeInterval, () -> Void)] = []
        func fire() {
            let due = pending
            pending = []
            due.forEach { $0.1() }
        }
    }

    func testAJobIsShownAfterHalfASecondWithOneSingleShotEach() {
        var jobs: [OperationCenter.Job] = []
        var receptions: [(id: Int, files: Int)] = []
        let clock = Clock()
        let board = JobBoard(jobs: { jobs }, receptions: { receptions }, kind: { _ in nil })
        board.schedule = { clock.pending.append(($0, $1)) }
        var changes = 0
        board.onChange = { changes += 1 }
        jobs = [job(1)]
        board.refresh()
        board.refresh()
        XCTAssertEqual(board.items, [])
        XCTAssertEqual(clock.pending.map(\.0), [0.5], "one shot for the job, not one per change")
        clock.fire()
        XCTAssertEqual(board.items.map(\.key), [.job(1)])
        XCTAssertEqual(changes, 1)
        // A quick job that ended before its half second never shows.
        jobs = [job(1), job(2, .rename)]
        board.refresh()
        jobs = [job(1)]
        board.refresh()
        clock.fire()
        XCTAssertEqual(board.items.map(\.key), [.job(1)])
        // Progress changes what is shown; nothing else does.
        let before = changes
        board.refresh()
        XCTAssertEqual(changes, before)
        jobs = [job(1, items: 4)]
        board.refresh()
        XCTAssertEqual(changes, before + 1)
        receptions = [(id: 9, files: 2)]
        board.refresh()
        clock.fire()
        XCTAssertEqual(board.items.map(\.key), [.job(1), .reception(9)])
        jobs = []
        receptions = []
        board.refresh()
        XCTAssertEqual(board.items, [])
        XCTAssertTrue(clock.pending.isEmpty)
    }

    func testTheJobThatRunsInTheQueueLeadsElseTheOldestShown() {
        var jobs: [OperationCenter.Job] = []
        let clock = Clock()
        let board = JobBoard(jobs: { jobs }, receptions: { [] }, kind: { $0 == 4 ? .undo : nil })
        board.schedule = { clock.pending.append(($0, $1)) }
        jobs = [
            job(1, state: .waiting), job(2, .move(1)), job(3, state: .paused),
            job(4, .copy(2), .running, queued: true),
        ]
        board.refresh()
        clock.fire()
        XCTAssertEqual(board.items.map(\.key), [.job(4), .job(1), .job(2), .job(3)], "not the move on its lane")
        XCTAssertEqual(board.items.first?.text, "Nehme zurück 3 von 12 · 1,2 von 4,5 GB")
        jobs = [job(1, state: .waiting), job(2, .move(1)), job(3, state: .paused)]
        board.refresh()
        XCTAssertEqual(board.items.map(\.key), [.job(1), .job(2), .job(3)], "nothing in the queue: the oldest")
        jobs = [job(1, .copy(12), .waiting, queued: true), job(2, .move(1)), job(3, state: .paused)]
        board.refresh()
        XCTAssertEqual(board.items.map(\.key), [.job(1), .job(2), .job(3)], "only one that runs leads")
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        view.update(board.items)
        XCTAssertEqual(view.waitingText, "+ 2 weitere", "running and paused ones are counted too")
    }

    func testTheListOfTheOthersScrollsAndFollowsWhileOpen() throws {
        let view = JobView(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        var sizes: [NSSize] = []
        view.presentList = { list, _ in list.onSizeChange = { sizes.append($0) } }
        view.closeList = {}
        view.update([job(0)] + (1...3).map { job($0, state: .waiting) })
        view.press(.more) {}
        let small = view.list.frame.size
        XCTAssertEqual(small.height, 3 * JobListView.rowHeight + 2 * JobListView.inset)
        view.update([job(0)] + (1...40).map { job($0, state: .waiting) })
        XCTAssertEqual(view.list.texts.count, 40)
        let large = view.list.frame.size
        XCTAssertEqual(large.height, CGFloat(JobListView.maximumRows) * JobListView.rowHeight + 2 * JobListView.inset)
        XCTAssertEqual(sizes, [large], "the popover follows while open")
        XCTAssertEqual(view.list.contentHeight, 40 * JobListView.rowHeight, "every row can be scrolled to")
        XCTAssertTrue(view.list.scrollView.hasVerticalScroller)
        let last = try XCTUnwrap(view.list.row(.job(40)))
        XCTAssertGreaterThan(last.frame.maxY, large.height, "beyond the visible part")
        XCTAssertTrue(last.isDescendant(of: view.list.scrollView))
        // A scroller that is always shown ("Rollbalken immer anzeigen") never covers ✕.
        view.list.scrollView.scrollerStyle = .legacy
        view.list.scrollView.autohidesScrollers = false
        view.list.layoutSubtreeIfNeeded()
        let cross = last.convert(last.cancelButton.frame, to: view.list.scrollView)
        let scroller = try XCTUnwrap(view.list.scrollView.verticalScroller)
        XCTAssertFalse(scroller.isHidden)
        XCTAssertLessThanOrEqual(cross.maxX, scroller.frame.minX)
        view.update([job(0)] + (1...2).map { job($0, state: .waiting) })
        XCTAssertEqual(sizes.last?.height, 2 * JobListView.rowHeight + 2 * JobListView.inset)
    }

    // MARK: - In the windows

    func testARealCopyThatAsksIsShownAndItsQuestionComesToTheFrontOnAClick() throws {
        let scratch = try Scratch()
        try scratch.file("quelle/x.txt", size: 2)
        try scratch.file("ziel/x.txt", size: 1)
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        manager.isShowingJobs = { _ in true }
        let target = scratch.url.appendingPathComponent("ziel")
        let window = manager.newWindow(at: target)
        window.waitForRows(of: target)
        XCTAssertTrue(window.transfer([scratch.url.appendingPathComponent("quelle/x.txt")], kind: .copy, into: target))
        waitUntil { services.recorded.open.count == 1 }
        let view = window.list.statusBar.jobView
        waitUntil { view.text == "Kopieren: Wartet auf deine Antwort" }
        view.press(.text) {}
        XCTAssertEqual(services.recorded.open[0].broughtToFront, 1)
        view.press(.cancel) {}
        XCTAssertFalse(view.isCancelEnabled)
        waitUntil { services.isSettled }
        waitUntil { view.text == nil }
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("x.txt")).count, 1, "nothing was copied")
    }

    func testOnlyVisibleWindowsShowJobsAndAnUpdateLaysOutNoList() throws {
        let scratch = try Scratch()
        let services = try testServices(scratch)
        let manager = WindowManager(services: services, showsWindows: false)
        let a = manager.newWindow(at: try scratch.folder("a"))
        let b = manager.newWindow(at: try scratch.folder("b"))
        a.waitForRows(of: scratch.url.appendingPathComponent("a"))
        b.waitForRows(of: scratch.url.appendingPathComponent("b"))
        var hidden: Set<ObjectIdentifier> = [ObjectIdentifier(b)]
        manager.isShowingJobs = { !hidden.contains(ObjectIdentifier($0)) }
        a.window?.contentView?.layoutSubtreeIfNeeded()
        let table = a.list.table
        let layouts = table.layoutCount
        let clock = Clock()
        manager.jobs.schedule = { clock.pending.append(($0, $1)) }
        var jobs = [job(1)]
        manager.jobs.jobsSource = { jobs }
        manager.jobs.refresh()
        clock.fire()
        XCTAssertEqual(a.list.statusBar.jobView.text, "Kopiere 3 von 12 · 1,2 von 4,5 GB")
        XCTAssertNil(b.list.statusBar.jobView.text, "a window that is not visible does no work")
        let updates = b.list.statusBar.jobView.updates
        for done in 4...12 {
            jobs = [job(1, items: done)]
            manager.jobs.refresh()
            a.window?.contentView?.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(a.list.statusBar.jobView.text, "Kopiere 12 von 12 · 1,2 von 4,5 GB")
        XCTAssertEqual(table.layoutCount, layouts, "the list is not laid out for progress")
        XCTAssertEqual(b.list.statusBar.jobView.updates, updates)
        hidden = []
        manager.windowBecameVisible(b)
        XCTAssertEqual(b.list.statusBar.jobView.text, "Kopiere 12 von 12 · 1,2 von 4,5 GB")
    }

    func testPackingAndUnpackingHaveTheirOwnLinesInEveryState() {
        func text(_ item: JobItem) -> String { item.text }
        XCTAssertEqual(text(.job(job(1, .pack(12)))), "Packe 3 von 12 · 1,2 von 4,5 GB")
        XCTAssertEqual(text(.job(job(1, .unpack(12)))), "Entpacke 3 von 12 · 1,2 von 4,5 GB")
        XCTAssertEqual(text(.job(job(1, .pack(12), bytes: 0, totalBytes: 0), kind: .pack)), "Packe 3 von 12")
        XCTAssertEqual(text(.job(job(1, .unpack(1), items: 0, total: 0, bytes: 0, totalBytes: 0), kind: .unpack)), "Entpacke …")
        XCTAssertEqual(text(.job(job(1, .pack(2), state: .preparing))), "Packen: Bereite vor …")
        XCTAssertEqual(text(.job(job(1, .unpack(2), state: .waiting))), "Entpacken: Wartet")
        XCTAssertEqual(text(.job(job(1, .pack(2), state: .paused))), "Packen: Pausiert")
        XCTAssertEqual(text(.job(job(1, .unpack(2), state: .asking))), "Entpacken: Wartet auf deine Antwort")
        XCTAssertEqual(text(.job(job(1, .pack(2), cancelled: true))), "Packen: Wird abgebrochen …")
        // The undo of either is an undo.
        XCTAssertEqual(text(.job(job(1, .pack(2), bytes: 0, totalBytes: 0), kind: .undo)), "Nehme zurück 3 von 12")
        let item = JobItem.job(job(1, .pack(12)))
        XCTAssertTrue(item.canPause)
        XCTAssertTrue(item.canCancel)
    }
}
