import Darwin
import Foundation
import XCTest

/// Every throwaway folder of a test goes when the test ends, also when it failed and also when something of the
/// test lives on (a window, a closure) and never lets go of its folder. A write that is still on its way may bring a
/// folder back after that: the end of the test bundle looks at all of them once more.
final class TestFolders: NSObject, XCTestObservation, @unchecked Sendable {
    private static let shared: TestFolders = {
        let folders = TestFolders()
        XCTestObservationCenter.shared.addTestObserver(folders)
        // The check that no test makes a sound starts with the first throwaway folder of the bundle.
        SoundGuard.install()
        FinderGuard.install()
        return folders
    }()

    private let lock = NSLock()
    private var ofThisTest: [URL] = []
    private var all: [URL] = []

    static func register(_ url: URL) {
        let folders = shared
        folders.lock.lock()
        folders.ofThisTest.append(url)
        folders.all.append(url)
        folders.lock.unlock()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        lock.lock()
        let urls = ofThisTest
        ofThisTest = []
        lock.unlock()
        urls.forEach(Self.remove)
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        lock.lock()
        let urls = all
        all = []
        lock.unlock()
        urls.forEach(Self.remove)
    }

    /// Removes the folder with everything in it, also what a test locked, made read-only or guarded by an ACL.
    static func remove(_ url: URL) {
        var pending = [url.path]
        while let path = pending.popLast() {
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            lchflags(path, 0)
            if info.st_mode & S_IFMT != S_IFLNK, let empty = acl_init(0) {
                acl_set_link_np(path, ACL_TYPE_EXTENDED, empty)
                acl_free(UnsafeMutableRawPointer(empty))
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            chmod(path, 0o700)
            pending += ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { path + "/" + $0 }
        }
        try? FileManager.default.removeItem(at: url)
    }
}
