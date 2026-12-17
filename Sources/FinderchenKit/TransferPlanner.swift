import Darwin
import Foundation

/// What `prepare` decided for one item. `run` looks at the target again before it acts on the decision.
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
        case answered(ConflictChoice, target: ItemIdentity, children: [String: PlannedItem])
    }

    let source: URL
    let folder: URL
    let name: String
    var decision: Decision

    var target: URL { folder.appendingPathComponent(name, isDirectory: false) }
}

/// The user's answers to conflicts. "For all" holds for the rest of one transfer, per pair.
final class ConflictAnswers {
    private let decider: TransferDecider
    private var forAll: [Conflict.Pair: ConflictChoice] = [:]

    init(decider: TransferDecider) {
        self.decider = decider
    }

    /// `nil` when the user cancelled.
    func answer(_ conflict: Conflict) -> ConflictChoice? {
        if let stored = forAll[conflict.pair] { return Self.fitted(stored, conflict.pair) }
        guard let (choice, all) = decider.resolve(conflict) else { return nil }
        if all, choice != .merge || conflict.pair == .folders { forAll[conflict.pair] = choice }
        return Self.fitted(choice, conflict.pair)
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
        var sourceChains: [[ItemIdentity]]
        var totalItems: Int
        var totalBytes: Int64
    }

    let request: TransferRequest
    let environment: OperationEnvironment
    let control: OperationControl
    let decider: TransferDecider
    let answers: ConflictAnswers

    private var isMove: Bool { request.kind != .copy }

    func plan() throws -> Plan {
        let folder = request.folder
        try FileChecks.requireWritable(folder, naming: folder)
        let folderChain = FileChecks.chain(ofFolder: folder)
        var skipped: [URL] = []
        let sources = try look(at: request.sources, skipped: &skipped)

        for source in sources {
            if FileChecks.isFolder(source.info), folderChain.contains(ItemIdentity(source.info)) {
                throw FileFailure(url: source.url, reason: .intoItself)
            }
            if isMove { try FileChecks.requireWritable(source.url.deletingLastPathComponent(), naming: source.url) }
        }
        let chains = sources.map { [ItemIdentity($0.info)] + $0.parents }
        let level = sources.map { source -> Candidate in
            let isBeside = source.parents.first != nil && source.parents.first == folderChain.first
            return Candidate(url: source.url, info: source.info, isBeside: isBeside)
        }
        let items = try decide(level, into: folder, moreAfter: false, chains: chains, skipped: &skipped)
        var plan = Plan(items: items, skipped: skipped, sourceChains: chains, totalItems: 0, totalBytes: 0)
        count(items, into: &plan)
        return plan
    }

    // MARK: - Sources

    private struct Source {
        let url: URL
        let info: stat
        let parents: [ItemIdentity]
    }

    /// Looks at every source; a vanished one goes through the decider. Doubles and items whose folder is
    /// in the list as well are dropped.
    private func look(at urls: [URL], skipped: inout [URL]) throws -> [Source] {
        var found: [Source] = []
        for url in urls {
            guard let info = try lookAt(url) else {
                skipped.append(url)
                continue
            }
            found.append(Source(url: url, info: info, parents: FileChecks.chain(ofFolder: url.deletingLastPathComponent())))
        }
        let identities = found.map { ItemIdentity($0.info) }
        return found.enumerated().filter { index, source in
            let own = identities[index]
            if identities[..<index].contains(own) { return false }
            return !identities.contains { $0 != own && source.parents.contains($0) }
        }.map(\.element)
    }

    /// `nil` when the user skipped it.
    private func lookAt(_ url: URL) throws -> stat? {
        while true {
            try control.checkpoint()
            if let info = FileChecks.info(url) { return info }
            switch decider.handle(FileFailure(url: url, errno: errno)) {
            case .retry: continue
            case .skip: return nil
            case .cancel: throw Cancelled()
            }
        }
    }

    // MARK: - Conflicts

    private struct Candidate {
        let url: URL
        let info: stat
        let isBeside: Bool
    }

    private func decide(
        _ candidates: [Candidate], into folder: URL, moreAfter: Bool, chains: [[ItemIdentity]], skipped: inout [URL]
    ) throws -> [PlannedItem] {
        let targets = candidates.map { candidate in
            candidate.isBeside ? nil
                : FileChecks.info(folder.appendingPathComponent(candidate.url.lastPathComponent, isDirectory: false))
        }
        let lastConflict = targets.lastIndex { $0 != nil } ?? -1
        var items: [PlannedItem] = []
        for (index, candidate) in candidates.enumerated() {
            try control.checkpoint()
            let name = candidate.url.lastPathComponent
            var item = PlannedItem(source: candidate.url, folder: folder, name: name, decision: .place)
            defer { items.append(item) }
            if candidate.isBeside {
                item.decision = isMove ? .stay : .copyBeside
                continue
            }
            guard let targetInfo = targets[index] else { continue }
            let target = folder.appendingPathComponent(name, isDirectory: false)
            let more = index < lastConflict || moreAfter
            let sourceFacts = FileChecks.facts(candidate.url, info: candidate.info)
            let targetFacts = FileChecks.facts(target, info: targetInfo)
            let conflict = Conflict(
                source: sourceFacts, target: targetFacts, pair: FileChecks.pair(sourceFacts, targetFacts), hasMore: more)
            guard let choice = answers.answer(conflict) else { throw Cancelled() }
            let identity = ItemIdentity(targetInfo)
            var children: [String: PlannedItem] = [:]
            switch choice {
            case .skip:
                skipped.append(candidate.url)
                item.decision = .skip
                continue
            case .replace:
                if chains.contains(where: { $0.contains(identity) }) { throw FileFailure(url: target, reason: .containsSource) }
            case .merge:
                let inner = try FileChecks.names(in: candidate.url).compactMap { childName -> Candidate? in
                    let url = candidate.url.appendingPathComponent(childName, isDirectory: false)
                    return FileChecks.info(url).map { Candidate(url: url, info: $0, isBeside: false) }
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
            if !isMove || !environment.isSameVolume(item.source, item.folder) {
                plan.totalBytes += FileChecks.regularBytes(item.source)
            }
        }
    }
}
