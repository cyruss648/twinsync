import CryptoKit
import Foundation
import Security
import XCTest
@testable import SyncCore

final class PasswordBackupSessionTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let csv = Data("""
    url,username,password
    https://session.test,equal,synthetic
    https://session.test,changed,older
    https://session.test,target-only,extra
    """.utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func localStore() -> LocalVaultStore {
        LocalVaultStore(directory: root, security: VaultSecurity(
            copy: { _ in (errSecSuccess, Data(repeating: 17, count: 32)) },
            add: { _ in errSecParam }, update: { _, _ in errSecParam }, delete: { _ in errSecParam }
        ))
    }

    private func prepare(_ archive: BrowserBackupStore,
                         selection: (ids: Set<String>, store: LocalVaultStore)? = nil) throws -> BackupTicket {
        try BackupTicket.prepare(archive, target: .zen, profile: "fixture", purpose: .passwords,
                                 bookmarks: .confirmedEmpty, passwords: .file(csv), passwordSelection: selection)
    }

    func testOneBackupKeyRequestCoversReadbackComparisonAndPublication() throws {
        let local = localStore()
        defer { local.lock() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        try local.unlock(until: deadline)
        let equal = try VaultItem(origin: "https://session.test", username: "equal")
        let changed = try VaultItem(origin: "https://session.test", username: "changed")
        let missing = try VaultItem(origin: "https://session.test", username: "missing")
        let hidden = try VaultItem(origin: "https://session.test", username: "outside-scope")
        try local.initialize([equal, changed, missing, hidden].map { ($0, Data("synthetic".utf8)) })
        let ids: Set<String> = [equal.id, changed.id, missing.id]
        let key = SymmetricKey(size: .bits256)
        let archive = BrowserBackupStore(directory: root, keyProvider: { create in
            // The archive starts empty. Any read during comparison or
            // publication would call this provider again with create=false.
            guard create else { throw Problem("unexpected second backup key request") }
            return key
        })
        let ticket = try prepare(archive, selection: (ids, local))
        let comparison = try XCTUnwrap(ticket.passwordComparison)
        XCTAssertEqual(comparison.total, 3)
        XCTAssertEqual(comparison.same, 1)
        XCTAssertEqual(comparison.differing, [changed.id])
        XCTAssertEqual(comparison.newPasswords, [missing.id])
        let selected = comparison.passwordSelection(within: ids, includeUnchanged: false, replacements: [changed.id])
        XCTAssertEqual(selected, [missing.id, changed.id])
        let batches = try Vault(localStore: local).exportCSVBatches(for: .zen, ids: selected)
        let output = root.appendingPathComponent("result.csv")
        let grant = PublicationGuard(until: deadline)
        XCTAssertThrowsError(try ticket.exportPasswords(batches, for: .chrome, to: output, authorization: grant))
        XCTAssertTrue(ticket.available)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try ticket.exportPasswords(batches, for: .zen, to: output, authorization: grant), [output])
        XCTAssertEqual(try Data(contentsOf: output), batches.first)
        XCTAssertFalse(ticket.available)
        XCTAssertThrowsError(try ticket.exportPasswords(batches, for: .zen, to: root.appendingPathComponent("again.csv")))
        XCTAssertEqual(try BrowserBackupStore(directory: root, testKey: key).read(ticket.backup.id).passwords, csv)
    }

    func testEditedOrMissingArchiveCancelsPasswordDelivery() throws {
        let archive = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: .bits256))
        for remove in [true, false] {
            let ticket = try prepare(archive)
            let path = root.appendingPathComponent("BrowserBackups/\(ticket.backup.id.uuidString).tsbackup")
            if remove {
                try FileManager.default.removeItem(at: path)
            } else {
                var data = try Data(contentsOf: path)
                data[data.count - 1] ^= 1
                try data.write(to: path)
            }
            let output = root.appendingPathComponent("delivery.csv")
            XCTAssertThrowsError(try ticket.exportPasswords([csv], for: .zen, to: output))
            XCTAssertFalse(ticket.available)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testCancelledAndExpiredAuthorizationCannotPublishPreparedFiles() throws {
        let archive = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: .bits256))
        let cancelled = PublicationGuard()
        cancelled.cancel()
        for grant in [cancelled, PublicationGuard(until: .now.advanced(by: .seconds(-1)))] {
            let ticket = try prepare(archive)
            let output = root.appendingPathComponent("delivery.csv")
            XCTAssertThrowsError(try ticket.exportPasswords([csv], for: .zen, to: output, authorization: grant))
            XCTAssertFalse(ticket.available)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertEqual(try archive.read(ticket.backup.id).passwords, csv)
        }
    }

    func testLockedWrongPurposeOrStaleSelectionNeverIssuesTicket() throws {
        let local = localStore()
        defer { local.lock() }
        let archive = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: .bits256))
        let stale: Set<String> = [UUID().uuidString]
        XCTAssertThrowsError(try prepare(archive, selection: (stale, local)))
        try local.unlock(until: .now.advanced(by: .seconds(600)))
        XCTAssertThrowsError(try prepare(archive, selection: ([], local)))
        XCTAssertThrowsError(try BackupTicket.prepare(archive, target: .zen, profile: nil, purpose: .bookmarks,
                                                    bookmarks: .confirmedEmpty, passwords: .file(csv),
                                                    passwordSelection: (stale, local)))
        XCTAssertTrue(try archive.list().isEmpty)
        XCTAssertThrowsError(try prepare(archive, selection: (stale, local)))
        // Comparison was refused after the authenticated backup was committed.
        let backup = try XCTUnwrap(archive.list().first)
        XCTAssertEqual(try archive.read(backup.id).passwords, csv)
    }
}
