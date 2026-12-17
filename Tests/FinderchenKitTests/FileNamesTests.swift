import Foundation
import XCTest
@testable import FinderchenKit

final class FileNamesTests: XCTestCase {
    func testSplit() {
        XCTAssertTrue(FileNames.split("Bericht.pdf", isFolder: false) == ("Bericht", ".pdf"))
        XCTAssertTrue(FileNames.split(".profile", isFolder: false) == (".profile", ""))
        XCTAssertTrue(FileNames.split("v1.2 Notizen", isFolder: false) == ("v1.2 Notizen", ""))
        XCTAssertTrue(FileNames.split("Version 1.0", isFolder: true) == ("Version 1.0", ""))
        XCTAssertTrue(FileNames.split("Datei.", isFolder: false) == ("Datei.", ""))
        XCTAssertTrue(FileNames.split("a.tar.gz", isFolder: false) == ("a.tar", ".gz"))
    }

    func testCopyNames() {
        XCTAssertEqual(FileNames.copyName(of: "A.pdf", isFolder: false) { _ in false }, "A Kopie.pdf")
        XCTAssertEqual(FileNames.copyName(of: "A.pdf", isFolder: false) { $0 == "A Kopie.pdf" }, "A Kopie 2.pdf")
        XCTAssertEqual(FileNames.copyName(of: "A Kopie.pdf", isFolder: false) { $0 == "A Kopie.pdf" }, "A Kopie 2.pdf")
        XCTAssertEqual(FileNames.copyName(of: "A Kopie 2.pdf", isFolder: false) { _ in false }, "A Kopie.pdf")
        XCTAssertEqual(FileNames.copyName(of: "Version 1.0", isFolder: true) { _ in false }, "Version 1.0 Kopie")
    }

    func testNumberedNames() {
        XCTAssertEqual(FileNames.numberedName(of: "A.pdf", isFolder: false) { _ in false }, "A 2.pdf")
        XCTAssertEqual(FileNames.numberedName(of: "A 2.pdf", isFolder: false) { _ in false }, "A 3.pdf")
        XCTAssertEqual(FileNames.numberedName(of: "A.pdf", isFolder: false) { $0 == "A 2.pdf" }, "A 3.pdf")
        XCTAssertEqual(FileNames.numberedName(of: "Foto 2024.jpg", isFolder: false) { _ in false }, "Foto 2024 2.jpg")
        XCTAssertEqual(FileNames.numberedName(of: "Version 1.0", isFolder: true) { _ in false }, "Version 1.0 2")
    }

    func testLeadingZerosBelongToTheName() {
        XCTAssertEqual(FileNames.numberedName(of: "A 007", isFolder: true) { _ in false }, "A 007 2")
        XCTAssertEqual(FileNames.numberedName(of: "Foto 007.jpg", isFolder: false) { _ in false }, "Foto 007 2.jpg")
        XCTAssertEqual(FileNames.numberedName(of: "A 0", isFolder: true) { _ in false }, "A 0 2")
        XCTAssertEqual(FileNames.numberedName(of: "A 7", isFolder: true) { _ in false }, "A 8")
        XCTAssertEqual(FileNames.numberedName(of: "A 007 2", isFolder: true) { _ in false }, "A 007 3")
        XCTAssertEqual(FileNames.copyName(of: "A 007", isFolder: true) { _ in false }, "A 007 Kopie")
    }

    func testTypedNames() throws {
        XCTAssertEqual(try FileNames.typed("a/b"), "a:b")
        XCTAssertEqual(FileNames.shown("a:b"), "a/b")
        XCTAssertEqual(try FileNames.typed(" x "), " x ")
        XCTAssertThrowsError(try FileNames.typed("a:b")) { XCTAssertEqual($0 as? NameProblem, .colon) }
        XCTAssertThrowsError(try FileNames.typed("")) { XCTAssertEqual($0 as? NameProblem, .empty) }
        XCTAssertThrowsError(try FileNames.typed("   ")) { XCTAssertEqual($0 as? NameProblem, .empty) }
        XCTAssertThrowsError(try FileNames.typed(".")) { XCTAssertEqual($0 as? NameProblem, .reserved) }
        XCTAssertThrowsError(try FileNames.typed("..")) { XCTAssertEqual($0 as? NameProblem, .reserved) }
    }

    func testErrnoMapping() {
        let url = URL(fileURLWithPath: "/x")
        let table: [(Int32, FileFailure.Reason)] = [
            (EEXIST, .taken), (ENOTEMPTY, .taken), (ENOENT, .gone),
            (EACCES, .noPermission), (EPERM, .noPermission), (EROFS, .readOnlyVolume),
            (ENOSPC, .volumeFull), (EDQUOT, .volumeFull), (EFBIG, .tooLargeForVolume),
            (ENAMETOOLONG, .nameTooLong), (EINVAL, .invalidName), (EILSEQ, .invalidName),
            (EIO, .other(EIO)),
        ]
        for (code, reason) in table {
            XCTAssertEqual(FileFailure(url: url, errno: code), FileFailure(url: url, reason: reason), "errno \(code)")
        }
    }
}
