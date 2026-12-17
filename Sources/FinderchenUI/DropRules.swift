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
/// are resolved and compared with the target's volume in the background, once per drag and target, with the time
/// limit of `Lookups`. Until that answer is in nothing is offered, and a drop does exactly what the last update of
/// its drag offered for its target, with the sources resolved then.
@MainActor
final class DropCoordinator {
    /// What the background learned about the items of a drag for one target.
    struct Facts: Sendable {
        /// The dragged items as path URLs, each once, in the order of the drag.
        var sources: [URL]
        /// Whether every item lies on the volume of the target.
        var sameVolume: Bool
    }

    /// One drag, by its sequence number.
    private final class Drag {
        let sequence: Int
        /// A number of this coordinator's own, so that lookups of two drags never share an answer.
        let token: Int
        /// The file URLs as the pasteboard holds them; references are not resolved yet.
        let addresses: [String]
        /// How many items offer a promised file; an item that offers an address too counts here.
        let promises: Int
        /// The answers by target path; `.some(nil)` when the items could not be resolved in time.
        var facts: [String: Facts?] = [:]
        var asked: Set<String> = []
        /// What the last update offered: the target path and `.move` or `.copy`.
        var offer: (target: String, operation: NSDragOperation)?
        var cancels: [() -> Void] = []

        init(sequence: Int, token: Int, addresses: [String], promises: Int) {
            self.sequence = sequence
            self.token = token
            self.addresses = addresses
            self.promises = promises
        }
    }

    private let services: Services
    private let sidebar: SidebarSource
    private var drag: Drag?
    private var nextToken = 0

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
        guard let drag, drag.sequence == info.draggingSequenceNumber else { return }
        drag.offer = nil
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
        nextToken += 1
        let fresh = Drag(sequence: sequence, token: nextToken, addresses: addresses, promises: promises)
        drag = fresh
        return fresh
    }

    private func decide(_ drag: Drag, mask: NSDragOperation, target: URL) -> NSDragOperation {
        // Promises and plain files mixed in one drag: nothing.
        guard drag.promises == 0 || drag.addresses.isEmpty, drag.promises > 0 || !drag.addresses.isEmpty,
            !isEjecting(target)
        else { return [] }
        let key = Self.key(target)
        guard let known = drag.facts[key] else {
            ask(drag, target: target)
            return []
        }
        guard let facts = known else { return [] }
        // Promised files are always copied, into a folder the background found moments ago.
        if drag.promises > 0 { return mask.isDisjoint(with: [.copy, .move, .generic]) ? [] : .copy }
        // Into one of the dragged items or below it, or from a volume that is going away: nothing.
        guard !facts.sources.contains(where: { $0.contains(target) || isEjecting($0) }) else { return [] }
        let sameFolder = facts.sources.allSatisfy { $0.deletingLastPathComponent().isSamePlace(as: target) }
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
        let cancel = services.dragChecks.request(
            "drag:\(drag.token):\(key)", timeout: services.checkTimeout,
            work: {
                // For promises only the target is looked at: it is there and a folder.
                if promised { return isFolder(target) ? Facts(sources: [], sameVolume: true) : nil }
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

    /// Resolves the addresses and compares volumes; off the main thread. `nil` when an item cannot be resolved:
    /// then nothing of the drag is offered there.
    nonisolated static func facts(
        of addresses: [String], target: URL, sameVolume: (URL, URL) -> Bool
    ) -> Facts? {
        var urls: [URL] = []
        var seen: Set<String> = []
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
            if seen.insert(url.path).inserted { urls.append(url) }
        }
        guard !urls.isEmpty else { return nil }
        return Facts(sources: urls, sameVolume: urls.allSatisfy { sameVolume($0, target) })
    }

    // MARK: - Dropping

    /// Does what the last update of this drag offered for `target`, through the window's `transfer`. Refused when
    /// that update was for another target or offered nothing, or when the target can no longer change by now (a
    /// volume is being ejected, the folder on screen is being left).
    func perform(_ info: NSDraggingInfo, target: URL, from window: BrowserWindowController) -> Bool {
        let key = Self.key(target)
        guard let drag, drag.sequence == info.draggingSequenceNumber, let offer = drag.offer, offer.target == key,
            case let .some(.some(facts)) = drag.facts[key], !isEjecting(target),
            !facts.sources.contains(where: isEjecting)
        else { return false }
        drag.offer = nil
        if drag.promises > 0 {
            guard window.canChangeFiles(in: target) else { return false }
            return window.receive(promisedFiles(info), into: target)
        }
        let move = offer.operation == .move
        // What lies in the target already does not move, as with ⌥⌘V.
        let sources = move ? facts.sources.filter { !$0.deletingLastPathComponent().isSamePlace(as: target) } : facts.sources
        guard !sources.isEmpty, window.canChangeFiles(in: target) else { return false }
        return window.transfer(sources, kind: move ? .move : .copy, into: target)
    }
}
