import AppKit
import FinderchenKit

/// What a drop does, as the mouse shows it. The mask is what the source allows, narrowed by the keys: ⌥ leaves
/// `.copy`, ⌘ leaves `.generic`, ⌃ leaves `.link`.
enum DropRules {
    /// `.move` or `.copy`, or nothing. Without a key the volume decides: move on the same one, copy onto another;
    /// while it is unknown nothing is offered, so that nothing else can happen than what the mouse shows. A move
    /// into the folder the items lie in already does nothing.
    static func operation(mask: NSDragOperation, sameVolume: Bool?, isSameFolder: Bool) -> NSDragOperation {
        let canMove = !mask.isDisjoint(with: [.move, .generic])
        let canCopy = mask.contains(.copy)
        let operation: NSDragOperation
        switch (canMove, canCopy) {
        case (true, true):
            guard let sameVolume else { return [] }
            operation = sameVolume ? .move : .copy
        case (true, false):
            operation = .move
        case (false, true):
            operation = .copy
        case (false, false):
            return []
        }
        return operation == .move && isSameFolder ? [] : operation
    }

    /// What AppKit gets for the cursor: a move the source only allows as `.generic` (⌘) is shown as that.
    static func shown(_ operation: NSDragOperation, mask: NSDragOperation) -> NSDragOperation {
        operation == .move && !mask.contains(.move) ? .generic : operation
    }
}

/// The drops of one window: the list, the path bar and the sidebar ask here while the mouse moves and when it is
/// released. On the main thread only the raw addresses are read from the dragging pasteboard, once per drag; they
/// are resolved and compared with the target in the background, once per drag and target, with the time limit of
/// `Lookups`. Each drag has lookups of its own, so no answer ever reaches another drag. Until that answer is in
/// nothing is offered, and a drop does exactly what the last update of its drag offered for its target, with the
/// sources resolved then. So that the target under the pointer is offered at once in the usual case, a drag asks
/// ahead, when it first reaches the window and when the reachable targets change while it goes on: for every
/// target a drop in this window can reach (`reachableTargets`), up to `aheadLimit` per drag, each once. Nothing is
/// decided from those asks; they only bring the same facts in earlier.
@MainActor
final class DropCoordinator {
    /// What the background learned about the items of a drag for one target, by device and inode, so that
    /// another spelling of the same item (case, a link in the path) is the same item.
    struct Facts: Sendable {
        struct Source: Sendable {
            /// The dragged item as a path URL.
            var url: URL
            /// It lies directly in the target already.
            var liesInTarget: Bool
        }

        /// The dragged items, each once, in the order of the drag.
        var sources: [Source]
        /// Whether every item lies on the volume of the target.
        var sameVolume: Bool
        /// The target is one of the dragged items or lies below one.
        var targetIsInside: Bool
    }

    /// One drag, by its sequence number.
    private final class Drag {
        let sequence: Int
        /// The lookups of this drag alone: no other drag, in this window or another one, joins them.
        let checks = Lookups<Facts?>()
        /// The file URLs as the pasteboard holds them; references are not resolved yet.
        let addresses: [String]
        /// How many items offer a promised file; an item that offers an address too counts here.
        let promises: Int
        /// The answers by target path; `.some(nil)` when the items could not be resolved in time.
        var facts: [String: Facts?] = [:]
        var asked: Set<String> = []
        /// How many targets were asked ahead, against `aheadLimit`.
        var askedAhead = 0
        /// What the last update offered: the target path and `.move` or `.copy`.
        var offer: (target: String, operation: NSDragOperation)?
        var cancels: [() -> Void] = []

        init(sequence: Int, addresses: [String], promises: Int) {
            self.sequence = sequence
            self.addresses = addresses
            self.promises = promises
        }
    }

    private let services: Services
    private let sidebar: SidebarSource
    private var drag: Drag?

    /// The folders a drop in this window can reach now: the folder shown, its folder rows in sight, the sidebar
    /// rows and the path bar segments. The window sets it; a coordinator of its own asks nothing ahead.
    var reachableTargets: () -> [URL] = { [] }
    /// Whether a drag is going on now (the button is down): only then does a change of targets ask ahead.
    var isDragGoingOn: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// At most this many targets are asked ahead per drag; the one under the pointer is always asked.
    static let aheadLimit = 64

    /// The promises of a drop, read from its pasteboard at the drop; tests give fakes.
    var promisedFiles: (NSDraggingInfo) -> [PromisedFile] = { info in
        info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    }

