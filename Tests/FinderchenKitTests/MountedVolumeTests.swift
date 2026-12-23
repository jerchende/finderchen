import XCTest

@testable import FinderchenKit

/// Deleting a folder for good while a real volume is mounted in it: the volume keeps everything.
final class MountedVolumeTests: XCTestCase {
    /// "X" with a file of its own and an image of the test mounted in it.
    private func withVolume(_ body: (TransferFixture, OwnImage) throws -> Void) throws {
        try requireDiskTests()
        let f = try TransferFixture()
        try f.write("x", "X/a.txt")
        let image = try OwnImage(at: f.temp.folder("X/Sub/volume"))
        // The folder it is mounted in goes with `f`, so only after the image.
        defer { withExtendedLifetime(f) { image.cleanup() } }
        try f.write("precious", "X/Sub/volume/Deep/b.txt")
        try body(f, image)
    }

    func testReplacingWithoutATrashDeletesNothingAndGoesOnAfterTheEject() throws {
        try requireDiskTests()
        let f = try TransferFixture()
        f.trasher = FakeTrasher.unavailable
        try f.write("new", "src/X/new.txt")
        try f.write("old", "dst/X/a.txt")
        let image = try OwnImage(at: f.temp.folder("dst/X/volume"))
        // The folder it is mounted in goes with `f`, so only after the image.
        defer { withExtendedLifetime(f) { image.cleanup() } }
        try f.write("precious", "dst/X/volume/b.txt")
        let refusing = ScriptedDecider([(.replace, false)], allowsDeletion: true, onFailure: { _ in .skip })

        _ = try f.run(.copy, ["src/X"], to: "dst", decider: refusing)

        XCTAssertEqual(refusing.failures.map(\.reason), [.mountedVolume])
        XCTAssertEqual(refusing.failures.first?.url.lastPathComponent, "volume")
        XCTAssertEqual(f.text("dst/X/a.txt"), "old", "nothing is deleted or moved")
        XCTAssertEqual(f.text("dst/X/volume/b.txt"), "precious")
        XCTAssertFalse(f.exists("dst/X 2"))
        XCTAssertFalse(f.exists("dst/X/new.txt"))

        image.cleanup()
        XCTAssertFalse(image.isAttached)
        let agreeing = ScriptedDecider([(.replace, false)], allowsDeletion: true)
        _ = try f.run(.copy, ["src/X"], to: "dst", decider: agreeing)

        XCTAssertEqual(agreeing.failures, [])
        XCTAssertEqual(f.text("dst/X/new.txt"), "new")
        XCTAssertFalse(f.exists("dst/X/a.txt"))
        XCTAssertFalse(f.exists("dst/X 2"))
    }

    func testAMountedVolumeIsAnObstacle() throws {
        try withVolume { f, _ in
            let obstacle = try XCTUnwrap(FileChecks.deletionObstacle(in: f.url("X").path))
            XCTAssertEqual(obstacle.reason, .mountedVolume)
            XCTAssertEqual(obstacle.url.lastPathComponent, "volume")
            XCTAssertEqual(FileChecks.deletionObstacle(in: f.url("X/Sub/volume").path)?.reason, .mountedVolume)
            XCTAssertNil(FileChecks.deletionObstacle(in: f.url("X/Sub/volume/Deep").path), "on the volume itself it may be deleted")
        }
    }

    /// Mounted only after the check: the removal itself keeps off it.
    func testTheRemovalKeepsOffAMountedVolume() throws {
        for relative in ["X", "X/Sub/volume"] {
            try withVolume { f, _ in
                let identity = try XCTUnwrap(Identity(path: f.url(relative).path))
                XCTAssertFalse(FileChecks.removeAgreed(f.url(relative).path, identity: identity))
                XCTAssertEqual(f.text("X/Sub/volume/Deep/b.txt"), "precious", relative)
            }
        }
    }
}
