import Foundation
import XCTest
@testable import SyncCore

final class VaultCSVTests: XCTestCase {
    private let header = "url,username,password\n"

    func testChromeBOMQuotedMultilineAndBytePreservation() throws {
        let vault = Vault.inMemory()
        let text = "\u{FEFF}name,url,username,password,note\r\n" +
            "\"nested, name\",HTTPS://EXAMPLE.test:443/path,\"姓,名\",\"  a,\"\"b\"\"\r\nc\n d  \",\"note\r\nline\"\r\n" +
            "\r\nsecond,https://example.test,, password only ,"
        let data = Data(text.utf8)
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.total, 2)
        XCTAssertEqual(preview.added, 2)
        XCTAssertTrue(try vault.list().isEmpty)
        XCTAssertEqual(try vault.importCSV(data).rows.map(\.status), preview.rows.map(\.status))
        let items = try vault.list()
        XCTAssertEqual(items.map(\.username), ["", "姓,名"])
        let first = try XCTUnwrap(items.first)
        let last = try XCTUnwrap(items.last)
        XCTAssertEqual(try vault.password(for: first.id), " password only ")
        XCTAssertEqual(try vault.password(for: last.id), "  a,\"b\"\r\nc\n d  ")
        XCTAssertEqual(try vault.importCSV(data).duplicates, 2)
        XCTAssertEqual(try vault.list(), items)
    }

    func testZenQuotedReorderedColumnsAndUnsupportedRealms() throws {
        let vault = Vault.inMemory()
        let rows: [String] = [
            #""password","URL","username","httpRealm","formActionOrigin","guid","timeCreated","timeLastUsed","timePasswordChanged""#,
            #""abc","https://例子.测试:8443/path","a""b","","https://例子.测试:8443","{test}",1,2,3"#,
            #""no","https://realm.test","u","accounting","","{test2}",1,2,3"#,
            ""
        ]
        let data = Data(rows.joined(separator: "\r").utf8)
        let report = try vault.importCSV(data)
        XCTAssertEqual(report.total, 2)
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.invalid, 1)
        let item = try XCTUnwrap(vault.list().first)
        XCTAssertEqual(item.origin, "https://xn--fsqu00a.xn--0zwm56d:8443")
        XCTAssertEqual(item.username, "a\"b")
        XCTAssertEqual(try vault.password(for: item.id), "abc")
    }

    func testExistingAndInFileConflictsDoNotChooseAWinner() throws {
        let vault = Vault.inMemory()
        let old = try vault.add(origin: "https://example.test", username: "user", password: "original")
        let text = header +
            "https://example.test/path,user,original\n" +
            "https://EXAMPLE.test,user,changed\n" +
            "https://clash.test,other,p1\n" +
            "https://clash.test,other,p2\n" +
            "https://new.test,user,a\n" +
            "https://new.test/login,user,a\n" +
            "https://new.test:9443,user,other\n" +
            "ftp://example.test,user,p\n" +
            "https://broken.test,missing-column\n" +
            "https://empty.test,user,\n"
        let data = Data(text.utf8)
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.total, 10)
        XCTAssertEqual(preview.added, 2)
        XCTAssertEqual(preview.duplicates, 2)
        XCTAssertEqual(preview.conflicts, 3)
        XCTAssertEqual(preview.invalid, 3)
        XCTAssertEqual(preview.failed, 0)
        XCTAssertEqual(try vault.importCSV(data).rows.map(\.status), preview.rows.map(\.status))
        XCTAssertEqual(try vault.list().count, 3)
        XCTAssertEqual(try vault.list(origin: "https://clash.test").count, 0)
        XCTAssertEqual(try vault.password(for: old.id), "original")
    }

    func testPasswordEqualityIsByteExactAndPreviewRevalidatesAtCommit() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://example.test,user,e\u{0301}\n").utf8)
        XCTAssertEqual(try vault.previewCSV(data).added, 1)
        let existing = try vault.add(origin: "https://example.test", username: "user", password: "\u{00E9}")
        let result = try vault.importCSV(data)
        XCTAssertEqual(result.conflicts, 1)
        XCTAssertEqual(result.duplicates, 0)
        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(Array(try vault.password(for: existing.id).utf8), [0xC3, 0xA9])
    }

    func testMalformedOrOversizedInputFailsBeforeMutation() throws {
        let vault = Vault.inMemory()
        let valid = header + "https://first.test,a,b\n"
        let malformed = [
            "", "username,password\nu,p\n", "url,URL,username,password\n",
            valid + "https://second.test,user,\"unclosed",
            valid + "https://second.test,user,\"closed\"junk",
            valid + "https://second.test,user,bare\"quote",
            valid + "https://second.test,user,p\0w",
            valid + String(repeating: ",", count: 128)
        ]
        for input in malformed {
            XCTAssertThrowsError(try vault.importCSV(Data(input.utf8)))
            XCTAssertEqual(try vault.list(), [])
        }
        XCTAssertThrowsError(try vault.importCSV(Data(valid.utf8) + Data([0xff, 0x0d]))) {
            XCTAssertEqual($0 as? VaultError, .invalidUTF8)
        }
        XCTAssertThrowsError(try vault.importCSV(Data(repeating: 65, count: Vault.maxCSVBytes + 1))) {
            XCTAssertEqual($0 as? VaultError, .tooLarge)
        }
        XCTAssertEqual(try vault.list(), [])
    }

    func testRowLimitAndEmptyRows() throws {
        let vault = Vault.inMemory()
        XCTAssertEqual(try vault.importCSV(Data((header + "\r\n\n\r").utf8)), VaultImportReport())
        let tooMany = Data((header + String(repeating: ",,\n", count: 50_001)).utf8)
        XCTAssertThrowsError(try vault.previewCSV(tooMany)) {
            XCTAssertEqual($0 as? VaultError, .tooLarge)
        }
    }
}
