import Foundation
import Security
import XCTest
@testable import SyncCore

final class VaultUpgradeTests: XCTestCase {
    private final class Legacy: VaultStore {
        var items: [VaultItem] = []
        func metadata() -> [VaultItem] { items }
        func secret(for item: VaultItem) throws -> Data {
            XCTFail("upgrades must not request legacy data")
            throw VaultError.invalidMetadata
        }
        func insert(_ item: VaultItem, password: Data) { XCTFail("legacy insertion") }
        func replace(_ old: VaultItem, with item: VaultItem, password: Data) { XCTFail("legacy change") }
        func remove(_ item: VaultItem) { XCTFail("legacy deletion") }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let old = Legacy()
    private lazy var legacy = Vault(store: old)
    private lazy var store = LocalVaultStore(directory: folder, security: VaultSecurity(
        copy: { _ in (errSecSuccess, Data(repeating: 31, count: 32)) },
        add: { _ in XCTFail("unexpected key"); return errSecParam },
        update: { _, _ in XCTFail("unexpected key change"); return errSecParam },
        delete: { _ in XCTFail("unexpected key removal"); return errSecParam }
    ))

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        old.items = [try VaultItem(origin: "https://example.test", username: "alice")]
        try store.unlock(until: .now.advanced(by: .seconds(600)))
    }

    override func tearDownWithError() throws {
        store.lock()
        try FileManager.default.removeItem(at: folder)
    }

    private func csv(_ lines: String...) -> Data {
        Data((["url,username,password"] + lines.map { "https://example.test," + $0 }).joined(separator: "\n").utf8)
    }
    private func plan(_ data: Data, excluding held: Set<String> = []) throws -> VaultUpgrade {
        try VaultUpgrade(legacy: legacy.list(), preview: legacy.previewAccountsCSV(data, excluding: held))
    }

