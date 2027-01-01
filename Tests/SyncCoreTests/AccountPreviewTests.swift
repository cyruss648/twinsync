import Foundation
import Security
import XCTest
@testable import SyncCore

final class AccountPreviewTests: XCTestCase {
    private func csv(_ rows: String...) -> Data {
        Data((["url,username,password"] + rows).joined(separator: "\n").utf8)
    }

    func testExistingAccountsAreNeverClassifiedByTheirSavedPasswords() throws {
        let vault = Vault.inMemory()
        let a = try vault.add(origin: "https://site.test", username: "a", password: "same-value")
        let b = try vault.add(origin: a.origin, username: "b", password: "local-value")
        let c = try vault.add(origin: a.origin, username: "c", password: "first-choice")
        let held = try VaultItem(origin: a.origin, username: "held")
        let data = csv("https://site.test,a,same-value", "https://SITE.test:443/login,a,same-value",
                       "https://site.test,b,incoming-value",
                       "https://site.test,c,first-choice", "https://site.test,c,second-choice",
                       "https://site.test,d,one", "https://site.test,d,two",
                       "https://site.test,new,new-value", "https://site.test,new,new-value",
                       "https://site.test,held,held-value", "invalid,invalid-user,invalid-value")

        let preview = try vault.previewAccountsCSV(data, excluding: [held.sourceKey])

        XCTAssertTrue(preview.accountsOnly)
        XCTAssertEqual(preview.rows.map(\.status), [.existing, .existing, .existing, .conflict, .conflict,
                                                    .conflict, .conflict, .added, .duplicate, .held, .invalid])
        XCTAssertEqual(preview.existing, 3)
        XCTAssertEqual(preview.conflicts, 4)
        XCTAssertEqual(preview.added, 1)
        XCTAssertEqual(preview.duplicates, 1)
        XCTAssertEqual(preview.held, 1)
        XCTAssertEqual(preview.invalid, 1)
        XCTAssertEqual(preview.rows.compactMap(\.vaultID), [a.id, a.id, b.id, c.id, c.id])
        XCTAssertEqual(preview.rows.filter(\.canResolve).map(\.id), Array(2...8))
        XCTAssertEqual(try vault.list(), [a, b, c])
        for secret in ["same-value", "local-value", "incoming-value", "first-choice", "second-choice",
                       "new-value", "held-value", "invalid-user", "invalid-value"] {
            XCTAssertFalse(String(reflecting: preview).contains(secret))
        }

        let receipt = try vault.importCSV(data, excluding: [held.sourceKey], confirming: preview)
        XCTAssertTrue(receipt.accountsOnly)
        XCTAssertEqual(receipt.rows.map(\.status), preview.rows.map(\.status))
        XCTAssertEqual(try vault.list().map(\.username), ["a", "b", "c", "new"])
        XCTAssertEqual(try vault.password(for: b.id), "local-value")
        XCTAssertEqual(try vault.password(for: c.id), "first-choice")
        let exact = try vault.previewCSV(data, excluding: [held.sourceKey])
        XCTAssertFalse(exact.accountsOnly)
        XCTAssertEqual(exact.existing, 0)
        XCTAssertEqual(exact.rows.prefix(5).map(\.status), [.duplicate, .duplicate, .conflict, .duplicate, .conflict])
    }

