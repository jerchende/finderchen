import Foundation

/// Sort order per folder. Only orders that differ from the folder's default are stored.
/// Keys are standardized paths without a trailing slash.
public struct FolderSorts: Codable, Equatable {
    private var orders: [String: SortOrder] = [:]
    private var downloadsKey: String

    private enum CodingKeys: String, CodingKey { case orders }

    public static var userDownloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// `downloads` is injectable for tests.
    public init(downloads: URL = FolderSorts.userDownloads) {
        downloadsKey = Self.key(downloads)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // One broken entry must not cost all the others.
        let all = try container.decode([String: Lossy<SortOrder>].self, forKey: .orders)
        orders = all.compactMapValues(\.value)
        downloadsKey = Self.key(Self.userDownloads)
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private func defaultOrder(forKey key: String) -> SortOrder {
        key == downloadsKey ? .newestFirst : .byName
    }

    public func order(for folder: URL) -> SortOrder {
        let key = Self.key(folder)
        return orders[key] ?? defaultOrder(forKey: key)
    }

    public mutating func set(_ order: SortOrder, for folder: URL) {
        store(order, forKey: Self.key(folder))
    }

    private mutating func store(_ order: SortOrder, forKey key: String) {
        if order == defaultOrder(forKey: key) {
            orders[key] = nil
        } else {
            orders[key] = order
        }
    }

    /// A folder was renamed or moved: its entry and the entries of its subfolders follow. Entries that lay at the
    /// target before go away first: they belonged to an item that is no longer there.
    public mutating func move(from old: URL, to new: URL) {
        let oldKey = Self.key(old)
        let newKey = Self.key(new)
        guard oldKey != newKey else { return }
        let prefix = oldKey.hasSuffix("/") ? oldKey : oldKey + "/"
        let newPrefix = newKey.hasSuffix("/") ? newKey : newKey + "/"
        let moved = orders.filter { $0.key == oldKey || $0.key.hasPrefix(prefix) }
        for key in orders.keys where key == newKey || key.hasPrefix(newPrefix) { orders[key] = nil }
        for key in moved.keys { orders[key] = nil }
        for (key, order) in moved {
            let target = key == oldKey ? newKey : newPrefix + key.dropFirst(prefix.count)
            store(order, forKey: target)
        }
    }
}

/// Decodes to nil instead of throwing, so one bad element can be skipped.
struct Lossy<Wrapped: Decodable>: Decodable {
    let value: Wrapped?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Wrapped.self)
    }
}
