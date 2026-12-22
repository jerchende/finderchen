import Darwin
import Foundation

/// What `prepare` decided for one item. `run` looks at the source and the target again before it acts.
struct PlannedItem {
    enum Decision {
        /// The name was free.
        case place
        /// Copied into the folder it lies in: "Name Kopie", never a conflict.
        case copyBeside
        /// Moved into the folder it lies in: nothing to do.
        case stay
        case skip
        /// The answer for the target the user saw; merges carry the plans of the children by name.
        case answered(ConflictChoice, target: Identity, children: [String: PlannedItem])
    }

    let source: ItemPath
    /// The source's name as stored; the item keeps it in the target folder.
    let name: String
    let folder: ItemPath
    /// The source as it was planned: an item found there later is not the one the user chose.
    var identity: Identity
    var isFolder: Bool
    var decision: Decision

    var target: ItemPath { folder.child(name) }

    /// The source with its stored name: a top-level source path comes from a URL, which decomposes names.
    var storedSource: ItemPath {
        let path = source.path
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return source }
        return ItemPath(path: String(path[...slash]) + name, url: source.url)
    }
}

/// The user's answers to conflicts. "For all" holds for the rest of one transfer, per pair.
final class ConflictAnswers {
    private let decider: TransferDecider
    private var forAll: [Conflict.Pair: ConflictChoice] = [:]
    /// Every conflict answered with skip, in order.
    private(set) var skips: [ConflictSkip] = []

    init(decider: TransferDecider) {
        self.decider = decider
    }

    /// `nil` when the user cancelled. A skip is noted, with whether a "for all" answer gave it.
    func answer(_ conflict: Conflict) -> ConflictChoice? {
        if let stored = forAll[conflict.pair] {
            return noted(Self.fitted(stored, conflict.pair), conflict, byEarlierAnswer: true)
        }
        guard let (choice, all) = decider.resolve(conflict) else { return nil }
        if all, choice != .merge || conflict.pair == .folders { forAll[conflict.pair] = choice }
        return noted(Self.fitted(choice, conflict.pair), conflict, byEarlierAnswer: false)
    }

    private func noted(_ choice: ConflictChoice, _ conflict: Conflict, byEarlierAnswer: Bool) -> ConflictChoice {
        if choice == .skip {
            skips.append(ConflictSkip(source: conflict.source.url, pair: conflict.pair, byEarlierAnswer: byEarlierAnswer))
        }
        return choice
    }

    /// An answer that does not fit the pair keeps both.
    static func fitted(_ choice: ConflictChoice, _ pair: Conflict.Pair) -> ConflictChoice {
        choice == .merge && pair != .folders ? .keepBoth : choice
    }
}

/// The part of `prepare` that looks and asks: checks every source, removes doubles, asks all conflicts known
/// at the start (inside merges too) and counts the totals. Changes nothing.
struct TransferPlanner {
    struct Plan {
        var items: [PlannedItem]
        var skipped: [URL]
        /// Every top-level source with all folders above it, to refuse replacing what contains one.
        var sourceChains: [[Identity]]
        var totalItems: Int
        var totalBytes: Int64
        /// The target folder that was checked.
        var target: TargetFolder?
    }

    let request: TransferRequest
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    let answers: ConflictAnswers
    let companions: Companions

    private var isMove: Bool { request.kind != .copy }

    func plan() throws -> Plan {
        let folder = ItemPath(request.folder)
        try FileChecks.requireWritable(folder.path, naming: folder.url)
        let target = TargetFolder(folder)
        let folderChain = FileChecks.chain(ofFolder: folder.path)
        var skipped: [URL] = []
        let found = try look(at: request.sources, skipped: &skipped)
        let kept = Dictionary(grouping: found, by: \.folderPath).mapValues { sources in
            Set(companions.withoutAttributes(sources, in: sources[0].folderPath) { $0.name }.map(\.name))
        }
        let sources = found.filter { kept[$0.folderPath]?.contains($0.name) == true }

        for source in sources {
            if FileChecks.isFolder(source.info), folderChain.contains(Identity(source.info)) {
                throw FileFailure(url: source.item.url, reason: .intoItself)
            }
            if isMove { try FileChecks.requireWritable(source.folderPath, naming: source.item.url) }
        }
        let chains = sources.map { [Identity($0.info)] + $0.parents }
        let level = sources.map { source in
            Candidate(
                source: source.item, name: source.name, info: source.info,
                isBeside: source.parents.first != nil && source.parents.first == folderChain.first)
        }
        let items = try decide(level, into: folder, moreAfter: false, chains: chains, skipped: &skipped)
        var plan = Plan(items: items, skipped: skipped, sourceChains: chains, totalItems: 0, totalBytes: 0)
        plan.target = target
        count(items, into: &plan)
        return plan
    }

    // MARK: - Sources

    struct Source {
        let item: ItemPath
        let folderPath: String
        let name: String
        let info: stat
        let parents: [Identity]
    }

