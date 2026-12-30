import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
@testable import SyncCore

final class BrowserBackupTests: XCTestCase {
    private var root: URL!
    private var store: BrowserBackupStore!
    private var folder: URL { root.appendingPathComponent("BrowserBackups", isDirectory: true) }
    private let key = SymmetricKey(size: .bits256)
    private let html = Data("""
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p>
            <DT><H3>Private-Folder-537</H3>
            <DL><p>
                <DT><A HREF="https://private.example/demo">Synthetic bookmark</A>
                <DT><A HREF="file:///example/document">Unsupported item</A>
            </DL><p>
        </DL><p>
        """.utf8)
    private let csv = Data(("\u{feff}name,url,username,password,note,httpRealm\r\n"
        + "Account,https://private.example/,fake-user,\"fake,pass\"\"word\",\"private-note\r\nnext line\",\r\n"
        + "Unsupported,https://private.example/,realm-user,realm-secret,extra,realm\r\n"
        + "Closed,ftp://private.example/,legacy-user,legacy-secret,remark,\r\n").utf8)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        store = BrowserBackupStore(directory: root, testKey: key)
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    private func make(_ purpose: BrowserBackupPurpose = .bookmarks, target: VaultBrowser = .chrome) throws -> BrowserBackup {
        try store.create(target: target, profile: "  工作配置一  ", purpose: purpose,
                         bookmarks: .file(html), passwords: .file(csv))
    }

