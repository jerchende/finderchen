import AppKit
import FinderchenKit

/// Copied and cut files on the pasteboard, written the way Finder writes them (one item per file, the file URL and
/// the name as text) so that other programs paste them and finderchen pastes theirs.
///
/// Reading the contents of the general pasteboard can make the system ask the user for permission (an app that
/// reads it without a paste of the user, see `NSPasteboard.accessBehavior`). So everything that runs without a
/// key press looks at `changeCount` and at the types only; the contents are read in `read()`, which only the paste
/// commands call. There is no timer: `refresh()` runs when something asks and when a window comes to the front.
@MainActor
final class FileClipboard {
    /// Marks what is cut. Everything else on the pasteboard is a plain file URL.
    static let cutType = NSPasteboard.PasteboardType("net.erchen.finderchen.cut")
    private static let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")

    /// A claim on the contents that are being moved, so that no second paste moves them again.
    final class Reservation {
        fileprivate(set) var changeCount: Int
        fileprivate init(_ changeCount: Int) { self.changeCount = changeCount }
    }

    private struct Write {
        var changeCount: Int
        var urls: [URL]
        var isCut: Bool
        var paths: Set<String>
    }

    let pasteboard: NSPasteboard
    /// The clipboard changed: by finderchen, or noticed by `refresh()`.
    var onChange: (() -> Void)?
    /// How often the contents were read; tests check that only the paste commands do.
    private(set) var contentReads = 0
    /// What the last `read()` saw: the change count and whether the contents carried the mark.
    private var lastRead: (changeCount: Int, isCut: Bool)?
    private var reservations: [Reservation] = []
    /// What finderchen wrote last and still knows is there.
    private var written: Write?
    private var seen: Int
    private var typesCache: (changeCount: Int, hasFiles: Bool)?

    init(pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
        seen = pasteboard.changeCount
    }

    // MARK: - Writing

    func copy(_ urls: [URL]) { write(urls, cut: false) }
    func cut(_ urls: [URL]) { write(urls, cut: true) }

    /// A text replaces the files. Finderchen wrote it, so it is no change to notice later.
    func copyText(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        wrote(nil)
    }

    private func write(_ urls: [URL], cut: Bool) {
        guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        let items = urls.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setString(FileNames.shown(url.lastPathComponent), forType: .string)
            if cut { item.setString("1", forType: Self.cutType) }
            return item
        }
        pasteboard.writeObjects(items)
        wrote(Write(changeCount: 0, urls: urls, isCut: cut, paths: Set(urls.map { $0.standardizedFileURL.path })))
    }

    private func wrote(_ write: Write?) {
        let count = pasteboard.changeCount
        written = write.map { var copy = $0; copy.changeCount = count; return copy }
        seen = count
        typesCache = nil
        onChange?()
    }

    // MARK: - What it knows without reading

    /// Whether what finderchen wrote and still knows to be there is cut. Nothing is after a restart.
    var isCut: Bool { written?.isCut == true }

    func isCut(_ url: URL) -> Bool { isCut && written?.paths.contains(url.standardizedFileURL.path) == true }

    /// The names of the cut files in `folder`; no file access.
    func cutNames(in folder: URL) -> Set<String> {
        guard let written, written.isCut else { return [] }
        let base = folder.standardizedFileURL.path
        var names: Set<String> = []
        for url in written.urls {
            let place = url.standardizedFileURL
            if place.deletingLastPathComponent().path == base { names.insert(place.lastPathComponent) }
        }
        return names
    }

    /// Looks at the change count only. A write by someone else ends the knowledge about what is cut.
    func refresh() {
        let count = pasteboard.changeCount
        guard count != seen else { return }
        seen = count
        typesCache = nil
        if let written, written.changeCount != count { self.written = nil }
        onChange?()
    }

    /// Whether files are on the pasteboard, from the types only.
    var hasFiles: Bool {
        let count = pasteboard.changeCount
        if let cache = typesCache, cache.changeCount == count { return cache.hasFiles }
        let types = pasteboard.types ?? []
        let value = types.contains(.fileURL) || types.contains(Self.filenamesType)
        typesCache = (count, value)
        return value
    }

    // MARK: - Reading

    /// Whether the contents read last carried the mark of a cut.
    var lastReadIsCut: Bool { lastRead?.isCut == true }

    /// The files on the pasteboard, in order. Only for a paste command. File reference URLs become path URLs here,
    /// so that the job can be created in the same turn; addresses that are no files are ignored.
    func read() -> [URL] {
        contentReads += 1
        let count = pasteboard.changeCount
        var urls: [URL] = []
        var seenPaths: Set<String> = []
        var isCut = false
        func add(_ text: String) {
            // `NSURL` keeps a file reference as one; `URL` may already resolve it on its own.
            guard let address = NSURL(string: text) else { return }
            var url = address as URL
            if address.isFileReferenceURL() {
                guard let path = address.filePathURL else { return }
                url = path
            }
            guard url.isFileURL, seenPaths.insert(url.standardizedFileURL.path).inserted else { return }
            urls.append(url)
        }
        for item in pasteboard.pasteboardItems ?? [] {
            if let mark = item.string(forType: Self.cutType), !mark.isEmpty { isCut = true }
            if let text = item.string(forType: .fileURL) { add(text) }
        }
        if urls.isEmpty, let names = pasteboard.propertyList(forType: Self.filenamesType) as? [String] {
            for name in names { add(URL(fileURLWithPath: name).absoluteString) }
        }
        lastRead = (count, isCut)
        return urls
    }

    // MARK: - Moving once

    /// Whether the contents on the pasteboard now are being moved.
    var isReserved: Bool {
        let count = pasteboard.changeCount
        return reservations.contains { $0.changeCount == count }
    }

    /// Reserves the contents `read()` saw last, for a move; `nil` when they are reserved already or changed since.
    func reserve() -> Reservation? {
        guard let lastRead, lastRead.changeCount == pasteboard.changeCount, !isReserved else { return nil }
        let reservation = Reservation(lastRead.changeCount)
        reservations.append(reservation)
        return reservation
    }

    func release(_ reservation: Reservation) {
        reservations.removeAll { $0 === reservation }
    }

    /// Empties the pasteboard, but only if it still has the contents that were read (or reserved): what the user
    /// copied meanwhile stays.
    func takeCut(_ reservation: Reservation? = nil) {
        guard let expected = reservation?.changeCount ?? lastRead?.changeCount,
            pasteboard.changeCount == expected
        else { return }
        pasteboard.clearContents()
        wrote(nil)
    }

    // MARK: - Moved in finderchen

    /// Something that lies on the pasteboard was renamed or moved: the paths follow, with the mark kept. Only when
    /// the pasteboard is still the one finderchen wrote.
    func moved(from old: URL, to new: URL) {
        guard let written, written.changeCount == pasteboard.changeCount else { return }
        let base = old.standardizedFileURL.pathComponents
        var changed = false
        let urls = written.urls.map { url -> URL in
            let parts = url.standardizedFileURL.pathComponents
            guard parts.starts(with: base) else { return url }
            changed = true
            var path = new.standardizedFileURL.path
            for part in parts.dropFirst(base.count) { path += (path == "/" ? "" : "/") + part }
            return URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath)
        }
        guard changed else { return }
        let before = written.changeCount
        let held = reservations.filter { $0.changeCount == before }
        let wasRead = lastRead?.changeCount == before
        write(urls, cut: written.isCut)
        for reservation in held { reservation.changeCount = pasteboard.changeCount }
        if wasRead, let read = lastRead { lastRead = (pasteboard.changeCount, read.isCut) }
    }
}