    /// Looks at every source; a vanished one, and for a move a locked one, goes through the decider. Doubles
    /// (same folder, same stored name) and items whose folder is in the list as well are dropped. Packing and
    /// unpacking look at their sources in the same way.
    func look(at urls: [URL], skipped: inout [URL]) throws -> [Source] {
        var found: [Source] = []
        for url in urls {
            let item = ItemPath(url)
            guard let (info, name) = try lookAt(item) else {
                skipped.append(url)
                continue
            }
            let folderPath = url.deletingLastPathComponent().path
            found.append(
                Source(
                    item: item, folderPath: folderPath, name: name, info: info,
                    parents: FileChecks.chain(ofFolder: folderPath)))
        }
        let identities = found.map { Identity($0.info) }
        return found.enumerated().filter { index, source in
            let isDouble = found[..<index].contains { $0.name == source.name && $0.parents.first == source.parents.first }
            return !isDouble && !identities.contains { $0 != identities[index] && source.parents.contains($0) }
        }.map(\.element)
    }

    /// The item and its stored name; `nil` when the user skipped it.
    private func lookAt(_ item: ItemPath) throws -> (stat, String)? {
        while true {
            try control.checkpoint()
            let failure: FileFailure
            if let info = FileChecks.info(item.path), let name = FileChecks.storedName(item.path) {
                // A locked item can be copied but never leave its place.
                guard isMove, FileChecks.isLocked(info) else { return (info, name) }
                failure = FileFailure(url: item.url, reason: .locked)
            } else {
                failure = FileFailure(url: item.url, errno: errno)
            }
            switch decider.handle(failure) {
            case .retry: continue
            case .skip: return nil
            case .cancel: throw Cancelled()
            }
        }
    }

    // MARK: - Conflicts

    private struct Candidate {
        let source: ItemPath
        let name: String
        let info: stat
        let isBeside: Bool
    }

    private func decide(
        _ candidates: [Candidate], into folder: ItemPath, moreAfter: Bool, chains: [[Identity]], skipped: inout [URL]
    ) throws -> [PlannedItem] {
        let targets = candidates.map { $0.isBeside ? nil : FileChecks.info(folder.child($0.name).path) }
        let lastConflict = targets.lastIndex { $0 != nil } ?? -1
        var items: [PlannedItem] = []
        for (index, candidate) in candidates.enumerated() {
            try control.checkpoint()
            var item = PlannedItem(
                source: candidate.source, name: candidate.name, folder: folder, identity: Identity(candidate.info),
                isFolder: FileChecks.isFolder(candidate.info), decision: .place)
            defer { items.append(item) }
            if candidate.isBeside {
                item.decision = isMove ? .stay : .copyBeside
                continue
            }
            guard let targetInfo = targets[index] else { continue }
            let target = item.target
            let more = index < lastConflict || moreAfter
            let sourceFacts = FileChecks.facts(candidate.source.url, info: candidate.info)
            let targetFacts = FileChecks.facts(target.url, info: targetInfo)
            let conflict = Conflict(
                source: sourceFacts, target: targetFacts, pair: FileChecks.pair(sourceFacts, targetFacts), hasMore: more)
            guard let choice = answers.answer(conflict) else { throw Cancelled() }
            let identity = Identity(targetInfo)
            var children: [String: PlannedItem] = [:]
            switch choice {
            case .skip:
                skipped.append(candidate.source.url)
                item.decision = .skip
                continue
            case .replace:
                if chains.contains(where: { $0.contains(identity) }) { throw FileFailure(url: target.url, reason: .containsSource) }
            case .merge:
                guard let listed = try listChildren(of: candidate) else {
                    skipped.append(candidate.source.url)
                    item.decision = .skip
                    continue
                }
                let inner = listed.map {
                    Candidate(source: candidate.source.child($0.name), name: $0.name, info: $0.info, isBeside: false)
                }
                for child in try decide(inner, into: target, moreAfter: more, chains: chains, skipped: &skipped) {
                    children[child.name] = child
                }
            case .keepBoth:
                break
            }
            item.decision = .answered(choice, target: identity, children: children)
        }
        return items
    }

    /// `nil` when the user skipped the folder after a failure.
    private func listChildren(of candidate: Candidate) throws -> [ListedItem]? {
        var expected = Identity(candidate.info)
        while true {
            do {
                return companions.withoutAttributes(
                    try FileChecks.list(candidate.source, expected: expected), in: candidate.source.path) { $0.name }
            } catch let failure as FileFailure {
                switch decider.handle(failure) {
                case .retry:
                    // Looks at the folder as it is now.
                    if let info = FileChecks.info(candidate.source.path) { expected = Identity(info) }
                    continue
                case .skip: return nil
                case .cancel: throw Cancelled()
                }
            }
        }
    }

    // MARK: - Totals

    /// Items are the units placed one by one (a merge counts its children); bytes only what is copied.
    private func count(_ items: [PlannedItem], into plan: inout Plan) {
        for item in items {
            switch item.decision {
            case .skip, .stay:
                continue
            case .answered(.merge, _, let children):
                count(Array(children.values), into: &plan)
                continue
            default:
                break
            }
            plan.totalItems += 1
            if !isMove || !environment.isSameVolume(item.source.url, item.folder.url) {
                plan.totalBytes += FileChecks.regularBytes(item.source.path)
            }
        }
    }
}