    func testAllOldRevisionsAndChosenNewAccountMigrateInOneArchive() throws {
        old.items = try (0..<320).map { try VaultItem(origin: "https://example.test", username: "user-\($0)") }
        let data = Data((["url,username,password"]
            + (0..<320).map { "https://example.test,user-\($0),choice-\($0)" }
            + ["https://example.test/first,new,one", "https://example.test/second,new,two"]
        ).joined(separator: "\n").utf8)
        let original = old.items
        let preview = try legacy.previewAccountsCSV(data)
        let migration = try VaultUpgrade(legacy: legacy.list(), preview: preview)
        XCTAssertEqual(migration.covered, 320)
        XCTAssertTrue(migration.missing.isEmpty)
        XCTAssertTrue(migration.canInstall(choices: [:]))
        let key = try XCTUnwrap(preview.rows.last?.sourceKey)
        XCTAssertFalse(migration.canInstall(choices: [key: 2]))
        let receipt = try migration.install(from: data, source: .chrome, legacy: legacy, into: store,
                                             choices: [key: 323])
        XCTAssertEqual(receipt.count, 321)
        XCTAssertEqual(receipt.resolved, [323])
        XCTAssertEqual(old.items, original)
        let local = Vault(localStore: store)
        let accounts = try local.list()
        XCTAssertEqual(accounts.count, 321)
        XCTAssertTrue(Set(accounts.map(\.id)).isDisjoint(with: original.map(\.id)))
        let imported = try XCTUnwrap(accounts.first { $0.username == "new" })
        XCTAssertEqual(try local.password(for: imported.id), "two")
        let index = try store.loadIndex()
        XCTAssertEqual(index.origins.count, 321)
        XCTAssertEqual(index.origins[imported.sourceKey], [.chrome])
        XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy, into: store, choices: [:]))
        XCTAssertEqual(try local.list(), accounts)
        store.lock()
        XCTAssertEqual(try local.list(), accounts)
        XCTAssertThrowsError(try local.password(for: imported.id))
    }

    func testMissingHeldOrInvalidLegacyAccountBlocksMigration() throws {
        let key = old.items[0].sourceKey
        let cases: [(Data, Set<String>)] = [(csv("different,one"), []), (csv("alice,"), []), (csv("alice,one"), [key])]
        for (data, excluded) in cases {
            let migration = try plan(data, excluding: excluded)
            XCTAssertFalse(migration.canInstall(choices: [:]))
            XCTAssertEqual(migration.missing, old.items)
            XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy, into: store,
                                                        excluding: excluded, choices: [:]))
            XCTAssertFalse(store.exists)
        }
    }

    func testOldAccountConflictRequiresChoiceAndNewConflictMayRemainPending() throws {
        let key = old.items[0].sourceKey
        let data = csv("alice,first", "alice,second", "other,one", "other,two")
        let migration = try plan(data)
        XCTAssertEqual(migration.requiredChoices, [key])
        for invalid in [[String: Int](), [key: 4], [key: 1], [key: 2, "unknown": 3]] {
            XCTAssertFalse(migration.canInstall(choices: invalid))
            XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy, into: store,
                                                        choices: invalid))
        }
        XCTAssertFalse(store.exists)
        let receipt = try migration.install(from: data, source: .chrome, legacy: legacy, into: store, choices: [key: 2])
        XCTAssertEqual(receipt.count, 1)
        XCTAssertEqual(receipt.resolved, [2])
        let local = Vault(localStore: store)
        XCTAssertEqual(try local.password(for: XCTUnwrap(local.list().first?.id)), "first")
    }

    func testStalePreviewOrDifferentVaultNeverCreatesArchive() throws {
        let data = csv("alice,one")
        let migration = try plan(data)
        XCTAssertThrowsError(try migration.install(from: csv("alice,two"), source: .chrome, legacy: legacy,
                                                   into: store, choices: [:]))
        XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: Vault(store: old),
                                                   into: store, choices: [:]))
        XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy,
                                                   into: store, excluding: ["held"], choices: [:]))
        old.items.append(try VaultItem(origin: "https://example.test", username: "new"))
        XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy, into: store, choices: [:]))
        old.items = [try VaultItem(origin: "https://example.test", username: "alice")]
        XCTAssertThrowsError(try migration.install(from: data, source: .chrome, legacy: legacy, into: store, choices: [:]))
        let current = try plan(data)
        store.lock()
        XCTAssertThrowsError(try current.install(from: data, source: .chrome, legacy: legacy, into: store, choices: [:]))
        XCTAssertFalse(store.exists)
    }

    func testImportTransactionCanConfirmOriginalPreviewAndRollBackAllChanges() throws {
        let vault = Vault(localStore: store)
        let data = csv("alice,one", "other,first", "other,second")
        let preview = try vault.previewAccountsCSV(data)
        func apply(_ view: Vault, _ index: inout PrivateIndex) throws {
            let result = try view.importCSV(data, confirming: preview)
            index.imported(result, from: .chrome)
            index.resolved(try view.resolveConflicts([preview.rows[2]], from: data), from: .chrome)
        }
        XCTAssertThrowsError(try vault.withLocalTransaction { view, index in
            try apply(view, &index)
            throw VaultError.invalidConflict
        } as Void)
        XCTAssertFalse(store.exists)
        try vault.withLocalTransaction(apply)
        XCTAssertEqual(try store.loadIndex().origins.count, 2)
        XCTAssertEqual(try vault.list().count, 2)
        XCTAssertThrowsError(try vault.withLocalTransaction(apply))
    }

    func testLegacyReaderAllowsOnlyInventoryAndIndividualSecrets() throws {
        let writable = MemoryVaultStore()
        let item = old.items[0]
        try writable.insert(item, password: Data("original".utf8))
        let reader = Vault(store: LegacyVaultReader(writable))
        XCTAssertEqual(try reader.list(), [item])
        XCTAssertEqual(try reader.password(for: item), "original")
        XCTAssertEqual(try reader.previewAccountsCSV(csv("alice,imported")).existing, 1)
        XCTAssertThrowsError(try reader.previewCSV(csv("alice,imported")))
        XCTAssertThrowsError(try reader.exportCSVBatches(for: .zen, ids: nil))
        XCTAssertThrowsError(try reader.add(origin: item.origin, username: "new", password: "value"))
        XCTAssertThrowsError(try reader.update(id: item.id, origin: item.origin, username: item.username, password: "edit"))
        XCTAssertThrowsError(try reader.delete(id: item.id))
        XCTAssertEqual(writable.metadata(), [item])
        XCTAssertEqual(try reader.password(for: item), "original")
    }

    func testAStaleReplacementAbortsTheEntireDirectBatch() throws {
        let local = Vault(localStore: store)
        let first = try local.add(origin: "https://example.test", username: "alice", password: "original")
        let second = try local.add(origin: first.origin, username: "other", password: "original")
        let data = csv("alice,new-a", "other,new-b")
        let preview = try local.previewAccountsCSV(data)
        let edited = try local.update(id: second.id, origin: second.origin, username: second.username, password: "edited")
        XCTAssertThrowsError(try local.resolveConflicts(preview.rows, from: data))
        XCTAssertEqual(try local.password(for: first), "original")
        XCTAssertEqual(try local.password(for: edited), "edited")
        XCTAssertThrowsError(try local.password(for: second))
    }

    func testLargeExportUsesOneSnapshotAndHonorsRevocation() throws {
        let entries: [(VaultItem, Data)] = try (0..<3_012).map {
            let account = try VaultItem(origin: "https://example.test", username: "account-\($0)")
            return (account, Data("synthetic".utf8))
        }
        try store.initialize(entries)
        let local = Vault(localStore: store)
        let files = try local.exportCSVBatches(for: .chrome, ids: nil)
        XCTAssertEqual(files.count, 2)
        let check = Vault.inMemory()
        XCTAssertEqual(try files.map { try check.previewAccountsCSV($0).added }, [3_000, 12])
        XCTAssertThrowsError(try store.readSnapshot { snapshot in
            _ = try snapshot.secret(for: entries[0].0)
            self.store.lock()
            return try snapshot.secret(for: entries[1].0)
        })
        XCTAssertThrowsError(try local.exportCSVBatches(for: .chrome, ids: nil))
    }
}