    /// The pasteboard types a target registers: file URLs and the types of promised files.
    static let draggedTypes: [NSPasteboard.PasteboardType] =
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    init(services: Services, sidebar: SidebarSource) {
        self.services = services
        self.sidebar = sidebar
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    // MARK: - Hovering

    /// What a drop on `target` would do now; also what a drop will do until the next update of this drag.
    func update(_ info: NSDraggingInfo, target: URL) -> NSDragOperation {
        let drag = current(info)
        let mask = info.draggingSourceOperationMask
        let operation = decide(drag, mask: mask, target: target)
        drag.offer = operation.isEmpty ? nil : (Self.key(target), operation)
        return DropRules.shown(operation, mask: mask)
    }

    /// The mouse is over something that takes no drop of this kind: nothing is offered any more.
    func withdraw(_ info: NSDraggingInfo) {
        current(info).offer = nil
    }

    /// The targets in reach changed (the list opened another folder, rows scrolled in): a drag that goes on asks
    /// ahead for the new ones.
    func targetsChanged() {
        guard let drag, isDragGoingOn() else { return }
        askAhead(drag)
    }

    private func askAhead(_ drag: Drag) {
        guard isUsable(drag) else { return }
        for target in reachableTargets() where drag.askedAhead < Self.aheadLimit {
            guard !drag.asked.contains(Self.key(target)), !isEjecting(target) else { continue }
            drag.askedAhead += 1
            ask(drag, target: target)
        }
    }

    /// Plain files or promises, not both, and not nothing.
    private func isUsable(_ drag: Drag) -> Bool {
        (drag.promises == 0 || drag.addresses.isEmpty) && (drag.promises > 0 || !drag.addresses.isEmpty)
    }

    /// The targets this drag asked about, ahead or under the pointer; for tests.
    func askedTargets(_ info: NSDraggingInfo) -> Set<String> {
        guard let drag, drag.sequence == info.draggingSequenceNumber else { return [] }
        return drag.asked
    }

    /// Whether an answer for this drag is still on its way; tests wait for it.
    func isAskingAny(_ info: NSDraggingInfo) -> Bool {
        guard let drag, drag.sequence == info.draggingSequenceNumber else { return false }
        return drag.asked.contains { drag.facts[$0] == nil }
    }

    /// The drag of `info`, read from its pasteboard the first time it is seen.
    private func current(_ info: NSDraggingInfo) -> Drag {
        let sequence = info.draggingSequenceNumber
        if let drag, drag.sequence == sequence { return drag }
        for cancel in drag?.cancels ?? [] { cancel() }
        let promiseTypes = Set(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        var addresses: [String] = []
        var promises = 0
        for item in info.draggingPasteboard.pasteboardItems ?? [] {
            // A promise wins over an address the same item offers.
            if !promiseTypes.isDisjoint(with: item.types) {
                promises += 1
            } else if let text = item.string(forType: .fileURL) {
                addresses.append(text)
            }
        }
        let fresh = Drag(sequence: sequence, addresses: addresses, promises: promises)
        drag = fresh
        // The drag has just reached this window: the facts of what it can reach here are asked now, so that they
        // are in by the time the pointer gets there.
        askAhead(fresh)
        return fresh
    }

    private func decide(_ drag: Drag, mask: NSDragOperation, target: URL) -> NSDragOperation {
        // Promises and plain files mixed in one drag: nothing.
        guard isUsable(drag), !isEjecting(target) else { return [] }
        let key = Self.key(target)
        guard let known = drag.facts[key] else {
            ask(drag, target: target)
            return []
        }
        guard let facts = known else { return [] }
        // Promised files are copied, into a folder the background found moments ago; the cursor shows what the
        // source allows of that.
        if drag.promises > 0 { return mask.contains(.copy) ? .copy : mask.contains(.generic) ? .generic : [] }
        // Into one of the dragged items or below it, or from a volume that is going away: nothing.
        guard !facts.targetIsInside, !facts.sources.contains(where: { isEjecting($0.url) }) else { return [] }
        let sameFolder = facts.sources.allSatisfy(\.liesInTarget)
        return DropRules.operation(mask: mask, sameVolume: facts.sameVolume, isSameFolder: sameFolder)
    }

    private func isEjecting(_ url: URL) -> Bool { sidebar.ejectionRefusal(for: url) != nil }

    /// Starts the lookup for `target` once per drag; the answer comes back to the main thread.
    private func ask(_ drag: Drag, target: URL) {
        let key = Self.key(target)
        guard drag.asked.insert(key).inserted else { return }
        let addresses = drag.addresses
        let sameVolume = services.sameVolume
        let isFolder = services.folderExists
        let promised = drag.promises > 0
        let cancel = drag.checks.request(
            key, timeout: services.checkTimeout,
            work: {
                // For promises only the target is looked at: it is there and a folder.
                if promised { return isFolder(target) ? Facts(sources: [], sameVolume: true, targetIsInside: false) : nil }
                return Self.facts(of: addresses, target: target, sameVolume: sameVolume)
            }
        ) { [weak drag] outcome in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let drag else { return }
                    switch outcome {
                    case let .value(facts): drag.facts[key] = .some(facts)
                    case .timedOut: drag.facts[key] = .some(nil)
                    }
                }
            }
        }
        drag.cancels.append(cancel)
    }

