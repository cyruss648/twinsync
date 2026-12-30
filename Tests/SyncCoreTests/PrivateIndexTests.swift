import CryptoKit
import Foundation
import Security
import XCTest
@testable import SyncCore

final class PrivateIndexTests: XCTestCase {
    private let header = "url,username,password\n"

    private func item(_ label: String) throws -> VaultItem {
        try VaultItem(origin: "https://\(label).example.test", username: "user-\(label)")
    }

    private func csv(_ items: [VaultItem], secret: String = "synthetic-value") -> Data {
        let text = items.map { "\($0.origin),\($0.username),\(secret)" }.joined(separator: "\n")
        return Data((header + text).utf8)
    }

    private func roundTrip(_ index: PrivateIndex) throws -> PrivateIndex {
        try JSONDecoder().decode(PrivateIndex.self, from: JSONEncoder().encode(index))
    }

    func testRenameThenDeleteRetainsOnlyActualBrowserIdentity() throws {
        let a = try item("a"), b = try item("b")
        let vault = Vault.inMemory()
        var index = PrivateIndex()
        index.imported(try vault.importCSV(csv([a])), from: .chrome)
        let before = try XCTUnwrap(vault.list().first)
        let after = try vault.update(id: before.id, origin: b.origin, username: b.username, password: "updated")
        index.change(before, into: after)
        XCTAssertNil(index.origins[a.sourceKey])
        XCTAssertEqual(index.origins[b.sourceKey], [.chrome])
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey])
        XCTAssertTrue(index.excluded(for: .zen).isEmpty)
        index = try roundTrip(index)
        try vault.delete(id: after.id)
        index.change(after, into: nil)
        XCTAssertTrue(index.origins.isEmpty)
        XCTAssertEqual(index.tasks.count, 1)
        XCTAssertEqual(index.tasks.first?.key, a.sourceKey)
        XCTAssertEqual(index.tasks.first?.action, .delete)
        XCTAssertEqual(index.tasks.first?.title, a.origin)
        XCTAssertEqual(index.tasks.first?.detail, a.username)
        let preview = try vault.previewCSV(csv([a, b]), excluding: index.excluded(for: .chrome))
        XCTAssertEqual(preview.rows.map(\.status), [.held, .added])
    }

    func testExportedRenameTracksBothCopiesIndependentlyAcrossBrowsers() throws {
        let a = try item("a"), b = try item("b"), c = try item("c")
        var index = PrivateIndex()
        index.record(a, target: .chrome)
        index.change(a, into: b)
        index.record(b, target: .chrome)
        index.record(b, target: .zen)
        index.change(b, into: c)
        XCTAssertEqual(index.origins[c.sourceKey], [.chrome, .zen])
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey, b.sourceKey])
        XCTAssertEqual(index.excluded(for: .zen), [b.sourceKey])
        index = try roundTrip(index)
        index.change(c, into: nil)
        XCTAssertEqual(index.tasks.count, 3)
        XCTAssertTrue(index.tasks.allSatisfy { $0.action == .delete })
        XCTAssertEqual(Set(index.tasks.filter { $0.target == .chrome }.map(\.title)), [a.origin, b.origin])
        XCTAssertEqual(index.tasks.first { $0.target == .zen }?.detail, b.username)
        index.acknowledge(Set(index.tasks.filter { $0.target == .zen }.map(\.id)))
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey, b.sourceKey])
        XCTAssertTrue(index.excluded(for: .zen).isEmpty)
    }

    func testConfirmedRenameReplacesPriorBrowserIdentityForFutureDeletion() throws {
        let a = try item("a"), b = try item("b")
        var index = PrivateIndex()
        for browser in [VaultBrowser.chrome, .zen] { index.record(a, target: browser) }
        index.change(a, into: b)
        index.acknowledge(Set(index.tasks.filter { $0.target == .chrome }.map(\.id)))
        XCTAssertTrue(index.excluded(for: .chrome).isEmpty)
        XCTAssertEqual(index.excluded(for: .zen), [a.sourceKey])
        index.change(b, into: nil)
        XCTAssertEqual(index.excluded(for: .chrome), [b.sourceKey])
        XCTAssertEqual(index.excluded(for: .zen), [a.sourceKey])
    }

    func testConfirmedBrowserIsExcludedFromEditAndDeleteTasks() throws {
        let a = try item("a"), b = try item("b")
        var index = PrivateIndex()
        index.record(a, target: .chrome)
        index.record(a, target: .zen)
        index.change(a, into: b, except: .chrome)
        XCTAssertEqual(index.origins[b.sourceKey], [.chrome, .zen])
        XCTAssertEqual(index.tasks.map(\.target), [.zen])
        index.change(b, into: nil, except: .zen)
        XCTAssertEqual(index.tasks.map(\.target), [.chrome])
        XCTAssertEqual(index.tasks.first?.key, b.sourceKey)
    }

    func testUsernameSpellingRemainsByteExactForHeldIdentities() throws {
        let a = try VaultItem(origin: "https://example.test", username: "e\u{0301}")
        let b = try VaultItem(origin: "https://example.test", username: "\u{00E9}")
        var index = PrivateIndex()
        index.record(a, target: .safari)
        index.change(a, into: b)
        index = try roundTrip(index)
        XCTAssertNotEqual(a.sourceKey, b.sourceKey)
        XCTAssertEqual(index.excluded(for: .safari), [a.sourceKey])
        let preview = try Vault.inMemory().previewCSV(csv([a, b]), excluding: index.excluded(for: .safari))
        XCTAssertEqual(preview.rows.map(\.status), [.held, .added])
    }

    func testManualRecreationConvertsDeleteToEditAndStopsHoldingTheNewAccount() throws {
        let a = try item("a"), again = try item("a")
        var index = PrivateIndex()
        index.record(a, target: .edge)
        index.change(a, into: nil)
        let stale = try XCTUnwrap(index.tasks.first)
        XCTAssertEqual(index.excluded(for: .edge), [a.sourceKey])
        index.recreated(again)
        index.recreated(again)
        index.acknowledge([stale.id])
        XCTAssertEqual(index.tasks.count, 1)
        XCTAssertEqual(index.tasks.first?.action, .edit)
        XCTAssertEqual(index.origins[a.sourceKey], [.edge])
        XCTAssertTrue(index.excluded(for: .edge).isEmpty)
        index.change(again, into: nil)
        XCTAssertEqual(index.tasks.first?.action, .delete)
    }

    func testRecreatedOldAliasIsNoLongerDeletedWithRenamedAccount() throws {
        let a = try item("a"), b = try item("b")
        var index = PrivateIndex()
        index.record(a, target: .chrome)
        index.change(a, into: b)
        index.record(b, target: .zen)
        index.recreated(a)
        XCTAssertEqual(index.origins[a.sourceKey], [.chrome])
        XCTAssertEqual(index.origins[b.sourceKey], [.zen])
        index.change(b, into: nil)
        XCTAssertEqual(index.tasks.first { $0.target == .chrome }?.action, .edit)
        XCTAssertEqual(index.tasks.first { $0.target == .zen }?.action, .delete)
        XCTAssertTrue(index.excluded(for: .chrome).isEmpty)
        XCTAssertEqual(index.excluded(for: .zen), [b.sourceKey])
    }

    func testPasswordChangeStaysComparableAndConflictContributesSource() throws {
        let a = try item("a")
        let vault = Vault.inMemory()
        var index = PrivateIndex()
        index.imported(try vault.importCSV(csv([a])), from: .chrome)
        let old = try XCTUnwrap(vault.list().first)
        let current = try vault.update(id: old.id, origin: a.origin, username: a.username, password: "local")
        index.change(old, into: current)
        XCTAssertTrue(index.excluded(for: .chrome).isEmpty)
        let report = try vault.importCSV(csv([a]), excluding: index.excluded(for: .zen))
        XCTAssertEqual(report.conflicts, 1)
        index.imported(report, from: .zen)
        XCTAssertEqual(index.origins[a.sourceKey], [.chrome, .zen])
        index.change(current, into: nil)
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey])
        XCTAssertEqual(index.excluded(for: .zen), [a.sourceKey])
    }

    func testUnresolvedFileConflictDoesNotAssociateAnUnrelatedLaterCreation() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://example.test,u,one\nhttps://example.test,u,two").utf8)
        let report = try vault.importCSV(data)
        XCTAssertEqual(report.conflicts, 2)
        XCTAssertTrue(report.rows.allSatisfy { $0.vaultID == nil })
        XCTAssertTrue(try vault.list().isEmpty)
        var index = PrivateIndex()
        index.imported(report, from: .chrome)
        XCTAssertTrue(index.origins.isEmpty)
        index = try roundTrip(index)
        let manual = try vault.add(origin: "https://example.test", username: "u", password: "manual")
        index.recreated(manual)
        XCTAssertNil(index.origins[manual.sourceKey])
        index.change(manual, into: nil)
        XCTAssertTrue(index.tasks.isEmpty)
        XCTAssertTrue(index.excluded(for: .chrome).isEmpty)
    }

    func testOnlyCommittedFileConflictChoicesAcquireTheirSource() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://example.test,u,one\nhttps://example.test,u,two\n"
                         + "https://example.test,v,x\nhttps://example.test,v,y").utf8)
        let report = try vault.importCSV(data)
        var index = PrivateIndex()
        index.imported(report, from: .zen)
        XCTAssertTrue(index.origins.isEmpty)
        let chosen = report.rows[1]
        let committed = try vault.resolveConflicts([chosen], from: data)
        index.resolved(committed, from: .zen)
        let item = try XCTUnwrap(committed[chosen.id])
        XCTAssertEqual(index.origins, [item.sourceKey: [.zen]])
        XCTAssertTrue(index.tasks.isEmpty)
        index.change(item, into: nil)
        XCTAssertEqual(index.excluded(for: .zen), [item.sourceKey])
    }

    func testExplicitReimportConfirmsOnlyTheMatchingBrowser() throws {
        let a = try item("a")
        var index = PrivateIndex()
        index.record(a, target: .chrome)
        index.record(a, target: .zen)
        index.change(a, into: nil)
        let vault = Vault.inMemory()
        let held = try vault.importCSV(csv([a]), excluding: index.excluded(for: .chrome))
        index.imported(held, from: .chrome)
        XCTAssertEqual(index.tasks.count, 2)
        XCTAssertTrue(index.origins.isEmpty)
        index.imported(try vault.importCSV(csv([a])), from: .chrome)
        XCTAssertEqual(index.origins[a.sourceKey], [.chrome, .zen])
        XCTAssertEqual(index.tasks.count, 1)
        XCTAssertEqual(index.tasks.first?.target, .zen)
        XCTAssertEqual(index.tasks.first?.action, .edit)
        XCTAssertTrue(index.excluded(for: .zen).isEmpty)
        index.imported(try vault.importCSV(csv([a])), from: .zen)
        XCTAssertTrue(index.tasks.isEmpty)
    }

    func testResolutionPreservesEarlierIdentityAndChangesOnlyOtherTargets() throws {
        let a = try item("a"), b = try item("b")
        var index = PrivateIndex()
        index.record(a, target: .chrome)
        index.change(a, into: b)
        index.record(b, target: .zen)
        let vault = Vault.inMemory()
        _ = try vault.importCSV(csv([b], secret: "old"))
        let incoming = csv([b], secret: "new")
        let report = try vault.importCSV(incoming)
        index.imported(report, from: .chrome)
        let resolved = try vault.resolveConflicts(report.rows, from: incoming)
        index.resolved(resolved, from: .chrome)
        XCTAssertEqual(index.tasks.count, 2)
        XCTAssertEqual(index.tasks.first { $0.target == .chrome }?.key, a.sourceKey)
        XCTAssertEqual(index.tasks.first { $0.target == .zen }?.key, b.sourceKey)
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey])
        XCTAssertTrue(index.excluded(for: .zen).isEmpty)
        index.change(b, into: nil)
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey, b.sourceKey])
        XCTAssertEqual(index.excluded(for: .zen), [b.sourceKey])
    }

    func testLegacyCurrentKeyMigratesToDisplayedSource() throws {
        struct Legacy: Encodable {
            let origins: [String: Set<VaultBrowser>]
            let tasks: [ReviewItem]
        }
        let a = try item("a"), b = try item("b")
        let legacy = Legacy(origins: [b.sourceKey: [.chrome]], tasks: [
            ReviewItem(target: .chrome, key: b.sourceKey, action: .edit, title: a.origin, detail: a.username),
            ReviewItem(target: .zen, key: b.sourceKey, action: .delete, title: a.origin, detail: a.username)
        ])
        let data = try JSONEncoder().encode(legacy)
        var index = try JSONDecoder().decode(PrivateIndex.self, from: data)
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey])
        XCTAssertEqual(index.excluded(for: .zen), [a.sourceKey])
        XCTAssertEqual(index.origins[b.sourceKey], [.chrome])
        XCTAssertEqual(try roundTrip(index), index)
        index.change(b, into: nil)
        XCTAssertEqual(index.excluded(for: .chrome), [a.sourceKey])
    }

    func testTestKeyEncryptedIndexRoundTripAndNoSecretInMetadata() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = PrivateIndexFile(directory: folder, testKey: SymmetricKey(size: .bits256))
        let a = try item("a"), b = try item("b")
        var index = PrivateIndex()
        index.imported(try Vault.inMemory().importCSV(csv([a])), from: .chrome)
        index.change(a, into: b)
        XCTAssertNil(try JSONEncoder().encode(index).range(of: Data("synthetic-value".utf8)))
        try file.save(index)
        XCTAssertEqual(try file.load(), index)
        let encrypted = folder.appendingPathComponent("password-reminders.sealed")
        XCTAssertNil(try Data(contentsOf: encrypted).range(of: Data(a.origin.utf8)))
        let attributes = try FileManager.default.attributesOfItem(atPath: encrypted.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let unrelated = PrivateIndexFile(directory: folder, testKey: SymmetricKey(size: .bits256))
        XCTAssertThrowsError(try unrelated.load())
        XCTAssertEqual(try file.load(), index)
    }

    func testBatchChecksEachTicketRevisionExclusionAndInsertionRace() throws {
        let vault = Vault.inMemory()
        let a = try item("a"), b = try item("b"), c = try item("c"), d = try item("d")
        let first = csv([a, b, c, d], secret: "initial")
        _ = try vault.importCSV(first)
        let incoming = csv([a, b, c, d], secret: "chosen")
        let preview = try vault.previewCSV(incoming)
        let previous = try XCTUnwrap(preview.rows[0].vaultID)
        let current = try vault.update(id: previous, origin: a.origin, username: a.username, password: "manual")
        let other = Vault.inMemory()
        _ = try other.importCSV(first)
        var rows = preview.rows
        let local = rows[2]
        // Change only the ticket so this independently tests file provenance.
        let otherTicket = try other.previewCSV(incoming).rows[2].ticket
        rows[2] = VaultImportRow(id: local.id, origin: local.origin, username: local.username,
                                 status: .conflict, vaultID: local.vaultID,
                                 sourceKey: local.sourceKey, ticket: otherTicket)
        let result = try vault.resolveConflicts(rows, from: incoming, excluding: [b.sourceKey])
        XCTAssertEqual(Set(result.keys), [rows[3].id])
        XCTAssertEqual(try vault.password(for: current.id), "manual")
        XCTAssertEqual(try vault.password(for: XCTUnwrap(rows[1].vaultID)), "initial")
        XCTAssertEqual(try vault.password(for: XCTUnwrap(rows[2].vaultID)), "initial")
        XCTAssertEqual(try vault.password(for: XCTUnwrap(result[rows[3].id]?.id)), "chosen")
        XCTAssertTrue(try vault.resolveConflicts(rows, from: first).isEmpty)
        XCTAssertTrue(try vault.resolveConflicts([rows[3]], from: incoming).isEmpty)
        let conflict = Data((header + "https://fresh.test,f,first\nhttps://fresh.test,f,second").utf8)
        let unresolved = try vault.previewCSV(conflict)
        XCTAssertTrue(try vault.resolveConflicts(unresolved.rows, from: conflict).isEmpty)
        let inserted = try vault.add(origin: "https://fresh.test", username: "f", password: "outside")
        XCTAssertTrue(try vault.resolveConflicts([unresolved.rows[1]], from: conflict).isEmpty)
        XCTAssertEqual(try vault.password(for: inserted.id), "outside")
    }

    func testBatchRejectsMismatchedRowOrdinalAndAcceptsExactInternalChoice() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://a.test,u,one\nhttps://a.test,u,two\nhttps://b.test,x,b").utf8)
        let rows = try vault.previewCSV(data).rows
        let valid = rows[1]
        let wrongOrdinal = VaultImportRow(id: rows[2].id, origin: valid.origin, username: valid.username,
                                          status: .conflict, vaultID: nil, sourceKey: valid.sourceKey, ticket: valid.ticket)
        XCTAssertTrue(try vault.resolveConflicts([wrongOrdinal, rows[2]], from: data).isEmpty)
        let result = try vault.resolveConflicts([valid], from: data)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(try vault.password(for: XCTUnwrap(result[valid.id]?.id)), "two")
    }

    func testLargeBatchReadsMetadataOnceAndDoesNotRereadSecrets() throws {
        let storage = CountingVaultStore()
        let vault = Vault(store: storage)
        let users = try (0..<1000).map { try item("account-\($0)") }
        var index = PrivateIndex()
        index.imported(try vault.importCSV(csv(users, secret: "old")), from: .chrome)
        let data = csv(users, secret: "new")
        let report = try vault.importCSV(data)
        index.imported(report, from: .zen)
        let reads = storage.metadataReads, secrets = storage.secretReads
        let result = try vault.resolveConflicts(report.rows, from: data)
        index.resolved(result, from: .zen)
        XCTAssertEqual(result.count, users.count)
        XCTAssertEqual(storage.metadataReads - reads, 1)
        XCTAssertEqual(storage.secretReads, secrets)
        XCTAssertEqual(index.tasks.count, users.count)
        XCTAssertTrue(index.tasks.allSatisfy { $0.target == .chrome && $0.action == .edit })
        XCTAssertTrue(index.excluded(for: .chrome).isEmpty)
        index.imported(try vault.importCSV(data), from: .chrome)
        XCTAssertTrue(index.tasks.isEmpty)
    }

    func testBatchDenialStopsImmediatelyAndReportsEarlierSuccess() throws {
        let storage = CountingVaultStore()
        let vault = Vault(store: storage)
        let users = try [item("a"), item("b"), item("c")]
        _ = try vault.importCSV(csv(users, secret: "old"))
        let incoming = csv(users, secret: "new")
        let rows = try vault.previewCSV(incoming).rows
        storage.failOnUpdate = 2
        let result = try vault.resolveConflicts(rows, from: incoming)
        XCTAssertEqual(Set(result.keys), [rows[0].id])
        XCTAssertEqual(storage.updates, 2)
        XCTAssertEqual(try vault.password(for: XCTUnwrap(rows[1].vaultID)), "old")
        XCTAssertEqual(try vault.password(for: XCTUnwrap(rows[2].vaultID)), "old")
    }
}

private final class CountingVaultStore: VaultStore {
    private let memory = MemoryVaultStore()
    var metadataReads = 0
    var secretReads = 0
    var updates = 0
    var failOnUpdate: Int?

    func metadata() throws -> [VaultItem] { metadataReads += 1; return memory.metadata() }
    func secret(for item: VaultItem) throws -> Data { secretReads += 1; return try memory.secret(for: item) }
    func insert(_ item: VaultItem, password: Data) throws { try memory.insert(item, password: password) }
    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws {
        updates += 1
        if updates == failOnUpdate { throw VaultError.keychain(errSecUserCanceled) }
        try memory.replace(old, with: item, password: password)
    }
    func remove(_ item: VaultItem) throws { try memory.remove(item) }
}
