import AppKit
import XCTest

@testable import FinderchenKit

/// What opening would start. The system is only asked, nothing is ever opened. Which terminal runs a script depends on
/// the machine, so no test names one.
final class LaunchCheckTests: XCTestCase {
    private var temp: TempFolder!

    override func setUpWithError() throws { temp = try TempFolder() }

    private func url(_ name: String) -> URL { temp.url.appendingPathComponent(name) }

    @discardableResult
    private func file(_ name: String, mode: mode_t = 0o644, _ text: String = "#!/bin/sh\n") throws -> URL {
        try Data(text.utf8).write(to: url(name))
        XCTAssertEqual(chmod(url(name).path, mode), 0)
        return url(name)
    }

    private func link(_ name: String, to target: String) -> URL {
        XCTAssertEqual(symlink(target, url(name).path), 0)
        return url(name)
    }

    private func alias(_ name: String, to target: URL) throws -> URL {
        let data = try target.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(data, to: url(name))
        return url(name)
    }

    private func app(_ name: String) throws -> URL {
        let contents = url(name).appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "net.erchen.finderchen.test.nothing"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return URL(fileURLWithPath: url(name).path, isDirectory: true)
    }

    private func runs(_ url: URL, line: UInt = #line) {
        guard case .runs = LaunchCheck.disguise(of: url) else { return XCTFail(url.lastPathComponent, line: line) }
    }

    func testLinksToCodeAreDisguised() throws {
        try file("run.command", mode: 0o755)
        try file("script", mode: 0o755)
        _ = try app("X.app")

        XCTAssertEqual(LaunchCheck.disguise(of: link("Bericht.pdf", to: "run.command")), .leads(to: "run.command"))
        XCTAssertEqual(LaunchCheck.disguise(of: link("Rechnung", to: "script")), .leads(to: "script"))
        XCTAssertEqual(LaunchCheck.disguise(of: link("Brief.pdf", to: "X.app")), .leads(to: "X.app"))
        XCTAssertEqual(LaunchCheck.disguise(of: link("Kette.pdf", to: "Bericht.pdf")), .leads(to: "run.command"))
    }

    func testAliasesOfCodeAreDisguised() throws {
        let script = try file("run.command", mode: 0o755)

        XCTAssertEqual(LaunchCheck.disguise(of: try alias("Rechnung.pdf", to: script)), .leads(to: "run.command"))
        XCTAssertEqual(LaunchCheck.disguise(of: try alias("Rechnung", to: try app("X.app"))), .leads(to: "X.app"))
        XCTAssertEqual(LaunchCheck.disguise(of: link("Umweg.pdf", to: "Rechnung.pdf")), .leads(to: "run.command"))
    }

    func testAnAliasThatDoesNotResolveIsSaid() throws {
        let gone = try alias("Rechnung.pdf", to: try file("weg.txt"))
        try FileManager.default.removeItem(at: url("weg.txt"))

        XCTAssertEqual(LaunchCheck.disguise(of: gone), .leadsNowhereKnown)
    }

    func testExecutableFilesThatLookLikeDocuments() throws {
        runs(try file("Rechnung Dezember", mode: 0o755))
        runs(try file("Rechnung.pdf ", mode: 0o755))
    }

    func testNamesThatHideTheirExtension() throws {
        runs(try file("Rechnung.pdf\n.command", mode: 0o755))
        runs(try file("Rechnung\u{202E}fdp.command", mode: 0o755))
        runs(try file("Rechnung.pdf\(String(repeating: " ", count: 40)).command", mode: 0o755))
        runs(try app("Rechnung.pdf\n.app"))
    }

    func testWhatShowsItselfAsCodeIsNot() throws {
        for item in [
            try file("run.command", mode: 0o755), try file("run.sh", mode: 0o755), try app("X.app"),
            link("start.command", to: "run.command"), link("Y.app", to: "X.app"),
        ] {
            XCTAssertNil(LaunchCheck.disguise(of: item), item.lastPathComponent)
        }
    }

    func testDocumentsAreNot() throws {
        try file("a.txt")
        for item in [
            url("a.txt"), try file("b.txt", mode: 0o755), try file("README", mode: 0o755), try file("LIESMICH"),
            try file("Rechnung.pdf", mode: 0o755), try file("\u{05D7}\u{05E9}\u{05D1}\u{05D5}\u{05DF}.txt"),
            link("c.txt", to: "a.txt"), try alias("d.txt", to: url("a.txt")), link("hängt.txt", to: "nirgends"),
            link("Ort", to: "."), url("gibt es nicht"),
        ] {
            XCTAssertNil(LaunchCheck.disguise(of: item), item.lastPathComponent)
        }
    }

    func testTerminalsAreKnownByWhatTheyDeclare() {
        XCTAssertTrue(LaunchCheck.isShell(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")))
        XCTAssertFalse(LaunchCheck.isShell(URL(fileURLWithPath: "/System/Applications/TextEdit.app")))
        XCTAssertFalse(LaunchCheck.isShell(url("gibt es nicht.app")))
    }
}
