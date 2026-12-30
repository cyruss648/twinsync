import Foundation
import XCTest
@testable import SyncCore

final class VaultConflictTests: XCTestCase {
    private let header = "url,username,password\n"

    func testDeletedConflictCannotBecomeAnImplicitInsertBeforeConfirmation() throws {
        let vault = Vault.inMemory()
        let item = try vault.add(origin: "https://existing.test", username: "a", password: "current")
        let data = Data((header + "https://new.test,b,new\nhttps://existing.test,a,other\n").utf8)
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.rows.map(\.status), [.added, .conflict])
        try vault.delete(id: item.id)
        XCTAssertThrowsError(try vault.importCSV(data, confirming: preview)) {
            XCTAssertEqual($0 as? VaultError, .invalidConflict)
        }
        XCTAssertTrue(try vault.list().isEmpty, "Nothing should be written until all preview rows match")
    }

    func testCommitBindsExactBytesVaultAndHeldScopeEvenForOnlyNewRows() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://new.test,a,sample\nhttps://new.test,a,sample\n").utf8)
        let preview = try vault.previewCSV(data)
        let key = try XCTUnwrap(preview.rows.first?.sourceKey)
        XCTAssertThrowsError(try vault.importCSV(data + Data("\n".utf8), confirming: preview))
        XCTAssertThrowsError(try Vault.inMemory().importCSV(data, confirming: preview))
        XCTAssertThrowsError(try vault.importCSV(data, excluding: [key], confirming: preview))
        XCTAssertTrue(try vault.list().isEmpty)
        let result = try vault.importCSV(data, confirming: preview)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.duplicates, 1)
        XCTAssertThrowsError(try vault.importCSV(data, confirming: preview))
    }

    func testPendingDeletionHoldsAllRowsUntilExplicitlyIncluded() throws {
        let vault = Vault.inMemory()
        let deleted = try vault.add(origin: "https://site.test", username: "a", password: "old")
        try vault.delete(id: deleted.id)
        let data = Data((header +
            "https://SITE.test:443/a,a,saved\n" +
            "http://site.test,a,separate\n" +
            "https://site.test/b,a,saved\n" +
            "https://site.test,c,unrelated").utf8)
        let exclusions: Set = [deleted.sourceKey]
        let preview = try vault.previewCSV(data, excluding: exclusions)
        XCTAssertEqual(preview.rows.map(\.status), [.held, .added, .held, .added])
        let report = try vault.importCSV(data, excluding: exclusions)
        XCTAssertEqual(report.held, 2)
        XCTAssertEqual(report.added, 2)
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertEqual(report.conflicts, 0)
        XCTAssertTrue(report.rows.filter { $0.status == .held }.allSatisfy {
            $0.sourceKey == deleted.sourceKey && !$0.canResolve && $0.vaultID == nil
        })
        XCTAssertThrowsError(try vault.resolveConflict(report.rows[0], from: data))
        XCTAssertFalse(try vault.list().contains { $0.sourceKey == deleted.sourceKey })
        let included = try vault.importCSV(data, excluding: [])
        XCTAssertEqual(included.held, 0)
        XCTAssertEqual(included.added, 1)
        XCTAssertEqual(included.duplicates, 3)
        XCTAssertTrue(try vault.list().contains { $0.sourceKey == deleted.sourceKey })
    }

    func testRowsKeepSourceOrderAndNoSecretsOrInvalidCells() throws {
        let vault = Vault.inMemory()
        let prior = try vault.add(origin: "https://existing.test", username: "a", password: "old-private")
        let data = Data((header +
            "https://new.test/path?private=yes,b,\"test\npassword\"\n" +
            "https://existing.test/a,a,new-private\n" +
            "https://new.test/other,b,\"test\npassword\"\n" +
            "invalid,do-not-expose,broken\n" +
            "https://existing.test/b,a,old-private").utf8)
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.rows.map(\.id), [2, 3, 4, 5, 6])
        XCTAssertEqual(preview.rows.map(\.status), [.added, .conflict, .duplicate, .invalid, .duplicate])
        XCTAssertEqual(preview.rows.map(\.canResolve), [false, true, false, false, false])
        XCTAssertNil(preview.rows.first?.vaultID)
        let report = try vault.importCSV(data)
        let inserted = try XCTUnwrap(vault.list(origin: "https://new.test").first)
        XCTAssertEqual(report.rows.map(\.vaultID), [inserted.id, prior.id, inserted.id, nil, prior.id])
        XCTAssertEqual(report.rows.map(\.sourceKey), [inserted.sourceKey, prior.sourceKey, inserted.sourceKey, nil, prior.sourceKey])
        let summary = String(reflecting: report)
        for secret in ["old-private", "new-private", "private=yes", "do-not-expose", "broken"] {
            XCTAssertFalse(summary.contains(secret))
        }
        XCTAssertEqual(try vault.password(for: prior.id), "old-private")
        let conflict = try XCTUnwrap(report.rows.first(where: \.canResolve))
        let updated = try vault.resolveConflict(conflict, from: data)
        XCTAssertEqual(updated.sourceKey, prior.sourceKey)
        XCTAssertNotEqual(updated.id, prior.id)
        XCTAssertEqual(try vault.password(for: updated.id), "new-private")
        XCTAssertThrowsError(try vault.resolveConflict(conflict, from: data))
        XCTAssertThrowsError(try vault.resolveConflict(report.rows[0], from: data))
    }

    func testFileInternalConflictResolvesOneChosenRowAndRejectsRepeat() throws {
        let vault = Vault.inMemory()
        let data = Data((header + "https://site.test/a,u,first\nhttps://site.test/b,u,second").utf8)
        let report = try vault.importCSV(data)
        XCTAssertEqual(report.rows.map(\.status), [.conflict, .conflict])
        XCTAssertTrue(report.rows.allSatisfy { $0.vaultID == nil && $0.canResolve })
        XCTAssertTrue(try vault.list().isEmpty)
        let item = try vault.resolveConflict(report.rows[1], from: data)
        XCTAssertEqual(try vault.password(for: item.id), "second")
        XCTAssertThrowsError(try vault.resolveConflict(report.rows[0], from: data))
        XCTAssertEqual(try vault.password(for: item.id), "second")
        XCTAssertEqual(try vault.previewCSV(data).rows.map(\.status), [.conflict, .duplicate])
    }

    func testResolutionRejectsChangedFileChangedVaultAndChangedRevision() throws {
        let vault = Vault.inMemory()
        let prior = try vault.add(origin: "https://example.test", username: "name", password: "initial")
        let data = Data((header + "https://example.test,name,chosen").utf8)
        let row = try XCTUnwrap(vault.previewCSV(data).rows.first)
        let other = Data((header + "https://example.test,name,substituted").utf8)
        XCTAssertThrowsError(try vault.resolveConflict(row, from: other)) {
            XCTAssertEqual($0 as? VaultError, .invalidConflict)
        }
        XCTAssertThrowsError(try Vault.inMemory().resolveConflict(row, from: data)) {
            XCTAssertEqual($0 as? VaultError, .invalidConflict)
        }
        let fresh = try vault.update(id: prior.id, origin: prior.origin, username: prior.username, password: "manual")
        XCTAssertThrowsError(try vault.resolveConflict(row, from: data)) {
            XCTAssertEqual($0 as? VaultError, .notFound)
        }
        XCTAssertEqual(try vault.password(for: fresh.id), "manual")
    }
}
