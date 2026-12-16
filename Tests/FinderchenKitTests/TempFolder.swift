import Foundation

/// A throwaway folder that removes itself on `deinit`.
final class TempFolder {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("finderchen-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String, size: Int = 0, modified: Date? = nil) throws {
        let fileURL = url.appendingPathComponent(name)
        try Data(count: size).write(to: fileURL)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: fileURL.path)
        }
    }

    @discardableResult
    func folder(_ name: String) throws -> URL {
        let folderURL = url.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return folderURL
    }
}
