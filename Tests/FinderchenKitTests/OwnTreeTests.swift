import Darwin
import XCTest

@testable import FinderchenKit

/// Removing a tree for good while someone else changes it: nothing outside the tree goes, whatever takes the place of
/// its folders. "Outside" is always a folder of the test's own.
final class OwnTreeTests: XCTestCase {
    private func identity(_ f: TransferFixture, _ relative: String) throws -> Identity {
        try XCTUnwrap(Identity(path: f.url(relative).path), relative)
    }

    private func swap(_ f: TransferFixture, _ relative: String, to aside: String, linkTo target: String) {
        XCTAssertEqual(rename(f.url(relative).path, f.url(aside).path), 0)
        XCTAssertEqual(symlink(f.url(target).path, f.url(relative).path), 0)
    }

    /// Everyone may neither read nor delete it, also its owner.
    private func deny(_ f: TransferFixture, _ relative: String) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone deny read,execute,delete,delete_child", f.url(relative).path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
    }

    // MARK: - Races

    func testARootSwappedForALinkLeadsNowhereElse() throws {
        for isOwn in [false, true] {
            let f = try TransferFixture()
            for name in ["Documents/a.txt", "Documents/Sub/b.txt", "notes.txt"] {
                try f.write("private", "outside/" + name)
                try f.write("filler", "X/" + name)
            }
            let before = treeSnapshot(f.url("outside"))
            var isSwapped = false

            OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: isOwn) { name in
                guard name != "X", !isSwapped else { return }
                isSwapped = true
                self.swap(f, "X", to: "aside", linkTo: "outside")
            }

            XCTAssertTrue(isSwapped)
            XCTAssertEqual(treeSnapshot(f.url("outside")), before, "isOwn: \(isOwn)")
            XCTAssertEqual(OwnTree.names(in: f.url("aside").path), [], "the agreed folder itself is emptied")
            XCTAssertTrue(f.exists("X"), "the link is not the item agreed to, so the caller sees that it failed")
        }
    }

    func testAFolderSwappedForALinkBeforeItIsOpenedIsNotEntered() throws {
        for relative in ["X", "X/Sub"] {
            let f = try TransferFixture()
            try f.write("private", "outside/a.txt")
            try f.write("filler", "X/Sub/a.txt")
            let before = treeSnapshot(f.url("outside"))

            OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: false) { name in
                if name == f.url(relative).lastPathComponent { self.swap(f, relative, to: "aside", linkTo: "outside") }
            }

            XCTAssertEqual(treeSnapshot(f.url("outside")), before, relative)
            XCTAssertTrue(f.exists(relative), relative)
        }
    }

    func testAFolderSwappedForALinkWhileItIsEmptiedLeadsNowhereElse() throws {
        let f = try TransferFixture()
        for name in ["a.txt", "b.txt", "c.txt"] {
            try f.write("private", "outside/" + name)
            try f.write("filler", "X/Sub/" + name)
        }
        let before = treeSnapshot(f.url("outside"))
        var isSwapped = false

        OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: false) { name in
            guard name.hasSuffix(".txt"), !isSwapped else { return }
            isSwapped = true
            self.swap(f, "X/Sub", to: "aside", linkTo: "outside")
        }

        XCTAssertTrue(isSwapped)
        XCTAssertEqual(treeSnapshot(f.url("outside")), before)
        XCTAssertEqual(OwnTree.names(in: f.url("aside").path), [])
    }

    /// Deep down the folders far above are closed; the way back up must not lead into the folder one was moved to.
    func testAFolderMovedOutOfADeepTreeLeadsNowhereElse() throws {
        let f = try TransferFixture()
        let upper = "X" + String(repeating: "/d", count: 5)
        try f.write("filler", upper + String(repeating: "/d", count: 60) + "/bottom.txt")
        for name in ["d.txt", "Sub/a.txt"] { try f.write("private", "outside/" + name) }
        let before = treeSnapshot(f.url("outside"))

        OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: false) { name in
            guard name == "bottom.txt" else { return }
            XCTAssertEqual(rename(f.url(upper + "/d").path, f.url("outside/moved").path), 0)
        }

        XCTAssertFalse(f.exists("outside/moved/d"), "what was in the tree is emptied")
        XCTAssertEqual(rmdir(f.url("outside/moved").path), 0)
        XCTAssertEqual(treeSnapshot(f.url("outside")), before)
        XCTAssertTrue(f.exists(upper))
    }

    // MARK: - Names from a file server

    /// No local file system stores a "/" in a name, so the listing is made up here. All of it leads to places in the
    /// test's own folder.
    func testAListedNameWithASlashLeadsNowhereElse() throws {
        for isOwn in [false, true] {
            let f = try TransferFixture()
            for name in ["Documents/a.txt", "Documents/Sub/b.txt", "notes.txt"] {
                try f.write("private", "outside/" + name)
            }
            try f.write("filler", "X/Sub/a.txt")
            XCTAssertEqual(symlink(f.url("outside").path, f.url("X/s").path), 0)
            let before = treeSnapshot(f.url("outside"))
            let hostile = [
                "../outside/Documents", "../outside/notes.txt", "s/Documents", "s/notes.txt", "s/",
                f.url("outside/Documents").path, f.url("outside/notes.txt").path,
            ]
            var looked: Set<String> = []

            OwnTree.remove(
                f.url("X").path, created: try identity(f, "X"), isOwn: isOwn,
                afterLook: { looked.insert($0) },
                listing: { folder in OwnTree.names(in: folder).map { hostile + $0 + hostile } })

            XCTAssertEqual(treeSnapshot(f.url("outside")), before, "isOwn: \(isOwn)")
            XCTAssertEqual(looked, ["X", "Sub", "a.txt", "s"], "none of them is even looked at")
            XCTAssertFalse(f.exists("X"), "what is really in the tree goes")
        }
    }

    // MARK: - Other volumes

    /// A volume mounted below the root, made up through its device number; `MountedVolumeTests` mounts a real one.
    func testAVolumeMountedInTheTreeStaysAsItIs() throws {
        for isOwn in [false, true] {
            let f = try TransferFixture()
            for name in ["X/a.txt", "X/Sub/b.txt", "X/Sub/volume/c.txt", "X/Sub/volume/Deep/d.txt"] { try f.write("x", name) }
            let before = treeSnapshot(f.url("X/Sub/volume"))
            var looked: Set<String> = []

            OwnTree.remove(
                f.url("X").path, created: try identity(f, "X"), isOwn: isOwn, afterLook: { looked.insert($0) },
                deviceOf: { name, info in name == "volume" ? info.st_dev + 1 : info.st_dev })

            XCTAssertEqual(treeSnapshot(f.url("X/Sub/volume")), before, "isOwn: \(isOwn)")
            XCTAssertEqual(looked, ["X", "a.txt", "Sub", "b.txt"])
            XCTAssertFalse(f.exists("X/a.txt"))
        }
    }

    func testAVolumeAtTheRootStaysAsItIs() throws {
        let f = try TransferFixture()
        try f.write("x", "X/a.txt")

        OwnTree.remove(
            f.url("X").path, created: try identity(f, "X"), isOwn: false, deviceOf: { _, info in info.st_dev + 1 })

        XCTAssertEqual(f.text("X/a.txt"), "x")
    }

    func testAMountedVolumeAndALockAreObstacles() throws {
        let f = try TransferFixture()
        for name in ["X/a.txt", "X/volume/b.txt"] { try f.write("x", name) }
        XCTAssertNil(FileChecks.deletionObstacle(in: f.url("X").path))

        let volume = f.url("X/volume")
        // What is locked on the volume is not even looked for.
        XCTAssertEqual(lchflags(f.url("X/volume/b.txt").path, UInt32(UF_IMMUTABLE)), 0)
        let mounted = FileChecks.deletionObstacle(
            in: f.url("X").path, deviceOf: { $0.hasPrefix(volume.path) ? $1.st_dev + 1 : $1.st_dev })
        XCTAssertEqual(mounted?.url.path, volume.path)
        XCTAssertEqual(mounted?.reason, .mountedVolume)
        XCTAssertEqual(
            FileChecks.deletionObstacle(in: f.url("X").path),
            FileFailure(url: f.url("X/volume/b.txt"), reason: .locked))
    }

    // MARK: - What it still removes

    func testAnotherItemAtTheRootStays() throws {
        let f = try TransferFixture()
        try f.write("old", "X/a.txt")
        try f.write("new", "Y/a.txt")

        OwnTree.remove(f.url("Y").path, created: try identity(f, "X"), isOwn: true)

        XCTAssertEqual(f.text("Y/a.txt"), "new")
    }

    func testRemovesADeepTreeWithFewOpenFolders() throws {
        let f = try TransferFixture()
        try f.write("bottom", "X" + String(repeating: "/d", count: 300) + "/a.txt")
        try f.write("beside", "X/d/d/b.txt")
        var most = 0

        OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: false) { _ in most = max(most, openItems(in: f)) }

        XCTAssertFalse(f.exists("X"))
        XCTAssertGreaterThan(most, 1, "the count sees the open folders")
        XCTAssertLessThanOrEqual(most, 34, "32 folders, the one around the root, and one just being opened")
        XCTAssertEqual(openItems(in: f), 0)
    }

    func testRemovesFoldersAndFilesThatForbidIt() throws {
        for isOwn in [false, true] {
            let f = try TransferFixture()
            try f.write("x", "X/closed/a.txt")
            try f.write("x", "X/denied/b.txt")
            try deny(f, "X/denied/b.txt")
            try deny(f, "X/denied")
            XCTAssertEqual(chmod(f.url("X/closed").path, 0), 0)
            XCTAssertEqual(symlink("nowhere", f.url("X/link").path), 0)

            OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: isOwn)

            XCTAssertFalse(f.exists("X"), "isOwn: \(isOwn)")
        }
    }

    func testOnlyOurOwnTreesLoseTheirLocks() throws {
        for isOwn in [false, true] {
            let f = try TransferFixture()
            try f.write("x", "X/closed/locked.txt")
            XCTAssertEqual(lchflags(f.url("X/closed/locked.txt").path, UInt32(UF_IMMUTABLE)), 0)
            XCTAssertEqual(chmod(f.url("X/closed").path, 0), 0)
            XCTAssertEqual(lchflags(f.url("X/closed").path, UInt32(UF_IMMUTABLE)), 0)

            OwnTree.remove(f.url("X").path, created: try identity(f, "X"), isOwn: isOwn)

            XCTAssertEqual(f.exists("X"), !isOwn)
        }
    }

    func testRemovesFromAFolderThatMayOnlyBeWritten() throws {
        let f = try TransferFixture()
        try f.write("x", "drop/X/a.txt")
        let root = try identity(f, "drop/X")
        XCTAssertEqual(chmod(f.url("drop").path, 0o300), 0)

        OwnTree.remove(f.url("drop/X").path, created: root, isOwn: true)

        XCTAssertFalse(f.exists("drop/X"))
    }
}

/// How many descriptors of this process lead to the folder of the test or something in it. Not the number of the next
/// free descriptor: that jumps when the rest of the process has gaps in its own.
func openItems(in f: TransferFixture) -> Int {
    let folder = "/" + f.url("X").deletingLastPathComponent().lastPathComponent
    let numbers = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).compactMap { Int32($0) }
    return numbers.filter { number in
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(number, F_GETPATH, &buffer) == 0 else { return false }
        let path = String(cString: buffer)
        return path.hasSuffix(folder) || path.contains(folder + "/")
    }.count
}