    func testDisclosureAndReplacementRequireTheChosenRowAndItsCurrentRevision() throws {
        let vault = Vault.inMemory()
        let old = try vault.add(origin: "https://site.test", username: "a", password: "original")
        let data = csv("https://site.test,a,choice", "https://site.test,a,choice",
                       "https://site.test,b,first", "https://site.test,b,second")
        let preview = try vault.previewAccountsCSV(data)
        let rows = preview.rows
        let receipt = try vault.importCSV(data, confirming: preview)
        XCTAssertEqual(try vault.previewConflictPassword(rows[0], from: data, confirming: preview), "choice")
        XCTAssertThrowsError(try vault.previewConflictPassword(rows[0], from: data, confirming: receipt))
        XCTAssertThrowsError(try vault.previewConflictPassword(rows[0], from: data, confirming: preview,
                                                              excluding: [old.sourceKey]))
        XCTAssertThrowsError(try vault.previewConflictPassword(rows[0], from: data + Data("\n".utf8), confirming: preview))
        XCTAssertTrue(try vault.resolveConflicts(rows, from: data).isEmpty, "Multiple choices for one account are ambiguous")
        XCTAssertTrue(try vault.resolveConflicts([rows[0]], from: data, excluding: [old.sourceKey]).isEmpty)
        XCTAssertEqual(try vault.password(for: old.id), "original")

        let applied = try vault.resolveConflicts([rows[1], rows[3]], from: data)
        XCTAssertEqual(Set(applied.keys), [rows[1].id, rows[3].id])
        XCTAssertEqual(try vault.password(for: XCTUnwrap(applied[rows[1].id]?.id)), "choice")
        XCTAssertEqual(try vault.password(for: XCTUnwrap(applied[rows[3].id]?.id)), "second")
        XCTAssertThrowsError(try vault.previewConflictPassword(rows[0], from: data, confirming: preview))
        XCTAssertThrowsError(try vault.resolveConflict(rows[0], from: data))
        XCTAssertTrue(try vault.resolveConflicts([rows[1], rows[3]], from: data).isEmpty)
    }

    func testConfirmationBindsFileVaultAndEntireExclusionSetBeforeAnyWrite() throws {
        let vault = Vault.inMemory()
        let data = csv("https://new.test,b,eligible", "https://existing.test,a,choice")
        let old = try vault.add(origin: "https://existing.test", username: "a", password: "saved")
        let excluded = try VaultItem(origin: "https://other.test", username: "absent").sourceKey
        let preview = try vault.previewAccountsCSV(data, excluding: [excluded])

        XCTAssertThrowsError(try vault.importCSV(data + Data("\n".utf8), excluding: [excluded], confirming: preview))
        XCTAssertThrowsError(try Vault.inMemory().importCSV(data, excluding: [excluded], confirming: preview))
        XCTAssertThrowsError(try vault.importCSV(data, excluding: [], confirming: preview))
        XCTAssertThrowsError(try vault.importCSV(data, excluding: [excluded, old.sourceKey], confirming: preview))
        XCTAssertEqual(try vault.list(), [old])

        let replacement = try vault.update(id: old.id, origin: old.origin, username: old.username, password: "manual")
        XCTAssertThrowsError(try vault.importCSV(data, excluding: [excluded], confirming: preview)) {
            XCTAssertEqual($0 as? VaultError, .invalidConflict)
        }
        XCTAssertEqual(try vault.list(), [replacement])
        let refreshed = try vault.previewAccountsCSV(data)
        try vault.delete(id: replacement.id)
        XCTAssertThrowsError(try vault.importCSV(data, confirming: refreshed))
        XCTAssertTrue(try vault.list().isEmpty)
        let allNew = try vault.previewAccountsCSV(data)
        let concurrent = try vault.add(origin: old.origin, username: old.username, password: "outside")
        XCTAssertThrowsError(try vault.importCSV(data, confirming: allNew))
        XCTAssertEqual(try vault.list(), [concurrent])
    }

