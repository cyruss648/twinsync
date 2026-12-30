import Foundation
import XCTest
@testable import SyncCore

final class VaultTests: XCTestCase {
    func testExactHTTPSOrigins() throws {
        let pairs = [
            ("HTTPS://EXAMPLE.test:443/login?tracking=1#form", "https://example.test"),
            ("https://example.test.:8443/path", "https://example.test.:8443"),
            ("https://example.test:0008443/", "https://example.test:8443"),
            ("https://例子.测试/登录", "https://xn--fsqu00a.xn--0zwm56d"),
            ("https://localhost/path", "https://localhost"),
            ("https://127.0.0.1:9443/auth", "https://127.0.0.1:9443"),
            ("https://[2001:0db8::1]:9443/a", "https://[2001:db8::1]:9443"),
            ("https://[::1]/a", "https://[::1]")
        ]
        for (input, expected) in pairs {
            XCTAssertEqual(try Vault.normalizedOrigin(for: input), expected, input)
            XCTAssertEqual(try Vault.normalizedOrigin(for: expected), expected)
        }
    }

    func testRefusesInvalidAndAmbiguousAuthorities() throws {
        let inputs = [
            "", "example.test", "ftp://example.test", "javascript:alert(0)", "file:///tmp/a",
            "https://", "https:///evil.test", "https://@example.test", "https://u:p@example.test",
            "https://evil.test\\@example.test", "https://example.test%2eevil.test",
            "https://example.test\n/next", "https://example.test:", "https://example.test:0",
            "https://example.test:65536", "https://example.test:9999999999999999999999999/a",
            "https://bad..example.test", "https://-bad.test", "https://example.test :443",
            "https://127.1", "https://0177.0.0.1", "https://0x7f000001", "https://[::1%25en0]/"
        ]
        for input in inputs {
            XCTAssertThrowsError(try Vault.normalizedOrigin(for: input), input) {
                XCTAssertEqual($0 as? VaultError, .invalidOrigin)
            }
        }
    }

    func testExactFilteringAndMultipleAccounts() throws {
        let vault = Vault.inMemory()
        let url = "https://example.test/login"
        for username in ["alpha", "Alpha", "", "alpha ", "甲,乙"] {
            try vault.add(origin: url, username: username, password: "synthetic")
        }
        for site in ["https://example.test:8443", "https://example.test.", "https://sub.example.test", "https://example.test.evil.test"] {
            try vault.add(origin: site, username: "alpha", password: "other")
            XCTAssertEqual(try vault.list(origin: site).count, 1)
        }
        XCTAssertEqual(try vault.list().count, 9)
        XCTAssertEqual(try vault.list(origin: "HTTPS://EXAMPLE.TEST:443?q=1").map(\.username),
                       ["", "Alpha", "alpha", "alpha ", "甲,乙"])
        XCTAssertEqual(try vault.list(origin: "https://unrelated.test"), [])
        XCTAssertTrue(try vault.list(origin: "http://example.test").isEmpty)
        XCTAssertThrowsError(try vault.add(origin: "https://EXAMPLE.test:443/other", username: "alpha", password: "overwrite")) {
            XCTAssertEqual($0 as? VaultError, .duplicate)
        }
        let item = try XCTUnwrap(vault.list(origin: url).first { $0.username == "alpha" })
        XCTAssertEqual(try vault.password(for: item.id), "synthetic")
    }

    func testHTTPIsManualOnlyAndNeverUpgradedToHTTPS() throws {
        let vault = Vault.inMemory()
        let http = try vault.add(origin: "HTTP://INTRANET.test:80/path", username: "user", password: "local")
        let https = try vault.add(origin: "https://intranet.test:443/path", username: "user", password: "secure")
        XCTAssertEqual(http.origin, "http://intranet.test")
        XCTAssertEqual(https.origin, "https://intranet.test")
        XCTAssertNotEqual(http.sourceKey, https.sourceKey)
        XCTAssertEqual(try vault.list(origin: "http://intranet.test"), [http])
        XCTAssertEqual(try vault.list(origin: "https://intranet.test"), [https])
        XCTAssertEqual(try Vault.normalizedOrigin(for: "http://intranet.test:443/path"), "http://intranet.test:443")
        XCTAssertEqual(try Vault.normalizedOrigin(for: "https://intranet.test:80/path"), "https://intranet.test:80")
        XCTAssertThrowsError(try Vault.normalizedSecureOrigin(for: "http://intranet.test:443")) {
            XCTAssertEqual($0 as? VaultError, .insecureOrigin)
        }
        XCTAssertEqual(try Vault.normalizedSecureOrigin(for: "HTTPS://INTRANET.TEST:443/login"), https.origin)
    }

