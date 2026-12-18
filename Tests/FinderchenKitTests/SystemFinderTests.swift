import CoreServices
import XCTest

@testable import FinderchenKit

/// The request to the Finder is only built and read here; nothing is sent. `ReachGuard` fails any test that reaches
/// the real send.
final class SystemFinderTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ReachGuard.install()
    }

    private func code(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// A name with a quote or a line break must not be able to change the request: the event carries file URLs,
    /// never script source with names put into a string.
    func testTheRequestHoldsExactlyTheGivenFileURLs() throws {
        let names = [
            "Quote\" & delete every file.app", "line\nbreak", "Ärger über Öl.app", "e\u{301}cole", "'; do shell script \"x\" --",
            "back\\slash",
        ]
        let urls = names.map { URL(fileURLWithPath: "/nowhere/Programme").appendingPathComponent($0, isDirectory: true) }
        let event = SystemFinder.event(for: urls)

        XCTAssertEqual(event.descriptorType, code("aevt"))
        XCTAssertEqual(event.eventClass, code("core"))
        XCTAssertEqual(event.eventID, code("delo"))
        let target = try XCTUnwrap(event.attributeDescriptor(forKeyword: AEKeyword(keyAddressAttr)))
        XCTAssertEqual(target.descriptorType, code("bund"))
        XCTAssertEqual(String(data: target.data, encoding: .utf8), "com.apple.finder")

        let list = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(list.descriptorType, code("list"))
        XCTAssertEqual(list.numberOfItems, urls.count)
        for (index, url) in urls.enumerated() {
            let item = try XCTUnwrap(list.atIndex(index + 1))
            XCTAssertEqual(item.descriptorType, code("furl"), "a file URL, not text")
            XCTAssertEqual(item.fileURLValue?.path, url.path)
            XCTAssertEqual(item.fileURLValue.map { Array($0.path.utf8) }, Array(url.path.utf8), "the bytes of the name as given")
        }
    }

    /// The request names exactly the checked path: no trailing slash (which would follow a link to a folder), nothing
    /// resolved, whatever kind the item has.
    func testTheRequestURLOfACheckedPathIsThatPathAndNothingElse() throws {
        let temp = try TempFolder()
        try temp.file("Datei.txt")
        try temp.folder("Ordner")
        try temp.folder("Paket.app/Contents")
        try temp.folder("Ziel")
        try temp.file("Ziel/inner")
        XCTAssertEqual(symlink(temp.url.appendingPathComponent("Datei.txt").path, temp.url.appendingPathComponent("Link zur Datei").path), 0)
        XCTAssertEqual(symlink(temp.url.appendingPathComponent("Ziel").path, temp.url.appendingPathComponent("Link zum Ordner").path), 0)
        try temp.file("Schräg\u{2215}strich\u{FF0F}")
        try temp.file("Ärger e\u{301}cole")
        let names = ["Datei.txt", "Ordner", "Paket.app", "Link zur Datei", "Link zum Ordner", "Schräg\u{2215}strich\u{FF0F}", "Ärger e\u{301}cole"]
        let paths = names.map { temp.url.path + "/" + $0 }
        let event = SystemFinder.event(for: paths.map(SystemFinder.requestURL(forChecked:)))
        let list = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(list.numberOfItems, paths.count)
        for (index, path) in paths.enumerated() {
            let item = try XCTUnwrap(list.atIndex(index + 1))
            XCTAssertEqual(item.descriptorType, code("furl"))
            let text = try XCTUnwrap(String(data: item.data, encoding: .utf8))
            XCTAssertFalse(text.hasSuffix("/"), "no trailing slash for \(names[index])")
            let url = try XCTUnwrap(item.fileURLValue)
            XCTAssertEqual(Array(url.path.utf8), Array(path.utf8), "the checked path itself, not resolved")
            XCTAssertFalse(url.hasDirectoryPath)
        }
    }

    func testRepliesAreToldApartByTheirCode() {
        func thrown(_ code: Int, waited: TimeInterval = SystemFinder.timeLimit) -> FinderReply {
            SystemFinder.reply(from: NSError(domain: NSOSStatusErrorDomain, code: code), waited: waited)
        }
        XCTAssertEqual(thrown(-128), .cancelled)
        XCTAssertEqual(thrown(-1743), .notAllowed)
        XCTAssertEqual(thrown(-1744), .notAllowed)
        XCTAssertEqual(thrown(-1712), .timedOut)
        XCTAssertEqual(thrown(-1712, waited: SystemFinder.timeLimit + 0.5), .timedOut)
        // Before our limit ran out the time-out is not ours: said with its code, never as "not within 5 minutes".
        XCTAssertEqual(thrown(-1712, waited: 3), .failed(code: -1712, text: nil))
        XCTAssertEqual(thrown(-1712, waited: SystemFinder.timeLimit - 30), .failed(code: -1712, text: nil))
        XCTAssertEqual(thrown(-600), .notRunning)
        XCTAssertEqual(thrown(-10000), .failed(code: -10000, text: nil))
    }

    func testAReplyWithAnErrorSaysItAndKeepsTheFindersText() {
        func answer(_ number: Int32?, _ text: String?) -> NSAppleEventDescriptor {
            let reply = NSAppleEventDescriptor.appleEvent(
                withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEAnswer), targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            if let number { reply.setParam(NSAppleEventDescriptor(int32: number), forKeyword: AEKeyword(keyErrorNumber)) }
            if let text { reply.setParam(NSAppleEventDescriptor(string: text), forKeyword: AEKeyword(keyErrorString)) }
            return reply
        }
        XCTAssertEqual(SystemFinder.reply(from: answer(nil, nil)), .done)
        XCTAssertEqual(SystemFinder.reply(from: answer(0, nil)), .done)
        XCTAssertEqual(SystemFinder.reply(from: answer(-128, nil)), .cancelled)
        XCTAssertEqual(SystemFinder.reply(from: answer(-1743, nil)), .notAllowed)
        // A time-out inside the Finder's reply is the Finder's own, whenever it comes.
        XCTAssertEqual(SystemFinder.reply(from: answer(-1712, nil)), .failed(code: -1712, text: nil))
        XCTAssertEqual(SystemFinder.reply(from: answer(-1712, "Zeitüberschreitung")), .failed(code: -1712, text: "Zeitüberschreitung"))
        XCTAssertEqual(SystemFinder.reply(from: answer(-10000, "Das Objekt ist geschützt.")), .failed(code: -10000, text: "Das Objekt ist geschützt."))
        XCTAssertEqual(SystemFinder.reply(from: answer(-10000, "  ")), .failed(code: -10000, text: nil))
    }

    /// The person at the system's prompt gets minutes, not the two of the default.
    func testTheTimeLimitIsLongEnoughForAPersonAtThePrompt() {
        XCTAssertEqual(SystemFinder.timeLimit, 300, "five minutes, as the message says")
    }

    func testUnderTestsTheRealFinderIsNeverAskedAndTheGuardSeesIt() {
        XCTAssertTrue(SystemFinder.isUnderTests)
        let before = SystemFinder.reachedUnderTests
        let reply = SystemFinder().trash([URL(fileURLWithPath: "/nowhere/x")])
        XCTAssertEqual(reply, .failed(code: 0, text: nil))
        XCTAssertEqual(SystemFinder.reachedUnderTests, before + 1)
        // The guard reports this test after its end: that report is the point of this test.
        XCTExpectFailure("the guard reports the reach of the real Finder")
    }
}