    func testOnlyAppliedChoicesChangeBrowserOriginsAndReviewTasks() throws {
        let vault = Vault.inMemory()
        let old = try vault.add(origin: "https://site.test", username: "a", password: "old")
        let other = try vault.add(origin: old.origin, username: "b", password: "keep")
        var index = PrivateIndex()
        index.record(old, target: .chrome)
        let current = try vault.update(id: old.id, origin: old.origin, username: old.username, password: "local")
        index.change(old, into: current)
        XCTAssertEqual(index.tasks.count, 1)
        let before = index
        let data = csv("https://site.test,a,local", "https://site.test,b,first", "https://site.test,b,second")
        let preview = try vault.previewAccountsCSV(data)
        let receipt = try vault.importCSV(data, confirming: preview)

        index.imported(receipt, from: .chrome)
        index.imported(receipt, from: .zen)
        XCTAssertEqual(index, before)
        XCTAssertNil(index.origins[other.sourceKey])

        let selected = try vault.resolveConflicts([preview.rows[0], preview.rows[2]], from: data)
        index.resolved(selected, from: .zen)
        XCTAssertEqual(index.origins[current.sourceKey], [.chrome, .zen])
        XCTAssertEqual(index.origins[other.sourceKey], [.zen])
        XCTAssertEqual(index.tasks.map(\.target), [.chrome])
        XCTAssertEqual(index.tasks.map(\.key), [current.sourceKey])
    }

    func testLocalVaultPreviewsWhileLockedAndPersistsOnlyAuthorizedBatchChoices() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: directory)) }
        var keyQueries = 0
        let security = VaultSecurity(copy: { _ in
            keyQueries += 1
            return (errSecSuccess, Data(repeating: 31, count: 32))
        }, add: { _ in errSecParam }, update: { _, _ in errSecParam }, delete: { _ in errSecParam })
        let store = LocalVaultStore(directory: directory, security: security)
        defer { store.lock() }
        let vault = Vault(store: store)
        let count = 200
        func batch(_ password: String, count: Int) -> Data {
            let rows = (0..<count).map { "https://site.test,user-\($0),\(password)-\($0)" }
            return Data((["url,username,password"] + rows).joined(separator: "\n").utf8)
        }
        let seed = batch("saved", count: count)
        let first = try vault.previewAccountsCSV(seed)
        XCTAssertEqual(first.added, count)
        XCTAssertEqual(keyQueries, 0)
        try store.unlock(until: .now.advanced(by: .seconds(600)))
        XCTAssertEqual(try vault.importCSV(seed, confirming: first).added, count)
        store.lock()

        let incoming = batch("changed", count: count + 1)
        let preview = try vault.previewAccountsCSV(incoming)
        let selected = Array(preview.rows.prefix(count - 1))
        let skipped = try XCTUnwrap(preview.rows[count - 1].vaultID)
        XCTAssertEqual(preview.existing, count)
        XCTAssertEqual(preview.added, 1)
        XCTAssertThrowsError(try vault.previewCSV(incoming))
        XCTAssertThrowsError(try vault.importCSV(incoming, confirming: preview))
        XCTAssertThrowsError(try vault.resolveConflicts(selected, from: incoming))
        XCTAssertEqual(try vault.list().count, count)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(keyQueries, 1)

        try store.unlock(until: .now.advanced(by: .seconds(600)))
        let receipt = try vault.importCSV(incoming, confirming: preview)
        let applied = try vault.resolveConflicts(selected, from: incoming)
        XCTAssertEqual(receipt.added, 1)
        XCTAssertEqual(applied.count, selected.count)
        XCTAssertEqual(keyQueries, 2)
        store.lock()

        let reopened = LocalVaultStore(directory: directory, security: security)
        defer { reopened.lock() }
        let persisted = Vault(store: reopened)
        XCTAssertEqual(try persisted.list().count, count + 1)
        XCTAssertEqual(keyQueries, 2)
        try reopened.unlock(until: .now.advanced(by: .seconds(600)))
        let changed = try XCTUnwrap(applied[selected[0].id])
        let added = try XCTUnwrap(receipt.rows.last?.vaultID)
        XCTAssertEqual(try persisted.password(for: changed.id), "changed-0")
        XCTAssertEqual(try persisted.password(for: skipped), "saved-\(count - 1)")
        XCTAssertEqual(try persisted.password(for: added), "changed-\(count)")
        XCTAssertEqual(keyQueries, 3)
    }
}