    func testEditDeleteAndRecreateInvalidateOldSelections() throws {
        let vault = Vault.inMemory()
        let first = try vault.add(origin: "https://one.test", username: "a", password: "one")
        let second = try vault.update(id: first.id, origin: first.origin, username: first.username, password: "two")
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertThrowsError(try vault.password(for: first.id))
        XCTAssertThrowsError(try vault.delete(id: first.id))
        XCTAssertEqual(try vault.password(for: second.id), "two")
        let third = try vault.update(id: second.id, origin: "https://two.test:8443/login", username: "b", password: "three")
        XCTAssertEqual(try vault.list(origin: first.origin), [])
        XCTAssertEqual(try vault.list(origin: third.origin), [third])
        try vault.delete(id: third.id)
        XCTAssertEqual(try vault.list(), [])
        let fourth = try vault.add(origin: third.origin, username: third.username, password: "four")
        XCTAssertNotEqual(third.id, fourth.id)
        XCTAssertThrowsError(try vault.delete(id: third.id))
        XCTAssertThrowsError(try vault.delete(id: ""))
        XCTAssertThrowsError(try vault.password(for: "arbitrary"))
        XCTAssertThrowsError(try vault.update(id: third.id, origin: third.origin, username: "b", password: "stale"))
        XCTAssertEqual(try vault.password(for: fourth.id), "four")
    }

    func testRenameCollisionLeavesBothRecordsIntact() throws {
        let vault = Vault.inMemory()
        let a = try vault.add(origin: "https://example.test", username: "a", password: "first")
        let b = try vault.add(origin: "https://example.test", username: "b", password: "second")
        XCTAssertThrowsError(try vault.update(id: a.id, origin: b.origin, username: b.username, password: "changed")) {
            XCTAssertEqual($0 as? VaultError, .duplicate)
        }
        XCTAssertEqual(try vault.password(for: a.id), "first")
        XCTAssertEqual(try vault.password(for: b.id), "second")
    }

    func testInvalidValuesAndErrorsNeverEchoData() throws {
        let vault = Vault.inMemory()
        for password in ["", "synthetic\u{0}hidden", String(repeating: "a", count: 16_385)] {
            XCTAssertThrowsError(try vault.add(origin: "https://example.test", username: "private", password: password)) {
                XCTAssertEqual($0 as? VaultError, .invalidPassword)
                XCTAssertFalse($0.localizedDescription.contains("synthetic"))
                XCTAssertFalse($0.localizedDescription.contains("private"))
            }
        }
        for user in ["user\nname", String(repeating: "a", count: 4097)] {
            XCTAssertThrowsError(try vault.add(origin: "https://example.test", username: user, password: "secret")) {
                XCTAssertEqual($0 as? VaultError, .invalidUsername)
            }
        }
        XCTAssertEqual(try vault.list(), [])
    }

    func testSystemPasswordGenerator() throws {
        for length in [12, 24, 32, 128] {
            for _ in 0..<10 {
                let value = try Vault.generatePassword(length: length)
                XCTAssertEqual(value.utf8.count, length)
                XCTAssertTrue(value.contains(where: \.isUppercase))
                XCTAssertTrue(value.contains(where: \.isLowercase))
                XCTAssertTrue(value.contains(where: \.isNumber))
                XCTAssertTrue(value.contains(where: { "!#$%+-=?".contains($0) }))
            }
        }
        XCTAssertEqual(try Vault.generatePassword().count, 24)
        for length in [-1, 0, 11, 129, Int.max] {
            XCTAssertThrowsError(try Vault.generatePassword(length: length))
        }
    }

    func testConcurrentDuplicateAddsHaveOneWinner() throws {
        let vault = Vault.inMemory()
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            _ = try? vault.add(origin: "https://example.test", username: "a", password: "fake-\(i)")
        }
        XCTAssertEqual(try vault.list().count, 1)
    }
}
