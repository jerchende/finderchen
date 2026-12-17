import Foundation

@testable import FinderchenKit

/// Moves items into a folder of its own instead of the user's Trash. `unavailable` behaves like a volume without one.
struct FakeTrasher: Trasher {
    let folder: URL?

    init(folder: URL) { self.folder = folder }
    private init() { folder = nil }

    static let unavailable = FakeTrasher()

    func trash(_ url: URL) throws -> URL {
        guard let folder else { throw FileFailure(url: url, reason: .noTrash) }
        let name = url.lastPathComponent
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 1
        while true {
            let candidateName = number == 1 ? name : (ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            let target = folder.appendingPathComponent(candidateName)
            do {
                try FileMover.move(url, to: target)
                return target
            } catch let failure as FileFailure where failure.reason == .taken {
                number += 1
            }
        }
    }
}
