import CryptoKit
import Foundation
import Security
import XCTest
@testable import SyncCore
@testable import TwinSync

#if DEBUG
final class PasswordModelTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let legacy = Vault.inMemory()
    private let csv = Data("""
        url,username,password
        https://one.test,one,from-csv
        https://two.test,two,second-value
        """.utf8)
    private let counter = NSLock()
    private var reads = 0
    private var keyReads: Int { counter.withLock { reads } }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    private func openModel() throws -> AppModel {
        let security = VaultSecurity(copy: { query in
            XCTAssertEqual(query[kSecAttrService as String] as? String, "app.twinsync.local.vault-key")
            self.counter.withLock { self.reads += 1 }
            return (errSecSuccess, Data(repeating: 37, count: 32))
        }, add: { _ in XCTFail("Unexpected key creation"); return errSecParam },
           update: { _, _ in XCTFail("Unexpected key replacement"); return errSecParam },
           delete: { _ in XCTFail("Unexpected key deletion"); return errSecParam })
        let store = LocalVaultStore(directory: directory, security: security)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let extensions = BrowserExtensions(files: ExtensionFiles(resources: nil, support: directory), defaults: defaults)
        let model = AppModel(directory: directory, listen: false, extensions: extensions,
                             legacy: legacy, passwordStore: store)
        model.passwordAuthenticatorForTesting = {
            XCTFail("Unexpected verification")
            throw Problem("Unexpected verification")
        }
        XCTAssertNil(model.fatal)
        model.go(.vault)
        return model
    }

    @MainActor
    private func upgradeLegacyVault() async throws -> [VaultItem] {
        let old = try legacy.add(origin: "https://one.test", username: "one", password: "legacy-value")
        let model = try openModel()
        defer {
            model.lock()
            model.store = nil // Release the exclusive library lock before reopening.
        }
        let loaded = await model.loadAccountList()
        XCTAssertTrue(loaded)
        XCTAssertTrue(model.legacyVault)
        XCTAssertEqual(model.visibleCredentials, [old])
        XCTAssertFalse(model.hasExportableItems)
        model.newItem()
        model.outbound(.password)
        XCTAssertNil(model.panel)

        let file = directory.appendingPathComponent("source.csv")
        try TransferFiles.writeNew(csv, to: file)
        let identity = try TransferFiles.identity(file)
        model.inbound(.password, source: .chrome, url: file)
        let preview = try model.vault.previewAccountsCSV(csv)
        XCTAssertEqual(preview.rows.map(\.status), [.existing, .added])
        XCTAssertTrue(preview.accountsOnly)
        XCTAssertFalse(model.unlocked)
        XCTAssertFalse(model.indexReady)
        XCTAssertNil(model.context)
        XCTAssertNil(model.passwordDeadline)
        XCTAssertEqual(keyReads, 0)

        // File-only verification is synthetic. Import reuses it and opens
        // the destination store only when the CSV is actually confirmed.
        var prompts = 0
        model.passwordAuthenticatorForTesting = { prompts += 1 }
        try await model.preparePasswordAccess(storage: false) { prompts += 1 }
        let limit = try XCTUnwrap(model.passwordDeadline)
        XCTAssertEqual(prompts, 1)
        XCTAssertFalse(model.localPasswords.isUnlocked)
        XCTAssertEqual(keyReads, 0)
        XCTAssertTrue(model.unlocked)
        let receipt = try await model.importPasswords(file: file, expected: identity, preview: preview,
                                                     source: .chrome, skipped: [], includeRemoved: false,
                                                     choices: [:], upgrade: true)
        XCTAssertEqual(receipt.report.added, 2)
        XCTAssertEqual(receipt.report.failed, 0)
        XCTAssertFalse(model.legacyVault)
        XCTAssertTrue(model.indexReady)
        XCTAssertEqual(model.passwordDeadline, limit)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(keyReads, 1)
        XCTAssertTrue(try PasswordArchiveMarker(directory: directory).present())
        let accounts = model.visibleCredentials
        XCTAssertEqual(accounts.map(\.username), ["one", "two"])
        XCTAssertEqual(try model.vault.password(for: XCTUnwrap(accounts.first).id), "from-csv")
        XCTAssertEqual(try legacy.list(), [old])
        XCTAssertEqual(try legacy.password(for: old.id), "legacy-value")
        return accounts
    }

    @MainActor
    func testUpgradeRestartAndSingleGrantForViewingCopyingAndExport() async throws {
        let accounts = try await upgradeLegacyVault()
        let model = try openModel()
        defer { model.lock() }
        let loaded = await model.loadAccountList()
        XCTAssertTrue(loaded)
        XCTAssertTrue(model.accountsReady)
        XCTAssertFalse(model.legacyVault)
        XCTAssertTrue(model.hasExportableItems)
        XCTAssertEqual(model.visibleCredentials, accounts)
        let preview = try model.vault.previewAccountsCSV(csv)
        XCTAssertEqual(preview.rows.map(\.status), [.existing, .existing])
        XCTAssertFalse(model.unlocked)
        XCTAssertFalse(model.indexReady)
        XCTAssertFalse(model.localPasswords.isUnlocked)
        XCTAssertNil(model.context)
        XCTAssertNil(model.passwordDeadline)
        XCTAssertEqual(keyReads, 1)

        let first = try XCTUnwrap(accounts.first)
        let second = try XCTUnwrap(accounts.last)
        let epoch = model.lockEpoch
        let inspection = UUID()
        model.panel = .inspectPassword(first, inspection)
        try model.requireViewer(first, epoch: epoch, inspection: inspection)
        XCTAssertThrowsError(try model.requireVault(epoch))
        XCTAssertThrowsError(try model.vault.password(for: first))
        var prompts = 0
        model.passwordAuthenticatorForTesting = { prompts += 1 }
        let started = ContinuousClock.now
        try await model.preparePasswordAccess(storage: true) { prompts += 1 }
        let limit = try XCTUnwrap(model.passwordDeadline)
        XCTAssertGreaterThanOrEqual(limit, started + .seconds(600))
        XCTAssertLessThanOrEqual(limit, ContinuousClock.now + .seconds(600))
        try model.requireVault(epoch)
        XCTAssertEqual(try model.vault.password(for: first), "from-csv")
        let staleAccount = try VaultItem(origin: first.origin, username: "other", id: first.id)
        XCTAssertThrowsError(try model.vault.password(for: staleAccount))
        XCTAssertEqual(model.reminders.origins[first.sourceKey], [.chrome])

        // Perform the read used by Copy without touching the system clipboard.
        model.panel = nil
        try await model.authorizePasswords("Copy fixture password")
        try model.requireVault(epoch)
        XCTAssertEqual(try model.vault.password(for: second), "second-value")
        XCTAssertEqual(model.passwordDeadline, limit)

        let ids = Set(accounts.map(\.id))
        model.outbound(.password)
        try model.requirePasswordExport(epoch, selection: ids)
        try await model.authorizePasswords("Export fixture passwords")
        let permission = model.passwordPublication
        try model.requirePasswordExport(epoch, selection: ids, grant: permission)
        let backups = BrowserBackupStore(directory: directory, testKey: SymmetricKey(size: .bits256))
        let previous = Data("url,username,password\nhttps://other.test,other,example".utf8)
        let ticket = try BackupTicket.prepare(backups, target: .zen, profile: nil, purpose: .passwords,
                                              bookmarks: .confirmedEmpty, passwords: .file(previous),
                                              passwordSelection: (ids, model.localPasswords))
        XCTAssertEqual(ticket.passwordComparison?.newPasswords, ids)
        let batches = try model.vault.exportCSVBatches(for: .zen, ids: ids)
        try model.requirePasswordExport(epoch, selection: ids, grant: permission)
        let output = directory.appendingPathComponent("export.csv")
        let files = try ticket.exportPasswords(batches, for: .zen, to: output, authorization: permission)
        XCTAssertFalse(ticket.available)
        XCTAssertEqual(files, [output])
        let exported = try TransferFiles.read(output, limit: Vault.maxCSVBytes)
        XCTAssertEqual(try Vault.inMemory().importCSV(exported).added, 2)
        try await model.exportedPasswords(ids, target: .zen)
        XCTAssertEqual(model.reminders.origins[first.sourceKey], [.chrome, .zen])
        XCTAssertEqual(model.passwordDeadline, limit)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(keyReads, 2)

        model.lock()
        XCTAssertTrue(model.accountsReady)
        XCTAssertEqual(model.visibleCredentials, accounts)
        XCTAssertFalse(model.unlocked)
        XCTAssertFalse(model.localPasswords.isUnlocked)
        XCTAssertFalse(model.indexReady)
        XCTAssertNil(model.passwordDeadline)
        XCTAssertNil(model.panel)
        XCTAssertThrowsError(try model.requireVault(model.lockEpoch))
        XCTAssertThrowsError(try model.vault.password(for: first))
        XCTAssertThrowsError(try model.vault.exportCSV(for: .zen, ids: ids))
        let stale = directory.appendingPathComponent("stale.csv")
        XCTAssertThrowsError(try TransferFiles.writeCSV(batches, base: stale, authorization: permission))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertEqual(keyReads, 2)
        try await model.preparePasswordAccess(storage: true) { prompts += 1 }
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(keyReads, 3)
        XCTAssertThrowsError(try model.requireVault(epoch))
        model.outbound(.password)
        XCTAssertThrowsError(try model.requirePasswordExport(model.lockEpoch, selection: ids, grant: permission))
        try model.requirePasswordExport(model.lockEpoch, selection: ids, grant: model.passwordPublication)
        XCTAssertEqual(model.reminders.origins[first.sourceKey], [.chrome, .zen])
    }

    @MainActor
    func testMissingArchiveAfterUpgradeBlocksLegacyFallbackAndAllowsRetryAfterRestore() async throws {
        let accounts = try await upgradeLegacyVault()
        let archive = directory.appendingPathComponent(LocalVaultStoreFiles.name)
        let saved = directory.appendingPathComponent("fixture-backup")
        try FileManager.default.moveItem(at: archive, to: saved)
        XCTAssertTrue(try PasswordArchiveMarker(directory: directory).present())
        XCTAssertFalse(try legacy.list().isEmpty)
        let model = try openModel()
        defer { model.lock() }
        let loaded = await model.loadAccountList()
        XCTAssertFalse(loaded)
        XCTAssertFalse(model.accountsReady)
        XCTAssertNotNil(model.accountLoadError)
        XCTAssertNil(model.credentials)
        XCTAssertTrue(model.visibleCredentials.isEmpty)
        XCTAssertFalse(model.legacyVault)
        XCTAssertFalse(model.unlocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(keyReads, 1)

        try FileManager.default.moveItem(at: saved, to: archive)
        let retried = await model.loadAccountList()
        XCTAssertTrue(retried)
        XCTAssertNil(model.accountLoadError)
        XCTAssertEqual(model.visibleCredentials, accounts)
        XCTAssertFalse(model.legacyVault)
        XCTAssertFalse(model.unlocked)
        XCTAssertEqual(keyReads, 1)
    }
}
#endif
