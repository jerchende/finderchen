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

    /// `keeping` has one flag per entry that is passed on the way to the target (nearest first):
    /// true keeps it (it could not be checked), false drops it (it is gone). Kept entries stay
    /// reachable through the other direction.
    public mutating func back(leaving: Entry, keeping: [Bool] = []) -> Entry? {
        let passed = Array(backStack.suffix(keeping.count).reversed())
        guard passed.count == keeping.count else { return nil }
        backStack.removeLast(passed.count)
        guard let target = backStack.popLast() else {
            backStack.append(contentsOf: passed.reversed())
            return nil
        }
        Self.push(leaving, onto: &forwardStack)
        for (entry, keep) in zip(passed, keeping) where keep { Self.push(entry, onto: &forwardStack) }
        current = target.folder
        return target
    }

    public mutating func forward(leaving: Entry, keeping: [Bool] = []) -> Entry? {
        let passed = Array(forwardStack.suffix(keeping.count).reversed())
        guard passed.count == keeping.count else { return nil }
        forwardStack.removeLast(passed.count)
        guard let target = forwardStack.popLast() else {
            forwardStack.append(contentsOf: passed.reversed())
            return nil
        }
        Self.push(leaving, onto: &backStack)
        for (entry, keep) in zip(passed, keeping) where keep { Self.push(entry, onto: &backStack) }
        current = target.folder
        return target
    }
}