    private func path(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".tsbackup") }

    private func mode(_ url: URL) throws -> Int {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(info[.posixPermissions] as? NSNumber).intValue
    }

    func testValidateIsPureAndArchivePreservesRawUnsupportedRecordsAndNotes() throws {
        XCTAssertEqual(try store.list(), [])
        let counts = try BrowserBackupStore.validate(bookmarks: .file(html), passwords: .file(csv))
        XCTAssertEqual(counts.bookmarkCount, 1)
        XCTAssertEqual(counts.folderCount, 1)
        XCTAssertEqual(counts.skippedBookmarks, 1)
        XCTAssertEqual(counts.passwordCount, 3)
        XCTAssertEqual(counts.invalidPasswords, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let record = try make(.direct, target: .zen)
        XCTAssertEqual(record.bookmarkCount, counts.bookmarkCount)
        XCTAssertEqual(record.folderCount, counts.folderCount)
        XCTAssertEqual(record.skippedBookmarks, counts.skippedBookmarks)
        XCTAssertEqual(record.passwordCount, counts.passwordCount)
        XCTAssertEqual(record.invalidPasswords, counts.invalidPasswords)
        XCTAssertEqual(record.profile, "工作配置一")
        XCTAssertEqual(record.purpose, .direct)
        XCTAssertEqual(record.target, .zen)
        XCTAssertFalse(record.passwordsEmpty)
        XCTAssertFalse(record.bookmarksEmpty)
        let reopened = BrowserBackupStore(directory: root, testKey: key)
        XCTAssertEqual(try reopened.list(), [record])
        let contents = try reopened.read(record.id)
        XCTAssertEqual(contents.metadata, record)
        XCTAssertEqual(contents.bookmarks, html)
        XCTAssertEqual(contents.passwords, csv)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try mode(path(record.id)), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [path(record.id).lastPathComponent])
        let raw = try Data(contentsOf: path(record.id))
        let index = try JSONEncoder().encode(record)
        for text in ["Private-Folder-537", "private.example", "fake-user", "fake,pass", "private-note", "realm-secret"] {
            XCTAssertNil(raw.range(of: Data(text.utf8)))
            XCTAssertNil(index.range(of: Data(text.utf8)))
        }
        XCTAssertNil(raw.range(of: Data("工作配置一".utf8)))
    }

    func testHeaderOnlyFilesAreDifferentFromExplicitDeclarations() throws {
        let emptyHTML = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<DL><p></DL><p>".utf8)
        for target in VaultBrowser.allCases {
            let header = Data((target.csvHeader + "\r\n").utf8)
            let record = try store.create(target: target, purpose: .passwords,
                                          bookmarks: .file(emptyHTML), passwords: .file(header))
            XCTAssertNil(record.profile)
            XCTAssertFalse(record.passwordsEmpty)
            XCTAssertFalse(record.bookmarksEmpty)
            XCTAssertEqual(record.passwordCount, 0)
            XCTAssertEqual(record.bookmarkCount, 0)
            XCTAssertEqual(try store.read(record.id).passwords, header)
            XCTAssertEqual(try store.read(record.id).bookmarks, emptyHTML)
        }
        for combination: (BrowserBackupInput, BrowserBackupInput, Data?, Data?) in [
            (.file(html), .confirmedEmpty, html, nil),
            (.confirmedEmpty, .file(csv), nil, csv),
            (.confirmedEmpty, .confirmedEmpty, nil, nil)
        ] {
            let row = try store.create(target: .zen, profile: " ", purpose: .restore,
                                       bookmarks: combination.0, passwords: combination.1)
            XCTAssertEqual(row.passwordsEmpty, combination.3 == nil)
            XCTAssertEqual(row.bookmarksEmpty, combination.2 == nil)
            XCTAssertNil(row.profile)
            let restored = try store.read(row.id)
            XCTAssertEqual(restored.bookmarks, combination.2)
            XCTAssertEqual(restored.passwords, combination.3)
        }
    }

    func testMultiChunkArchiveRetainsUTF16BookmarksBOMAndMultilineCSVFields() throws {
        let rawHTML = try XCTUnwrap(String(data: html, encoding: .utf8))
        let padded = rawHTML + String(repeating: "\n<!--大文件示例-->", count: 6_000)
        let utf16 = try XCTUnwrap(padded.data(using: .utf16))
        let note = String(repeating: "一行注释,\r\n", count: 12_000)
        let rawCSV = Data(("\u{feff}url,username,password,note\r\n"
            + "https://example.test/,user,\"one\rtwo\nthree\",\"" + note + "\"\r\n").utf8)
        XCTAssertGreaterThan(utf16.count, 131_072)
        XCTAssertGreaterThan(rawCSV.count, 131_072)
        let record = try store.create(target: .safari, purpose: .passwords,
                                      bookmarks: .file(utf16), passwords: .file(rawCSV))
        let restored = try store.read(record.id)
        XCTAssertEqual(restored.metadata.passwordCount, 1)
        XCTAssertEqual(restored.bookmarks, utf16)
        XCTAssertEqual(restored.passwords, rawCSV)
    }

    func testInvalidOrEmptyFilesCannotStandInForExplicitDeclarations() throws {
        let sentinel = "never-log-this-field"
        for bad in [Data(), csv, Data(sentinel.utf8)] {
            XCTAssertThrowsError(try store.create(target: .chrome, purpose: .bookmarks,
                                                   bookmarks: .file(bad), passwords: .file(csv))) {
                XCTAssertFalse($0.localizedDescription.contains(sentinel))
            }
        }
        for bad in [Data(), html, Data(sentinel.utf8), Data("url,username,password\n\"open".utf8)] {
            XCTAssertThrowsError(try store.create(target: .zen, purpose: .passwords,
                                                   bookmarks: .file(html), passwords: .file(bad))) {
                XCTAssertFalse($0.localizedDescription.contains(sentinel))
            }
        }
        XCTAssertThrowsError(try store.create(target: .edge, profile: "one\nsecond", purpose: .restore,
                                               bookmarks: .confirmedEmpty, passwords: .confirmedEmpty))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testHistoryIsAppendOnlyUntilExplicitDelete() throws {
        var rows: [BrowserBackup] = []
        for n in 0..<15 {
            rows.append(try make(BrowserBackupPurpose.allCases[n % 4], target: n.isMultiple(of: 2) ? .chrome : .zen))
        }
        let history = try store.list()
        XCTAssertEqual(history.count, rows.count)
        XCTAssertEqual(Set(history.map(\.id)), Set(rows.map(\.id)))
        XCTAssertEqual(history.map(\.date), rows.map(\.date).sorted(by: >))
        XCTAssertNotEqual(try Data(contentsOf: path(rows[0].id)), try Data(contentsOf: path(rows[4].id)))
        let old = rows.remove(at: 1)
        try store.delete(old.id)
        XCTAssertThrowsError(try store.read(old.id))
        XCTAssertThrowsError(try store.delete(old.id))
        XCTAssertEqual(Set(try store.list().map(\.id)), Set(rows.map(\.id)))
        for row in rows { XCTAssertEqual(try store.read(row.id).metadata, row) }
    }

    func testWrongKeyFailsClosedWithoutChangingOriginal() throws {
        let row = try make()
        let original = try Data(contentsOf: path(row.id))
        for size in [SymmetricKeySize.bits128, .bits256] {
            let other = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: size))
            XCTAssertThrowsError(try other.list())
            XCTAssertThrowsError(try other.read(row.id))
            XCTAssertThrowsError(try other.delete(row.id))
            XCTAssertThrowsError(try other.create(target: .firefox, purpose: .restore,
                                                   bookmarks: .file(html), passwords: .file(csv)))
        }
        XCTAssertEqual(try Data(contentsOf: path(row.id)), original)
        XCTAssertEqual(try store.list(), [row])
    }

    func testTamperingAndNameSubstitutionAreRejected() throws {
        let row = try make()
        let file = path(row.id)
        let raw = try Data(contentsOf: file)
        for index in [0, 8, raw.count - 1] {
            var changed = raw
            changed[index] ^= 0xff
            try changed.write(to: file)
            XCTAssertThrowsError(try store.read(row.id))
            XCTAssertThrowsError(try store.list())
            XCTAssertThrowsError(try store.delete(row.id))
            XCTAssertEqual(try Data(contentsOf: file), changed)
        }
        try raw.prefix(3).write(to: file)
        XCTAssertThrowsError(try store.read(row.id))
        try raw.write(to: file)
        let renamed = UUID()
        try FileManager.default.moveItem(at: file, to: path(renamed))
        XCTAssertThrowsError(try store.read(renamed))
        XCTAssertThrowsError(try store.delete(renamed))
        XCTAssertThrowsError(try store.list())
    }

    func testUnsafePermissionsAndLinkSubstitutionsAreRejected() throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: outside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try manager.createSymbolicLink(at: folder, withDestinationURL: outside)
        XCTAssertThrowsError(try make())
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: outside.path), [])
        try manager.removeItem(at: folder)
        let record = try make()
        let file = path(record.id)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        XCTAssertThrowsError(try store.read(record.id))
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertEqual(chmod(folder.path, 0o755), 0)
        XCTAssertThrowsError(try store.list())
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        let copy = outside.appendingPathComponent("keep")
        try manager.linkItem(at: file, to: copy)
        XCTAssertThrowsError(try store.read(record.id))
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: copy)
        XCTAssertThrowsError(try store.read(record.id))
        XCTAssertThrowsError(try store.delete(record.id))
        XCTAssertTrue(manager.fileExists(atPath: copy.path))
    }

    func testReadbackFailureRollsBackOnlyTheJustCreatedFileAndExcludesReplacement() throws {
        let row = try make()
        let files = try XCTUnwrap(BrowserBackupFiles(directory: root, create: false))
        let encrypted = try files.read(row.id)
        XCTAssertThrowsError(try files.write(encrypted, id: row.id) { XCTFail("unexpected replacement") })
        XCTAssertEqual(try files.read(row.id), encrypted)
        let id = UUID()
        XCTAssertThrowsError(try files.write(encrypted, id: id) {
            XCTAssertEqual(try files.read(id), encrypted)
            throw Problem("expected synthetic failure")
        })
        XCTAssertEqual(try files.entries().ids, [row.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [path(row.id).lastPathComponent])
    }

    func testOneDamagedBackupDoesNotPreventRecoveryOrItsMandatoryFreshBackup() throws {
        let rows = try [make(), make(.passwords)].sorted { $0.id.uuidString < $1.id.uuidString }
        let damaged = rows[0], healthy = rows[1]
        let damagedFile = path(damaged.id)
        let badBytes = Data([0xff, 0x00])
        try badBytes.write(to: damagedFile)
        let malformed = folder.appendingPathComponent("invalid-name.tsbackup")
        try badBytes.write(to: malformed)
        XCTAssertThrowsError(try store.list())
        let before = try store.inventory()
        XCTAssertEqual(before.available, [healthy])
        XCTAssertEqual(before.unavailable, 2)
        XCTAssertThrowsError(try store.read(damaged.id))
        let fresh = try make(.restore)
        XCTAssertEqual(try store.read(healthy.id).passwords, csv)
        let after = try store.inventory()
        XCTAssertEqual(Set(after.available.map(\.id)), Set([healthy.id, fresh.id]))
        XCTAssertEqual(after.unavailable, 2)
        XCTAssertEqual(try Data(contentsOf: malformed), badBytes)
        XCTAssertEqual(try Data(contentsOf: damagedFile), badBytes)
        let foreign = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: .bits256))
        XCTAssertEqual(try foreign.inventory().available, [])
        XCTAssertEqual(try foreign.inventory().unavailable, 4)
    }

    func testRecoveryUsesANewVerifiedSingleUseBackupForEachOriginal() throws {
        let prior = try make()
        let damaged = try make(.passwords)
        try Data([0x00]).write(to: path(damaged.id))
        let currentHTML = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<DL><p></DL><p>".utf8)
        let currentCSV = Data("url,username,password\nhttps://current.example/,dummy,changed\n".utf8)
        for passwords in [false, true] {
            let ticket = try BackupTicket.prepare(store, target: .chrome, profile: prior.profile, purpose: .restore,
                                                  bookmarks: .file(currentHTML), passwords: .file(currentCSV))
            XCTAssertNotEqual(ticket.backup.id, prior.id)
            let output = root.appendingPathComponent(passwords ? "restored.csv" : "restored.html")
            try ticket.recover(prior, passwords: passwords, to: output)
            XCTAssertEqual(try Data(contentsOf: output), passwords ? csv : html)
            let rescue = try store.read(ticket.backup.id)
            XCTAssertEqual(rescue.bookmarks, currentHTML)
            XCTAssertEqual(rescue.passwords, currentCSV)
            let repeatFile = root.appendingPathComponent(passwords ? "again.csv" : "again.html")
            XCTAssertThrowsError(try ticket.recover(prior, passwords: passwords, to: repeatFile))
            XCTAssertFalse(FileManager.default.fileExists(atPath: repeatFile.path))
        }
        let history = try store.inventory()
        XCTAssertEqual(history.available.count, 3)
        XCTAssertEqual(history.unavailable, 1)
    }

    func testKeyPersistenceAndLossWithSyntheticKeychainOnly() throws {
        var saved: Data?
        var adds = 0
        var blocked = false
        let check: (VaultSecurity.Fields) -> Void = { attrs in
            XCTAssertEqual(attrs[kSecClass as String] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(attrs[kSecAttrService as String] as? String, "app.twinsync.local.backups")
            XCTAssertEqual(attrs[kSecAttrAccount as String] as? String, "browser-backup-v1")
            XCTAssertEqual(attrs[kSecUseDataProtectionKeychain as String] as? Bool, false)
            XCTAssertNil(attrs[kSecAttrSynchronizable as String])
        }
        let mock = VaultSecurity(copy: { query in
            check(query)
            if blocked { return (errSecAuthFailed, nil) }
            guard let saved else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, saved)
        }, add: { attrs in
            check(attrs)
            adds += 1
            saved = attrs[kSecValueData as String] as? Data
            return errSecSuccess
        }, update: { _, _ in XCTFail(); return errSecParam },
           delete: { _ in XCTFail(); return errSecParam })
        XCTAssertThrowsError(try BrowserBackupStore.localKey(create: false, security: mock))
        let first = try BrowserBackupStore.localKey(create: true, security: mock)
        XCTAssertEqual(first.bitCount, 256)
        XCTAssertEqual(saved?.count, 32)
        XCTAssertEqual(try BrowserBackupStore.localKey(create: false, security: mock), first)
        XCTAssertEqual(try BrowserBackupStore.localKey(create: true, security: mock), first)
        blocked = true
        XCTAssertThrowsError(try BrowserBackupStore.localKey(create: true, security: mock))
        blocked = false
        saved = Data([0])
        XCTAssertThrowsError(try BrowserBackupStore.localKey(create: true, security: mock))
        XCTAssertEqual(adds, 1)
    }
}
