import AppKit
import XCTest
@testable import FinderchenKit
@testable import FinderchenUI

/// "Im Finder zeigen" of other apps: what the files mean, which window shows them, and what is said when one cannot
/// be shown. No test brings an app or a window to the front: `bringBack` and `activate` only record.
@MainActor
final class RevealTests: XCTestCase {
    // MARK: - What the files mean

    private func targets(_ urls: URL...) -> [RevealTarget] { RevealTarget.targets(for: urls) }

    private func check(
        _ target: RevealTarget?, _ folder: URL, _ names: [String], missing: [String] = [], file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let target else { return XCTFail("no target", file: file, line: line) }
        XCTAssertTrue(target.folder.isSamePlace(as: folder), "\(target.folder.path) is not \(folder.path)", file: file, line: line)
        XCTAssertEqual(target.names, names, file: file, line: line)
        XCTAssertEqual(target.missing, missing, file: file, line: line)
    }

    func testFilesAreMarkedAndFoldersAreOpened() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        let file = try scratch.file("a/one.txt")
        let other = try scratch.file("a/two.txt")
        let elsewhere = try scratch.file("b/three.txt")
        check(targets(file).first, folder, ["one.txt"])
        check(targets(folder).first, folder, [])
        let several = targets(other, elsewhere, file, other)
        XCTAssertEqual(several.count, 2, "one entry for each folder")
        check(several.first, folder, ["two.txt", "one.txt"])
        check(several.last, scratch.url.appendingPathComponent("b"), ["three.txt"])
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        check(targets(root).first, root, [])
        check(targets(URL(fileURLWithPath: "/usr", isDirectory: true)).first, URL(fileURLWithPath: "/usr"), [])
    }

    func testPackagesAndApplicationsAreMarked() throws {
        let scratch = try Scratch()
        for name in ["X.app", "Text.rtfd"] {
            let package = try scratch.folder("a/" + name)
            check(targets(package).first, scratch.url.appendingPathComponent("a"), [name])
        }
        // What lies inside one is shown there.
        let inside = try scratch.file("a/X.app/Contents/Info.plist")
        check(targets(inside).first, inside.deletingLastPathComponent(), ["Info.plist"])
    }

    func testLinks() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        let real = try scratch.folder("real")
        let file = try scratch.file("real/file.txt")
        let package = try scratch.folder("real/X.app")
        func link(_ name: String, to target: URL) throws -> URL {
            let link = folder.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            return link
        }
        check(targets(try link("folder", to: real)).first, real, [])
        // Everything else is the link itself.
        check(targets(try link("file", to: file)).first, folder, ["file"])
        check(targets(try link("package", to: package)).first, folder, ["package"])
        check(targets(try link("broken", to: folder.appendingPathComponent("nothing"))).first, folder, ["broken"])
    }

    func testWhatIsGoneIsNamedInTheNearestFolder() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        let file = try scratch.file("a/one.txt")
        let gone = folder.appendingPathComponent("gone.txt")
        XCTAssertEqual(targets(file, gone).count, 1)
        check(targets(file, gone).first, folder, ["one.txt"], missing: ["gone.txt"])
        check(targets(folder.appendingPathComponent("x/y/deep.txt")).first, folder, [], missing: ["deep.txt"])
        check(targets(file.appendingPathComponent("below")).first, folder, [], missing: ["below"])
    }

    func testNamesAreTheOnesOnDisk() throws {
        let scratch = try Scratch()
        let folder = try scratch.folder("a")
        for name in ["U\u{308}ber.txt", "\u{C4}pfel.txt"] {
            let path = folder.path + "/" + name
            let descriptor = open(path, O_CREAT | O_WRONLY, 0o600)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            close(descriptor)
            for form in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping] {
                let found = targets(URL(fileURLWithPath: folder.path + "/" + form)).first?.names.first
                XCTAssertEqual(found.map { Array($0.utf8) }, Array(name.utf8), "byte for byte")
            }
        }
        // Two links of one file share everything but the name.
        let one = try scratch.file("a/one.txt")
        let two = folder.appendingPathComponent("two.txt")
        try FileManager.default.linkItem(at: one, to: two)
        check(targets(one, two, one).first, folder, ["one.txt", "two.txt"])
    }

    // MARK: - Windows

    @MainActor private final class Setup {
        let scratch: Scratch
        var services: Services
        private(set) lazy var manager: WindowManager = {
            let manager = WindowManager(services: services, showsWindows: false)
            manager.bringBack = { [unowned self] in brought.append($0) }
            manager.activate = { [unowned self] in activated += 1 }
            manager.presentAlert = { [unowned self] in alerts.append($0) }
            return manager
        }()
        var brought: [BrowserWindowController] = []
        var activated = 0
        var alerts: [String] = []

        init() throws {
            scratch = try Scratch()
            services = try testServices(scratch)
            // Only the tests of the time limit wait for it.
            services.checkTimeout = 30
            services.revealTargets = { urls in
                if Thread.isMainThread { XCTFail("the files were looked up on the main thread") }
                return RevealTarget.targets(for: urls)
            }
        }

        func window(at folder: URL) -> BrowserWindowController {
            let window = manager.newWindow(at: folder)
            window.waitForRows(of: folder)
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return window
        }
    }

    private func selection(_ window: BrowserWindowController?) -> [String] { window?.list.selectedItems.map(\.name) ?? [] }
    private func message(_ window: BrowserWindowController?) -> String? { window?.list.statusBar.messageText }
    private func drain(_ manager: WindowManager) { waitUntil { !manager.isRevealing } }

    func testTheWindowOnTheFolderShowsTheFileAndScrollsToIt() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for index in 0..<200 { try s.scratch.file(String(format: "a/file%03d.txt", index)) }
        let other = s.window(at: try s.scratch.folder("b"))
        let window = s.window(at: folder)
        other.onBecomeKey?(other)
        s.manager.reveal([folder.appendingPathComponent("file190.txt")])
        waitUntil { self.selection(window) == ["file190.txt"] }
        XCTAssertEqual(s.manager.controllers.count, 2)
        XCTAssertEqual(s.brought.count, 1)
        XCTAssertTrue(s.brought.first === window)
        XCTAssertEqual(s.activated, 1)
        let table = window.list.table
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(190))
        XCTAssertNil(message(window))

        // Marked already, but scrolled away: it comes back into sight.
        window.list.scrollY = 0
        XCTAssertFalse(table.rows(in: table.visibleRect).contains(190))
        s.manager.reveal([folder.appendingPathComponent("file190.txt")])
        waitUntil { table.rows(in: table.visibleRect).contains(190) }
        XCTAssertEqual(selection(window), ["file190.txt"])
    }

    func testWithoutAWindowOnTheFolderANewOneOpens() throws {
        let s = try Setup()
        let first = s.window(at: try s.scratch.folder("b"))
        let one = try s.scratch.file("a/one.txt")
        let two = try s.scratch.file("a/two.txt")
        try s.scratch.file("a/three.txt")
        s.manager.reveal([one, two])
        waitUntil { s.manager.controllers.count == 2 }
        let window = try XCTUnwrap(s.manager.controllers.last)
        waitUntil { Set(self.selection(window)) == ["one.txt", "two.txt"] }
        XCTAssertTrue(first.model.requestedFolder.isSamePlace(as: s.scratch.url.appendingPathComponent("b")))
        XCTAssertTrue(s.brought.isEmpty)
    }

    /// The arrow keys go on from the marked file, not through the sidebar.
    func testTheArrowKeysMoveOnFromTheShownFile() throws {
        let s = try Setup()
        let one = try s.scratch.file("a/one.txt")
        try s.scratch.file("a/two.txt")
        func pressDown(in window: BrowserWindowController) throws {
            let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: down,
                charactersIgnoringModifiers: down, isARepeat: false, keyCode: 125))
            window.window?.firstResponder?.keyDown(with: event)
        }
        s.manager.reveal([one])
        waitUntil { self.selection(s.manager.controllers.first) == ["one.txt"] }
        let window = try XCTUnwrap(s.manager.controllers.first)
        XCTAssertTrue(window.window?.firstResponder === window.list.table)
        try pressDown(in: window)
        XCTAssertEqual(selection(window), ["two.txt"])

        // The window is open already and the focus is in its sidebar.
        XCTAssertEqual(window.window?.makeFirstResponder(window.sidebar.table), true)
        s.manager.reveal([one])
        waitUntil { self.selection(window) == ["one.txt"] }
        XCTAssertEqual(s.manager.controllers.count, 1)
        XCTAssertTrue(window.window?.firstResponder === window.list.table)
        try pressDown(in: window)
        XCTAssertEqual(selection(window), ["two.txt"])
    }

    func testANewWindowStartsWithTheFocusInTheList() throws {
        let s = try Setup()
        let window = s.window(at: try s.scratch.folder("a"))
        XCTAssertTrue(window.window?.initialFirstResponder === window.list.table)
    }

    func testEventsInQuickSuccessionShareOneWindow() throws {
        let s = try Setup()
        let one = try s.scratch.file("a/one.txt")
        let two = try s.scratch.file("a/two.txt")
        s.manager.reveal([one])
        s.manager.reveal([two])
        s.manager.reveal([one.deletingLastPathComponent()])
        drain(s.manager)
        XCTAssertEqual(s.manager.controllers.count, 1)
        waitUntil { self.selection(s.manager.controllers.first) == ["two.txt"] }
    }

    /// The window opens the folder already when the file is made: the rows of that read may lack it.
    func testAFileTheRowsDoNotHaveYetIsMarkedOnceTheyDo() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        try s.scratch.file("a/old.txt")
        let gate = ReadGate()
        s.services.folderReader = { url in
            let items = try DirectoryReader.read(url)
            gate.pass(url)
            return items
        }
        let window = s.manager.newWindow(at: folder)
        waitUntil { gate.waiting == 1 }
        let new = try s.scratch.file("a/new.txt")
        s.manager.reveal([new])
        drain(s.manager)
        gate.open()
        waitUntil { self.selection(window) == ["new.txt"] }
        XCTAssertEqual(s.manager.controllers.count, 1)
    }

    func testAWindowThatSearchesIsLeftAlone() throws {
        let s = try Setup()
        let file = try s.scratch.file("a/one.txt")
        let window = s.window(at: file.deletingLastPathComponent())
        window.find(nil)
        window.searchTextChanged("one")
        s.manager.reveal([file])
        waitUntil { s.manager.controllers.count == 2 }
        waitUntil { self.selection(s.manager.controllers.last) == ["one.txt"] }
        XCTAssertEqual(window.model.searchState?.text, "one")
    }

    func testAFilterGoesOnlyWhenItHidesTheFile() throws {
        let s = try Setup()
        let one = try s.scratch.file("a/one.txt")
        let two = try s.scratch.file("a/two.txt")
        try s.scratch.file("a/.dot")
        let window = s.window(at: one.deletingLastPathComponent())
        window.model.filter = "one"
        s.manager.reveal([one])
        drain(s.manager)
        XCTAssertEqual(window.model.filter, "one")
        s.manager.reveal([one.deletingLastPathComponent().appendingPathComponent(".dot")])
        waitUntil { self.message(window) != nil }
        XCTAssertEqual(window.model.filter, "", "⇧⌘. alone would not show it")
        window.list.statusBar.clearMessage()
        window.model.filter = "do"
        s.manager.reveal([one.deletingLastPathComponent().appendingPathComponent(".dot")])
        waitUntil { self.message(window) != nil }
        XCTAssertEqual(window.model.filter, "do", "it lets the file through")
        s.manager.reveal([two])
        waitUntil { self.selection(window) == ["two.txt"] }
        XCTAssertEqual(window.model.filter, "")
        XCTAssertEqual(window.list.items.count, 2)
    }

    func testAnOpenRenameIsFinishedFirst() throws {
        let s = try Setup()
        let one = try s.scratch.file("a/one.txt")
        let two = try s.scratch.file("a/two.txt")
        let folder = one.deletingLastPathComponent()
        let window = s.window(at: folder)
        func type(_ name: String, over old: String) throws {
            window.list.showSelection([old])
            window.renameSelection(nil)
            try XCTUnwrap(window.renameSession).field.stringValue = name
            (window.renameSession?.field.currentEditor() as? NSTextView)?.string = name
        }
        try type("changed.txt", over: "one.txt")
        s.manager.reveal([two])
        waitUntil { window.list.items.map(\.name) == ["changed.txt", "two.txt"] && s.services.isSettled }
        XCTAssertNil(window.renameSession)
        XCTAssertEqual(selection(window), ["two.txt"])

        // The file to show is the one being renamed: it is marked under its new name.
        try type("again.txt", over: "changed.txt")
        s.manager.reveal([folder.appendingPathComponent("changed.txt")])
        waitUntil { window.list.items.map(\.name) == ["again.txt", "two.txt"] && self.selection(window) == ["again.txt"] }
        XCTAssertNil(message(window))
    }

    func testWhatCannotBeShownIsSaid() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        try s.scratch.file("a/one.txt")
        let hidden = try s.scratch.file("a/.dot")
        let window = s.window(at: folder)
        s.manager.reveal([hidden])
        waitUntil { self.message(window) == "„.dot“ ist versteckt. ⇧⌘. zeigt es." }
        s.manager.reveal([folder.appendingPathComponent("gone.txt")])
        waitUntil { self.message(window) == "„gone.txt“ wurde nicht gefunden." }
        // Made after the rows were read, and hidden: the read that finds it changes nothing in the list.
        let fresh = try s.scratch.file("a/.fresh")
        s.manager.reveal([hidden, fresh, folder.appendingPathComponent("gone.txt"), folder.appendingPathComponent("one.txt")])
        waitUntil { self.message(window) == "„gone.txt“ wurde nicht gefunden. 2 Objekte sind versteckt. ⇧⌘. zeigt sie." }
        XCTAssertEqual(selection(window), ["one.txt"])
        // With hidden files on it is a file like any other.
        window.list.statusBar.clearMessage()
        window.model.showHidden = true
        waitUntil { window.list.items.count == 3 }
        s.manager.reveal([hidden])
        waitUntil { self.selection(window) == [".dot"] }
        XCTAssertNil(message(window))
        XCTAssertEqual(s.manager.controllers.count, 1)
    }

    /// Gone between the look at the disk and the rows: said, not silently ignored.
    func testAFileGoneAfterTheLookupIsSaid() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        s.services.revealTargets = { _ in [RevealTarget(folder: folder, names: ["gone.txt"], missing: [])] }
        let window = s.window(at: folder)
        s.manager.reveal([folder.appendingPathComponent("gone.txt")])
        waitUntil { self.message(window) == "„gone.txt“ wurde nicht gefunden." }
        XCTAssertNil(window.pendingReveal)
    }

    /// What the user chooses while the file is still awaited stays chosen.
    func testAChoiceOfTheUserMeanwhileWins() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        try s.scratch.file("a/one.txt")
        let gate = ReadGate()
        gate.open()
        s.services.folderReader = { url in
            let items = try DirectoryReader.read(url)
            gate.pass(url)
            return items
        }
        let window = s.window(at: folder)
        gate.close()
        let new = try s.scratch.file("a/two.txt")
        s.manager.reveal([new])
        waitUntil { window.pendingReveal?.isReading == true }
        window.list.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertNil(window.pendingReveal)
        gate.open()
        waitUntil { window.list.items.count == 2 }
        XCTAssertEqual(selection(window), ["one.txt"])
        XCTAssertNil(message(window))
    }

    /// A window on "a" with these files whose read of the folder is held, so that the reveal of "new.txt" waits.
    private func waitingReveal(_ files: [String]) throws -> (setup: Setup, window: BrowserWindowController, folder: URL, gate: ReadGate) {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for name in files { try s.scratch.file("a/" + name) }
        let gate = ReadGate()
        gate.open()
        s.services.folderReader = { url in
            let items = try DirectoryReader.read(url)
            gate.pass(url)
            return items
        }
        let window = s.window(at: folder)
        gate.close()
        let new = try s.scratch.file("a/new.txt")
        s.manager.reveal([new, folder.appendingPathComponent("gone.txt")])
        waitUntil { window.pendingReveal?.isReading == true }
        // Also keeps `s` until the end of the test: its folder goes with it, and most callers do not hold it.
        addTeardownBlock { withExtendedLifetime(s) { gate.open() } }
        return (s, window, folder, gate)
    }

    func testTypingWhileAFileIsAwaitedKeepsTheFilter() throws {
        let (_, window, _, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.list.table.onText?("on")
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.", "what is not on disk is still said")
        gate.open()
        waitUntil { window.model.totalCount == 3 }
        XCTAssertEqual(window.model.filter, "on")
        XCTAssertEqual(selection(window), ["one.txt"])
    }

    func testARenameFieldOpenedWhileAFileIsAwaitedStays() throws {
        let (_, window, _, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.list.showSelection(["one.txt"])
        window.renameSelection(nil)
        let session = try XCTUnwrap(window.renameSession)
        gate.open()
        waitUntil { window.list.items.count == 3 }
        XCTAssertTrue(window.renameSession === session)
        XCTAssertEqual(session.phase, .editing)
        XCTAssertEqual(selection(window), ["one.txt"])
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
        session.cancel()
    }

    func testANewFolderMadeWhileAFileIsAwaitedGetsItsField() throws {
        let (s, window, _, gate) = try waitingReveal(["one.txt"])
        window.newFolder(nil)
        XCTAssertNil(window.pendingReveal)
        waitUntil { s.services.isSettled }
        gate.open()
        waitUntil { window.renameSession != nil }
        XCTAssertEqual(selection(window), ["Neuer Ordner"])
        window.renameSession?.cancel()
    }

    func testTheSelectionAfterATrashStaysWhileAFileIsAwaited() throws {
        // The Finder's sound at the end of each trash job, expected here: 1 job(s).
        _ = ExpectedEffects(self, expecting: [.movedToTrash])
        let (s, window, _, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.list.showSelection(["one.txt"])
        window.moveToTrash(nil)
        XCTAssertEqual(selection(window), ["two.txt"])
        waitUntil { s.services.isSettled }
        gate.open()
        waitUntil { window.list.items.map(\.name) == ["new.txt", "two.txt"] }
        XCTAssertEqual(selection(window), ["two.txt"])
    }

    func testGoingFromTheSearchFieldToTheListWhileAFileIsAwaitedKeepsTheChoice() throws {
        let (_, window, _, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.moveFromSearchFieldToList()
        XCTAssertEqual(selection(window), ["one.txt"])
        gate.open()
        waitUntil { window.list.items.count == 3 }
        XCTAssertNil(window.pendingReveal)
        XCTAssertEqual(selection(window), ["one.txt"])
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
    }

    func testAskingForTheFolderAgainWhileAFileIsAwaitedWins() throws {
        let (_, window, folder, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.go(to: folder, select: ["one.txt"])
        gate.open()
        waitUntil { window.list.items.count == 3 }
        XCTAssertEqual(selection(window), ["one.txt"])
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
    }

    func testWhatAPastePlacesIsSelectedWhileAFileIsAwaited() throws {
        let (s, window, folder, gate) = try waitingReveal(["one.txt"])
        let source = try s.scratch.file("b/pasted.txt", size: 3)
        XCTAssertTrue(window.transfer([source], kind: .copy, into: folder))
        gate.open()
        waitUntil { s.services.isSettled && window.list.items.count == 3 }
        waitUntil { self.selection(window) == ["pasted.txt"] }
    }

    func testASearchWhileAFileIsAwaitedWinsAlsoOnceItEnded() throws {
        let (_, window, _, gate) = try waitingReveal(["one.txt", "two.txt"])
        window.list.showSelection(["one.txt"])
        window.find(nil)
        window.searchTextChanged("two")
        window.endSearchByUser()
        gate.open()
        waitUntil { window.model.searchState == nil && window.list.items.count == 3 }
        XCTAssertEqual(selection(window), ["one.txt"])
    }

    func testTheArchiveMadeWhileAFileIsAwaitedIsSelected() throws {
        let (s, window, folder, gate) = try waitingReveal(["one.txt"])
        window.pack(window.list.items, in: folder)
        gate.open()
        waitUntil { s.services.isSettled && window.list.items.count == 3 }
        waitUntil { self.selection(window) == ["one.zip"] }
    }

    // MARK: - A rename on its way

    private func type(_ name: String, over old: String, in window: BrowserWindowController) throws -> RenameSession {
        window.list.showSelection([old])
        window.renameSelection(nil)
        let session = try XCTUnwrap(window.renameSession)
        let editor = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(name, replacementRange: editor.selectedRange)
        return session
    }

    /// A window on "a" with "one.txt" (being renamed to "changed.txt", the answer held), "three.txt" and "two.txt".
    private func heldRename() throws -> (setup: Setup, window: BrowserWindowController, folder: URL, release: () -> Void) {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for name in ["one.txt", "two.txt", "three.txt"] { try s.scratch.file("a/" + name) }
        let window = s.window(at: folder)
        let hold = DispatchSemaphore(value: 0)
        s.services.operations.hooks.beforeRun = { _ in
            hold.wait()
            hold.signal()
        }
        addTeardownBlock { hold.signal() }
        _ = try type("changed.txt", over: "one.txt", in: window)
        s.manager.reveal([folder.appendingPathComponent("one.txt"), folder.appendingPathComponent("gone.txt")])
        drain(s.manager)
        XCTAssertNil(window.renameSession, "committed, and the answer is awaited")
        return (s, window, folder, { hold.signal() })
    }

    private func waitForChange(_ s: Setup, _ window: BrowserWindowController) {
        waitUntil { s.services.isSettled && window.allRenames.isEmpty && window.list.items.contains { $0.name == "changed.txt" } }
    }

    func testAChoiceDuringAHeldRenameWins() throws {
        let (s, window, _, release) = try heldRename()
        let row = try XCTUnwrap(window.list.items.firstIndex { $0.name == "two.txt" })
        window.list.table.selectRowIndexes([row], byExtendingSelection: false)
        release()
        waitForChange(s, window)
        XCTAssertEqual(selection(window), ["two.txt"])
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
    }

    func testGoingAwayAndBackDuringAHeldRenameWins() throws {
        let (s, window, folder, release) = try heldRename()
        let other = try s.scratch.folder("b")
        window.go(to: other)
        window.waitForRows(of: other)
        window.go(to: folder, select: ["two.txt"])
        window.waitForRows(of: folder)
        release()
        waitForChange(s, window)
        XCTAssertEqual(selection(window), ["two.txt"])
    }

    func testALaterRevealIsNotUndoneByAnEarlierOneThatWaited() throws {
        let (s, window, folder, release) = try heldRename()
        s.manager.reveal([folder.appendingPathComponent("three.txt")])
        waitUntil { self.selection(window) == ["three.txt"] }
        release()
        waitForChange(s, window)
        XCTAssertEqual(selection(window), ["three.txt"])
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
    }

    func testAFailedRenameHoldsNoOtherFileBack() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for name in ["one.txt", "two.txt", "three.txt"] { try s.scratch.file("a/" + name) }
        let window = s.window(at: folder)
        _ = try type("two.txt", over: "one.txt", in: window)
        s.manager.reveal(["one.txt", "three.txt", "gone.txt"].map { folder.appendingPathComponent($0) })
        waitUntil { Set(self.selection(window)) == ["one.txt", "three.txt"] }
        let text = try XCTUnwrap(message(window))
        XCTAssertTrue(text.hasSuffix(" „gone.txt“ wurde nicht gefunden."), text)
        XCTAssertTrue(text.contains("two.txt"), "why the rename failed is still said: \(text)")
    }

    /// Tab was pressed and the list does not show the new name yet: the next field must not open over the reveal.
    func testAFieldThatWouldGoOnToTheNextRowDoesNot() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for name in ["a1.txt", "a2.txt", "a3.txt"] { try s.scratch.file("a/" + name) }
        let window = s.window(at: folder)
        let session = try type("a1x.txt", over: "a1.txt", in: window)
        session.settleLimitForTests = 0.2
        var ended = false
        let final = session.onFinal
        session.onFinal = {
            final?()
            ended = true
        }
        session.didSettle = { window.show(["a3.txt"], missing: []) }
        let editor = try XCTUnwrap(session.field.currentEditor() as? NSTextView)
        _ = session.control(session.field, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
        waitUntil { ended && window.list.items.contains { $0.name == "a1x.txt" } }
        XCTAssertNil(window.renameSession)
        XCTAssertEqual(selection(window), ["a3.txt"])
    }

    // MARK: - The state of the window

    /// A subfolder that is gone leads the model back to the folder already shown, where nothing changes.
    func testARevealAfterAVanishedSubfolder() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        let file = try s.scratch.file("a/one.txt")
        let window = s.window(at: folder)
        window.go(to: folder.appendingPathComponent("sub", isDirectory: true))
        waitUntil { window.model.requestedFolder.isSamePlace(as: folder) }
        waitUntil { window.pending == nil }
        XCTAssertFalse(window.history.canGoBack)
        XCTAssertTrue(window.pathBarFolder?.isSamePlace(as: folder) == true)
        s.manager.reveal([file, folder.appendingPathComponent("gone.txt")])
        waitUntil { self.selection(window) == ["one.txt"] }
        XCTAssertEqual(message(window), "„gone.txt“ wurde nicht gefunden.")
    }

    /// The rows follow the hidden setting a moment later.
    func testARevealRightAfterHiddenFilesAreShown() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        for name in [".dot", "one.txt"] { try s.scratch.file("a/" + name) }
        let window = s.window(at: folder)
        window.model.filter = "do"
        window.model.showHidden = true
        window.show([".dot"], missing: [])
        waitUntil { self.selection(window) == [".dot"] }
        XCTAssertEqual(window.model.filter, "do")
        XCTAssertNil(message(window))
    }

    func testAMissingFolderShowsTheNearestOne() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        s.manager.reveal([folder.appendingPathComponent("x/y.txt"), folder.appendingPathComponent("z")])
        waitUntil { s.manager.controllers.count == 1 }
        let window = try XCTUnwrap(s.manager.controllers.first)
        window.waitForRows(of: folder)
        XCTAssertEqual(message(window), "2 Objekte wurden nicht gefunden.")
    }

    func testManyFoldersAskFirst() throws {
        let s = try Setup()
        let front = s.window(at: try s.scratch.folder("front"))
        let folders = try (0..<11).map { try s.scratch.folder("many/f\($0)") }
        var asked: [Int] = []
        var proceed: (() -> Void)?
        front.confirmOpening = { count, go in
            asked.append(count)
            proceed = go
        }
        s.manager.reveal(folders)
        waitUntil { !asked.isEmpty }
        XCTAssertEqual(asked, [11])
        XCTAssertTrue(s.brought.last === front, "the question is in sight")
        XCTAssertEqual(s.manager.controllers.count, 1)
        proceed?()
        XCTAssertEqual(s.manager.controllers.count, 12)
        // Ten are opened without a question.
        for window in s.manager.controllers.dropFirst() { window.close() }
        s.manager.reveal(Array(folders.prefix(10)))
        waitUntil { s.manager.controllers.count == 11 }
        XCTAssertEqual(asked, [11])
    }

    func testNothingOpensOnAVolumeThatIsBeingEjected() throws {
        let s = try Setup()
        let volume = try s.scratch.folder("volume")
        let (release, released) = AsyncStream<Void>.makeStream()
        s.services.eject = { _ in for await _ in release {} }
        let front = s.window(at: try s.scratch.folder("front"))
        let source = s.manager.sidebar
        let disk = Volume(
            url: volume, name: "Backup", isEjectable: true, isNetwork: false, freeBytes: 1, deviceID: "disk9", identity: "uuid:B",
            isDiskImage: false)
        var ended = false
        Task { @MainActor in
            _ = await source.eject(disk)
            ended = true
        }
        waitUntil { source.ejectionRefusal(for: volume) != nil }
        let inside = try s.scratch.file("volume/one.txt")
        s.manager.reveal([inside])
        waitUntil { self.message(front) == "Backup wird gerade ausgeworfen." }
        XCTAssertEqual(s.manager.controllers.count, 1)

        // The eject began while the question about many folders was open.
        front.list.statusBar.clearMessage()
        var proceed: (() -> Void)?
        front.confirmOpening = { _, go in proceed = go }
        let late = try s.scratch.folder("late")
        let folders = try (0..<11).map { try s.scratch.folder("late/f\($0)") }
        s.manager.reveal(folders)
        waitUntil { proceed != nil }
        let second = Volume(
            url: late, name: "Daten", isEjectable: true, isNetwork: false, freeBytes: 1, deviceID: "disk8", identity: "uuid:D",
            isDiskImage: false)
        Task { @MainActor in _ = await source.eject(second) }
        waitUntil { source.ejectionRefusal(for: late) != nil }
        proceed?()
        XCTAssertEqual(s.manager.controllers.count, 1)
        XCTAssertEqual(message(front), "Daten wird gerade ausgeworfen.")
        released.finish()
        waitUntil { ended }
        s.manager.reveal([inside])
        waitUntil { s.manager.controllers.count == 2 }
    }

    // MARK: - Start

    func testAStartThatRevealsOpensOnlyThatWindow() throws {
        let s = try Setup()
        s.services.view.value.newWindowFolder = try s.scratch.folder("start")
        let file = try s.scratch.file("a/one.txt")
        let earlier = WindowManager(services: s.services, showsWindows: false)
        let used = earlier.newWindow(at: try s.scratch.folder("b"), frame: NSRect(x: 60, y: 80, width: 700, height: 420))
        used.sidebarWidth = 250
        earlier.saveState()
        s.manager.start(revealing: [file])
        XCTAssertTrue(s.manager.handleReopen(), "a click on the Dock icon meanwhile opens nothing")
        waitUntil { !s.manager.controllers.isEmpty }
        let window = try XCTUnwrap(s.manager.controllers.first)
        waitUntil { self.selection(window) == ["one.txt"] }
        drain(s.manager)
        XCTAssertEqual(s.manager.controllers.count, 1)
        XCTAssertEqual(window.sidebarWidth, 250)
        let screens = NSScreen.screens.map(\.visibleFrame)
        if !screens.isEmpty {
            XCTAssertEqual(window.window?.frame.size, WindowManager.fit(NSRect(x: 60, y: 80, width: 700, height: 420), onto: screens).size)
        }
    }

    func testAStartWithoutFilesOpensTheStartFolder() throws {
        let s = try Setup()
        let start = try s.scratch.folder("start")
        s.services.view.value.newWindowFolder = start
        s.manager.start(revealing: [])
        XCTAssertEqual(s.manager.controllers.count, 1)
        try XCTUnwrap(s.manager.controllers.first).waitForRows(of: start)
        XCTAssertEqual(s.activated, 0)
    }

    /// There is no window to ask on: the first folder opens, the others wait for the answer.
    func testAStartWithManyFoldersAsksOnTheFirst() throws {
        let s = try Setup()
        let folders = try (0..<11).map { try s.scratch.folder("many/f\($0)") }
        var asked: [(window: BrowserWindowController, count: Int, proceed: () -> Void)] = []
        s.manager.confirmReveal = { asked.append(($0, $1, $2)) }
        s.manager.start(revealing: folders)
        waitUntil { !asked.isEmpty }
        drain(s.manager)
        XCTAssertEqual(s.manager.controllers.count, 1)
        XCTAssertTrue(asked[0].window === s.manager.controllers.first)
        XCTAssertTrue(asked[0].window.model.requestedFolder.isSamePlace(as: folders[0]))
        XCTAssertEqual(asked[0].count, 11)
        asked[0].proceed()
        XCTAssertEqual(s.manager.controllers.count, 11)
    }

    func testAnEventBeforeTheStartIsKeptAndOneAfterItGoesOn() throws {
        let s = try Setup()
        let one = try s.scratch.file("a/one.txt")
        let two = try s.scratch.file("b/two.txt")
        let three = try s.scratch.file("a/three.txt")
        let delegate = AppDelegate()
        delegate.application(NSApplication.shared, open: [one])
        delegate.application(NSApplication.shared, open: [three])
        delegate.begin(with: s.manager)
        waitUntil { Set(self.selection(s.manager.controllers.first)) == ["one.txt", "three.txt"] }
        XCTAssertEqual(s.manager.controllers.count, 1)
        delegate.application(NSApplication.shared, open: [two])
        waitUntil { s.manager.controllers.count == 2 }
        waitUntil { self.selection(s.manager.controllers.last) == ["two.txt"] }
    }

    // MARK: - A volume that does not answer

    func testAHangingLookupAtTheStartOpensTheStartFolder() throws {
        let s = try Setup()
        let start = try s.scratch.folder("start")
        s.services.view.value.newWindowFolder = start
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        s.services.checkTimeout = 0.05
        s.services.revealTargets = { _ in
            held.wait()
            return []
        }
        s.manager.start(revealing: [URL(fileURLWithPath: "/Volumes/Stick/one.txt")])
        waitUntil { !s.manager.controllers.isEmpty }
        let window = try XCTUnwrap(s.manager.controllers.first)
        window.waitForRows(of: start)
        XCTAssertEqual(message(window), "„one.txt“ kann nicht gezeigt werden: Das Laufwerk antwortet nicht rechtzeitig.")
        XCTAssertEqual(s.manager.controllers.count, 1)
    }

    func testAHangingLookupLaterOnlySaysSo() throws {
        let s = try Setup()
        let folder = try s.scratch.folder("a")
        let file = try s.scratch.file("a/one.txt")
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        s.services.checkTimeout = 1
        s.services.revealTargets = { urls in
            if urls[0].path.hasPrefix("/Volumes/") { held.wait() }
            return RevealTarget.targets(for: urls)
        }
        let window = s.window(at: folder)
        let stick = URL(fileURLWithPath: "/Volumes/Stick", isDirectory: true)
        s.manager.reveal([stick.appendingPathComponent("a"), stick.appendingPathComponent("b")])
        waitUntil { self.message(window) == "2 Objekte können nicht gezeigt werden: Ein Laufwerk antwortet nicht rechtzeitig." }
        XCTAssertTrue(s.brought.last === window)
        XCTAssertEqual(s.manager.controllers.count, 1)
        // The one that hangs holds nothing up.
        s.manager.reveal([file])
        waitUntil { self.selection(window) == ["one.txt"] }
        // Without any window it is an alert.
        window.close()
        s.manager.reveal([stick.appendingPathComponent("a")])
        waitUntil { s.alerts == ["„a“ kann nicht gezeigt werden: Das Laufwerk antwortet nicht rechtzeitig."] }
        XCTAssertTrue(s.manager.controllers.isEmpty)
    }

    /// While the alert is open its loop must still run the main queue: that is where a later reveal comes back.
    func testAnAlertWithoutAWindowHoldsNoLaterRevealBack() throws {
        let s = try Setup()
        let file = try s.scratch.file("a/one.txt")
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        s.services.checkTimeout = 1
        s.services.revealTargets = { urls in
            if urls[0].path.hasPrefix("/Volumes/") { held.wait() }
            return RevealTarget.targets(for: urls)
        }
        var alerts = 0
        s.manager.presentAlert = { [unowned s] _ in
            alerts += 1
            s.manager.reveal([file])
            waitUntil(5) { s.manager.controllers.count == 1 }
        }
        s.manager.reveal([URL(fileURLWithPath: "/Volumes/Stick/a")])
        waitUntil { alerts == 1 }
        waitUntil { self.selection(s.manager.controllers.first) == ["one.txt"] }
    }

    // MARK: - Info.plist

    func testFoldersAreTheOnlyDocumentType() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("App/Info.plist"))
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let types = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertEqual(types.count, 1)
        XCTAssertEqual(types.first?["LSItemContentTypes"] as? [String], ["public.folder"])
        XCTAssertEqual(types.first?["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(types.first?["LSHandlerRank"] as? String, "Alternate")
    }
}

/// Holds the reads of a folder after they have read, until it is opened.
private final class ReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var held = 0

    var waiting: Int {
        condition.lock()
        defer { condition.unlock() }
        return held
    }

    func pass(_ url: URL) {
        condition.lock()
        held += 1
        while !isOpen { condition.wait() }
        condition.unlock()
    }

    func close() {
        condition.lock()
        isOpen = false
        condition.unlock()
    }

    func open() {
        condition.lock()
        isOpen = true
        condition.broadcast()
        condition.unlock()
    }
}
