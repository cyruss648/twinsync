import Foundation
import XCTest
@testable import SyncCore

final class ImportConflictPasswordTests: XCTestCase {
    private let data = Data("""
    url,username,password
    https://sample.invalid/one,fixture,"alpha,第一"
    https://sample.invalid/two,fixture,"beta""line
    second"
    https://other.invalid,other,gamma
    """.utf8)

    private final class ObservedStore: VaultStore {
        let item: VaultItem
        var reads = 0
        init(item: VaultItem) { self.item = item }
        func metadata() throws -> [VaultItem] { [item] }
        func secret(for item: VaultItem) throws -> Data { reads += 1; return Data("synthetic".utf8) }
        func insert(_ item: VaultItem, password: Data) throws { XCTFail("unexpected insert") }
        func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws { XCTFail("unexpected edit") }
        func remove(_ item: VaultItem) throws { XCTFail("unexpected removal") }
    }

    func testDisclosureReadsOnlyTheChosenFileValueNotASavedPassword() throws {
        let store = try ObservedStore(item: VaultItem(origin: "https://sample.invalid", username: "fixture"))
        let vault = Vault(store: store)
        let report = try vault.previewCSV(data)
        XCTAssertEqual(store.reads, 1)
        let value = try vault.previewConflictPassword(report.rows[0], from: data, confirming: report)
        XCTAssertTrue(value == "alpha,第一")
        XCTAssertEqual(store.reads, 1)
    }

    func testSingleLogicalRowInFileOnlyConflictHasNoSideEffects() throws {
        let vault = Vault.inMemory()
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.rows.map(\.status), [.conflict, .conflict, .added])
        let first = try vault.previewConflictPassword(preview.rows[0], from: data, confirming: preview)
        let second = try vault.previewConflictPassword(preview.rows[1], from: data, confirming: preview)
        XCTAssertTrue(first == "alpha,第一")
        XCTAssertTrue(second == "beta\"line\nsecond")
        XCTAssertFalse(String(reflecting: preview).contains(first))
        XCTAssertFalse(String(reflecting: preview).contains("beta"))
        XCTAssertEqual(try vault.previewCSV(data), preview)
        XCTAssertTrue(try vault.list().isEmpty)
    }

    func testRejectsChangedSourceDifferentVaultAndCommitReceipt() throws {
        let vault = Vault.inMemory(), other = Vault.inMemory()
        let preview = try vault.previewCSV(data)
        let conflict = preview.rows[0]
        let edit = data + Data("\n".utf8)
        XCTAssertThrowsError(try vault.previewConflictPassword(conflict, from: edit, confirming: preview))
        XCTAssertThrowsError(try vault.previewConflictPassword(conflict, from: data, confirming: vault.previewCSV(edit)))
        XCTAssertThrowsError(try other.previewConflictPassword(conflict, from: data, confirming: preview))
        let receipt = try vault.importCSV(data, confirming: preview)
        XCTAssertThrowsError(try vault.previewConflictPassword(receipt.rows[0], from: data, confirming: receipt))
    }

    func testRejectsIneligibleRowsAndAlteredIdentity() throws {
        let vault = Vault.inMemory()
        let sample = data + Data("\ninvalid,placeholder,skipped\n".utf8)
        let preview = try vault.previewCSV(sample)
        let first = preview.rows[0]
        let excluded: Set<String> = [try XCTUnwrap(first.sourceKey)]
        let held = try vault.previewCSV(sample, excluding: excluded)
        XCTAssertThrowsError(try vault.previewConflictPassword(first, from: sample, confirming: held))
        XCTAssertThrowsError(try vault.previewConflictPassword(first, from: sample, confirming: preview, excluding: excluded))
        for row in held.rows + preview.rows.filter({ !$0.canResolve }) {
            XCTAssertThrowsError(try vault.previewConflictPassword(row, from: sample, confirming: preview))
        }
        let forged = VaultImportRow(id: first.id, origin: first.origin, username: "other", status: .conflict,
                                    vaultID: first.vaultID, sourceKey: first.sourceKey, ticket: first.ticket)
        XCTAssertThrowsError(try vault.previewConflictPassword(forged, from: sample, confirming: preview))
    }

    func testRejectsNewOrChangedAccountAndLeavesSavedPasswordAlone() throws {
        let vault = Vault.inMemory()
        let original = try vault.previewCSV(data)
        let item = try vault.add(origin: "https://sample.invalid", username: "fixture", password: "alpha,第一")
        XCTAssertThrowsError(try vault.previewConflictPassword(original.rows[1], from: data, confirming: original))
        let updated = try vault.previewCSV(data)
        XCTAssertEqual(updated.rows[0].status, .duplicate)
        XCTAssertThrowsError(try vault.previewConflictPassword(updated.rows[0], from: data, confirming: updated))
        let second = try vault.previewConflictPassword(updated.rows[1], from: data, confirming: updated)
        XCTAssertTrue(second == "beta\"line\nsecond")
        XCTAssertTrue(try vault.password(for: item.id) == "alpha,第一")
        let replacement = try vault.update(id: item.id, origin: item.origin, username: item.username, password: "changed")
        XCTAssertThrowsError(try vault.previewConflictPassword(updated.rows[1], from: data, confirming: updated))
        let final = try vault.previewCSV(data)
        try vault.delete(id: replacement.id)
        XCTAssertThrowsError(try vault.previewConflictPassword(final.rows[1], from: data, confirming: final))
    }
}
