import AppKit
import UniformTypeIdentifiers

/// Whether opening a file would start code that its row does not show: a link or a Finder alias that leads to a
/// program, an executable file that looks like a document, a name with characters nobody sees. Looks at what the system
/// would open right now, not at what the list read earlier.
public enum LaunchCheck {
    /// What a row hides.
    public enum Disguise: Equatable, Sendable {
        /// A link or an alias that leads to a program or script with another name.
        case leads(to: String)
        /// An alias that leads somewhere finderchen cannot look without mounting or asking.
        case leadsNowhereKnown
        /// The file itself runs, though its name does not say so. `app` runs it, `nil` when it is a program of its own.
        case runs(in: String?)
    }

    /// `nil` when nothing runs, or when the name says that something does. Only called off the main thread: it reads
    /// the item, what it leads to and the application that would open it.
    public static func disguise(of item: URL) -> Disguise? {
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) != nil
        guard let target = target(of: item) else { return .leadsNowhereKnown }
        guard let runner = runner(of: target) else { return nil }
        let name = item.lastPathComponent
        if saysCode(name) { return nil }
        if isLink || target.path != item.path { return .leads(to: target.lastPathComponent) }
        return .runs(in: runner.name)
    }

    /// Follows links and aliases to the end; `item` itself for anything else. `nil` for an alias that does not resolve
    /// without a question or a mount, and for a chain that does not end.
    private static func target(of item: URL) -> URL? {
        var url = item
        for _ in 0..<16 {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            // Only the item itself: with nothing to follow it keeps its spelling. A link into nowhere starts nothing.
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK {
                guard realpath(url.path, &buffer) != nil else { return url }
                url = URL(fileURLWithPath: String(cString: buffer))
            }
            guard isAliasFile(url) else { return url }
            guard let next = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) else { return nil }
            url = next
        }
        return nil
    }

    /// A Finder alias; a link, which the system counts as one too, is not meant.
    private static func isAliasFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        return values?.isAliasFile == true && values?.isSymbolicLink != true
    }

    private struct Runner {
        /// The application that runs the file, `nil` for a program of its own.
        let name: String?
    }

    /// What would run `target` as code when it is opened; `nil` when an application only shows it.
    private static func runner(of target: URL) -> Runner? {
        let values = try? target.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey])
        guard let type = values?.contentType else { return nil }
        if type.conforms(to: .application) { return Runner(name: nil) }
        if values?.isDirectory == true { return nil }
        // These lead on to anything, also to a program.
        if type.conforms(to: .internetLocation), !type.conforms(to: .webInternetLocation) { return Runner(name: nil) }
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: target) else { return nil }
        let name = FileNames.shown(app.deletingPathExtension().lastPathComponent)
        return type.conforms(to: .javaArchive) || type.conforms(to: .terminalSettings) || isShell(app) ? Runner(name: name) : nil
    }

    /// Whether an application runs files instead of showing them: terminals say so themselves, whichever is installed.
    static func isShell(_ app: URL) -> Bool {
        let types = Bundle(url: app)?.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return types.contains { $0["CFBundleTypeRole"] as? String == "Shell" }
    }

    /// Whether a name tells everybody that it is a program or script: by its extension, with nothing in it that hides
    /// or moves that extension.
    static func saysCode(_ name: String) -> Bool {
        guard !hidesText(name), let type = UTType(filenameExtension: fileExtension(of: name)) else { return false }
        return [.application, .executable, .script, .terminalSettings, .internetLocation].contains { type.conforms(to: $0) }
    }

    /// Characters nobody sees, line breaks, and runs of blanks that push the extension out of sight.
    private static func hidesText(_ name: String) -> Bool {
        var blanks = 0
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            case .spaceSeparator: blanks += 1
            default: blanks = 0
            }
            if blanks > 2 || scalar.properties.isDefaultIgnorableCodePoint { return true }
        }
        return blanks > 0
    }
}

extension UTType {
    fileprivate static let javaArchive = UTType(importedAs: "com.sun.java-archive")
    fileprivate static let terminalSettings = UTType(importedAs: "com.apple.terminal.settings")
    fileprivate static let webInternetLocation = UTType(importedAs: "com.apple.web-internet-location")
}
