import Foundation
import XCTest
@testable import SyncCore

final class VaultExportTests: XCTestCase {
    func testSixBrowserHeadersAndRoundTripWithoutAlteringSecrets() throws {
        let vault = Vault.inMemory()
        let secret = "= +\",🧪\r\npart two  "
        try vault.add(origin: "https://example.test:8443/login?nonce=omitted", username: "名,字", password: secret)
        try vault.add(origin: "http://intranet.test:80", username: "", password: " +abc")
        for browser in VaultBrowser.allCases {
            let data = try vault.exportCSV(for: browser, ids: nil)
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            switch browser {
            case .chrome, .edge, .brave:
                XCTAssertTrue(text.hasPrefix("name,url,username,password,note\r\n"))
                XCTAssertTrue(text.contains(#""intranet.test","http://intranet.test",""," +abc","""#))
            case .zen, .firefox:
                XCTAssertTrue(text.hasPrefix("url,username,password\r\n"))
                XCTAssertFalse(text.contains("timePasswordChanged"))
            case .safari:
                XCTAssertTrue(text.hasPrefix("Title,URL,Username,Password,Notes,OTPAuth\r\n"))
                XCTAssertTrue(text.contains(#""intranet.test","http://intranet.test",""," +abc","","""#))
            }
            XCTAssertTrue(text.hasSuffix("\r\n"))
            XCTAssertFalse(text.contains("nonce"))
            let target = Vault.inMemory()
            let report = try target.importCSV(data)
            XCTAssertEqual(report.added, 2)
            XCTAssertEqual(report.invalid, 0)
            let secure = try XCTUnwrap(target.list(origin: "https://example.test:8443").first)
            let local = try XCTUnwrap(target.list(origin: "http://intranet.test").first)
            XCTAssertEqual(secure.username, "名,字")
            XCTAssertEqual(Array(try target.password(for: secure.id).utf8), Array(secret.utf8))
            XCTAssertEqual(try target.password(for: local.id), " +abc")
        }
    }

    func testSelectedExportFailsClosedOnStaleOrEmptyIDs() throws {
        let vault = Vault.inMemory()
        XCTAssertThrowsError(try vault.exportCSV(for: .zen, ids: nil))
        let a = try vault.add(origin: "https://one.test", username: "a", password: "only-first")
        let b = try vault.add(origin: "https://two.test", username: "b", password: "only-second")
        let selected = try vault.exportCSV(for: .zen, ids: [a.id])
        XCTAssertEqual(String(decoding: selected, as: UTF8.self),
                       "url,username,password\r\n\"https://one.test\",\"a\",\"only-first\"\r\n")
        XCTAssertThrowsError(try vault.exportCSV(for: .zen, ids: [])) {
            XCTAssertEqual($0 as? VaultError, .emptySelection)
        }
        try vault.delete(id: a.id)
        XCTAssertThrowsError(try vault.exportCSV(for: .zen, ids: [a.id, b.id])) {
            XCTAssertEqual($0 as? VaultError, .notFound)
        }
    }

    func testSafariImportDoesNotRetainNotesOrSecondFactors() throws {
        let vault = Vault.inMemory()
        let input = "Title,URL,Username,Password,Notes,OTPAuth\r\n" +
            "App,https://site.test/login,member,synthetic,discard-this,otpauth://dummy"
        XCTAssertEqual(try vault.importCSV(Data(input.utf8)).added, 1)
        let result = String(decoding: try vault.exportCSV(for: .safari, ids: nil), as: UTF8.self)
        XCTAssertFalse(result.contains("discard-this"))
        XCTAssertFalse(result.contains("otpauth://"))
        XCTAssertFalse(result.contains("/login"))
    }

    func testChromiumBatchSplitsAtThreeThousandRows() throws {
        let vault = Vault.inMemory()
        for i in 0..<3001 {
            try vault.add(origin: "https://example.test", username: "u\(i)", password: "synthetic")
        }
        XCTAssertThrowsError(try vault.exportCSV(for: .chrome, ids: nil)) {
            XCTAssertEqual($0 as? VaultError, .exportNeedsBatches)
        }
        let parts = try vault.exportCSVBatches(for: .chrome, ids: nil)
        let target = Vault.inMemory()
        XCTAssertEqual(try parts.map { try target.importCSV($0).added }, [3000, 1])
        XCTAssertEqual(try target.list().count, 3001)
    }

    func testChromiumByteLimitSplitsWithoutTruncation() throws {
        let vault = Vault.inMemory()
        // Doubling quotes means this reaches the byte limit well before the row limit.
        let secret = String(repeating: "\"", count: 1000)
        for i in 0..<510 {
            try vault.add(origin: "https://example.test", username: "u\(i)", password: secret)
        }
        XCTAssertThrowsError(try vault.exportCSV(for: .edge, ids: nil)) {
            XCTAssertEqual($0 as? VaultError, .exportNeedsBatches)
        }
        let parts = try vault.exportCSVBatches(for: .brave, ids: nil)
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 1_024_000 })
        let target = Vault.inMemory()
        for part in parts { _ = try target.importCSV(part) }
        let records = try target.list()
        XCTAssertEqual(records.count, 510)
        let sample = try XCTUnwrap(records.last)
        XCTAssertEqual(try target.password(for: sample.id), secret)
    }

    func testLongChromiumFieldsFailWithoutTruncation() throws {
        let vault = Vault.inMemory()
        let longPassword = String(repeating: "é", count: 501)
        let a = try vault.add(origin: "https://example.test", username: "u", password: longPassword)
        let b = try vault.add(origin: a.origin, username: String(repeating: "x", count: 1001), password: "p")
        for item in [a, b] {
            XCTAssertThrowsError(try vault.exportCSV(for: .chrome, ids: [item.id])) {
                XCTAssertEqual($0 as? VaultError, .incompatibleField)
            }
        }
        let data = try vault.exportCSV(for: .firefox, ids: [a.id])
        let other = Vault.inMemory()
        _ = try other.importCSV(data)
        let current = try XCTUnwrap(other.list().first)
        XCTAssertEqual(try other.password(for: current.id), longPassword)
    }
}
