import Foundation

/// Back and forward stacks. Each step stores the state of the folder being left, so going back
/// or forward can restore selection and scroll position.
public struct NavigationHistory {
    public struct Entry: Equatable {
        public var folder: URL
        public var selection: Set<String>
        public var scrollY: Double

        public init(folder: URL, selection: Set<String>, scrollY: Double) {
            self.folder = folder
            self.selection = selection
            self.scrollY = scrollY
        }
    }

    public static let limit = 100

    public private(set) var current: URL
    private var backStack: [Entry] = []
    private var forwardStack: [Entry] = []

    public init(start: URL) {
        current = start
    }

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    private static func push(_ entry: Entry, onto stack: inout [Entry]) {
        stack.append(entry)
        if stack.count > limit { stack.removeFirst(stack.count - limit) }
    }

    /// Visiting the folder that is already current adds nothing.
    public mutating func visit(_ folder: URL, leaving: Entry) {
        guard folder.standardizedFileURL.path != current.standardizedFileURL.path else { return }
        Self.push(leaving, onto: &backStack)
        forwardStack.removeAll()
        current = folder
    }

    /// Folders of the back and forward steps, nearest first.
    public var backFolders: [URL] { backStack.reversed().map(\.folder) }
    public var forwardFolders: [URL] { forwardStack.reversed().map(\.folder) }

    /// The current folder was replaced by another one (it vanished): no step is added.
    public mutating func replaceCurrent(with folder: URL) {
        current = folder
    }

    /// `discarding` nearest steps are dropped first (entries that no longer exist).
    public mutating func back(leaving: Entry, discarding: Int = 0) -> Entry? {
        backStack.removeLast(min(max(discarding, 0), backStack.count))
        guard let target = backStack.popLast() else { return nil }
        Self.push(leaving, onto: &forwardStack)
        current = target.folder
        return target
    }

    public mutating func forward(leaving: Entry, discarding: Int = 0) -> Entry? {
        forwardStack.removeLast(min(max(discarding, 0), forwardStack.count))
        guard let target = forwardStack.popLast() else { return nil }
        Self.push(leaving, onto: &backStack)
        current = target.folder
        return target
    }
}