    /// Resolves the addresses and compares them with the target by device and inode; off the main thread. `nil`
    /// when an item or the target cannot be resolved or read: then nothing of the drag is offered there. Items are
    /// told apart by their path: two hard links of one file are two items.
    nonisolated static func facts(
        of addresses: [String], target: URL, sameVolume: (URL, URL) -> Bool?
    ) -> Facts? {
        // The target and every folder above it, as they really are: links in its path are followed.
        guard let real = realPath(of: target), let targetNode = Node(stat: real) else { return nil }
        var above: [Node] = []
        var path = real
        while true {
            guard let node = Node(stat: path) else { return nil }
            above.append(node)
            guard path != "/" else { break }
            path = (path as NSString).deletingLastPathComponent
        }
        var sources: [Facts.Source] = []
        var seen: Set<String> = []
        var allSameVolume = true
        var inside = false
        for text in addresses {
            // `NSURL` keeps a file reference as one; `URL` may already resolve it on its own.
            guard let address = NSURL(string: text) else { return nil }
            var url = address as URL
            if address.isFileReferenceURL() {
                guard let path = address.filePathURL else { return nil }
                url = path
            }
            guard url.isFileURL else { return nil }
            url = url.standardizedFileURL
            guard seen.insert(url.path).inserted else { continue }
            // The item itself, a link as itself, under the real path of its folder; its folder as it really is.
            guard let realFolder = realPath(of: url.deletingLastPathComponent()),
                let folder = Node(stat: realFolder),
                let node = Node(lstat: (realFolder as NSString).appendingPathComponent(url.lastPathComponent)),
                let same = sameVolume(url, target)
            else { return nil }
            allSameVolume = allSameVolume && same
            if above.contains(where: { $0.isSame(as: node) }) { inside = true }
            sources.append(Facts.Source(url: url, liesInTarget: folder.isSame(as: targetNode)))
        }
        guard !sources.isEmpty else { return nil }
        return Facts(sources: sources, sameVolume: allSameVolume, targetIsInside: inside)
    }

    /// An item on disk: device and inode, and the path it was read at.
    struct Node {
        let device: dev_t
        let inode: ino_t
        let path: String

        init(device: dev_t, inode: ino_t, path: String) {
            self.device = device
            self.inode = inode
            self.path = path
        }

        /// Links followed.
        init?(stat path: String) { self.init(path, flags: 0) }

        /// A link as itself.
        init?(lstat path: String) { self.init(path, flags: AT_SYMLINK_NOFOLLOW) }

        private init?(_ path: String, flags: Int32) {
            var info = Darwin.stat()
            guard fstatat(AT_FDCWD, path, &info, flags) == 0 else { return nil }
            self.init(device: info.st_dev, inode: info.st_ino, path: path)
        }

        /// The same item: by device and inode; where a file system gives inode 0, which tells nothing, by path.
        func isSame(as other: Node) -> Bool {
            guard inode != 0, other.inode != 0 else { return path == other.path }
            return device == other.device && inode == other.inode
        }
    }

    /// The path with every link and `..` in it resolved, or nil when it cannot be.
    private nonisolated static func realPath(of url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - Dropping

    /// Does what the last update of this drag offered for `target`, through the window's `transfer`. Refused when
    /// that update was for another target or offered nothing, or when the target can no longer change by now (a
    /// volume is being ejected, the folder on screen is being left).
    func perform(_ info: NSDraggingInfo, target: URL, from window: BrowserWindowController) -> Bool {
        let key = Self.key(target)
        guard let drag, drag.sequence == info.draggingSequenceNumber, let offer = drag.offer, offer.target == key,
            case let .some(.some(facts)) = drag.facts[key], !isEjecting(target),
            !facts.sources.contains(where: { isEjecting($0.url) })
        else { return false }
        drag.offer = nil
        if drag.promises > 0 {
            guard window.canChangeFiles(in: target) else {
                window.beep()
                return false
            }
            return window.receive(promisedFiles(info), into: target)
        }
        let move = offer.operation == .move
        // What lies in the target already does not move, as with ⌥⌘V.
        let sources = facts.sources.filter { !move || !$0.liesInTarget }.map(\.url)
        guard !sources.isEmpty else { return false }
        guard window.canChangeFiles(in: target) else {
            window.beep()
            return false
        }
        return window.transfer(sources, kind: move ? .move : .copy, into: target)
    }
}
