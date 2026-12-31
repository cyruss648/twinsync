import Foundation
import Security
import XCTest
@testable import SyncCore

/// Simulates the Security boundary. All inputs are synthetic. No call reaches a keychain.
private final class VaultSecurityFixture {
    typealias Fields = VaultSecurity.Fields
    var records: [String: Fields] = [:]
    var secretQueries: [String] = []
    var contextSecretQueries = 0
    var authenticationContextIDs: Set<ObjectIdentifier> = []
    var insertCount = 0
    var updateCount = 0
    var deleteCount = 0
    var readFailure: OSStatus?
    var insertFailures: [Int: OSStatus] = [:]
    var duplicateMetadata = false
    var corruptMetadata = false

    func makeVault() -> Vault {
        let adapter = VaultSecurity(copy: copy, add: add, update: update, delete: delete)
        return Vault(store: KeychainVaultStore(security: adapter))
    }

    private func checkScope(_ query: Fields, single: Bool) {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "app.twinsync.local.vault")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrSynchronizable as String])
        if single {
            XCTAssertNotNil(query[kSecAttrAccount as String] as? String)
            XCTAssertNotNil(query[kSecAttrGeneric as String] as? Data)
        }
    }

    private func match(_ query: Fields) -> String? {
        guard let key = query[kSecAttrAccount as String] as? String, let record = records[key],
              let version = query[kSecAttrGeneric as String] as? Data,
              record[kSecAttrGeneric as String] as? Data == version else { return nil }
        return key
    }

    private func copy(_ query: Fields) -> (OSStatus, Any?) {
        if query[kSecReturnAttributes as String] as? Bool == true {
            checkScope(query, single: false)
            XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitAll as String)
            guard !records.isEmpty else { return (errSecItemNotFound, nil) }
            var rows = records.values.map { $0.filter { $0.key != kSecValueData as String } }
            if duplicateMetadata { rows.append(rows[0]) }
            if corruptMetadata { rows[0][kSecAttrGeneric as String] = Data("unsupported-version".utf8) }
            return (errSecSuccess, rows)
        }
        checkScope(query, single: true)
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        if let context = query[kSecUseAuthenticationContext as String] as? NSObject {
            contextSecretQueries += 1
            authenticationContextIDs.insert(ObjectIdentifier(context))
        }
        guard let key = match(query) else { return (errSecItemNotFound, nil) }
        secretQueries.append(key)
        if let readFailure { return (readFailure, nil) }
        return (errSecSuccess, records[key]?[kSecValueData as String])
    }

    private func add(_ request: Fields) -> OSStatus {
        checkScope(request, single: true)
        insertCount += 1
        if let status = insertFailures[insertCount] { return status }
        guard let key = request[kSecAttrAccount as String] as? String else { return errSecParam }
        guard records[key] == nil else { return errSecDuplicateItem }
        records[key] = request
        return errSecSuccess
    }

    private func update(_ query: Fields, _ attributes: Fields) -> OSStatus {
        checkScope(query, single: true)
        updateCount += 1
        guard let old = match(query), let new = attributes[kSecAttrAccount as String] as? String,
              let previous = records[old] else { return errSecItemNotFound }
        guard old == new || records[new] == nil else { return errSecDuplicateItem }
        records[old] = nil
        records[new] = previous.merging(attributes) { _, new in new }
        return errSecSuccess
    }

    private func delete(_ query: Fields) -> OSStatus {
        checkScope(query, single: true)
        deleteCount += 1
        guard let old = match(query) else { return errSecItemNotFound }
        records[old] = nil
        return errSecSuccess
    }
}

final class VaultStoreTests: XCTestCase {
    func testHeldRowsDoNotReadAnyPasswordOrIssueAConflictTicket() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        let item = try vault.add(origin: "https://site.test", username: "user", password: "synthetic")
        let data = Data("url,username,password\nhttps://site.test,user,synthetic\nhttps://site.test,user,other".utf8)
        fixture.readFailure = errSecUserCanceled
        let report = try vault.importCSV(data, excluding: [item.sourceKey])
        XCTAssertEqual(report.held, 2)
        XCTAssertEqual(report.conflicts, 0)
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertTrue(fixture.secretQueries.isEmpty)
        XCTAssertEqual(fixture.insertCount, 1)
        XCTAssertTrue(report.rows.allSatisfy { !$0.canResolve })
    }

    func testSecurityRequestsAreServiceScopedAndSecretsAreReadIndividually() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        let a = try vault.add(origin: "https://first.test", username: "", password: "synthetic-password-one")
        let b = try vault.add(origin: "https://second.test", username: "甲,乙", password: "synthetic-password-two")
        let metadata = try vault.list()
        XCTAssertEqual(metadata, [a, b])
        XCTAssertTrue(fixture.secretQueries.isEmpty)
        for record in fixture.records.values {
            let value = try XCTUnwrap(record[kSecAttrGeneric as String] as? Data)
            XCTAssertFalse(String(decoding: value, as: UTF8.self).contains("synthetic-password"))
        }
        XCTAssertEqual(try vault.password(for: b.id), "synthetic-password-two")
        XCTAssertEqual(fixture.secretQueries, [b.account])
        XCTAssertThrowsError(try vault.update(id: a.id, origin: b.origin, username: b.username, password: "collision"))
        XCTAssertEqual(fixture.deleteCount, 0)
        XCTAssertEqual(try vault.list(), metadata)
        let changed = try vault.update(id: b.id, origin: b.origin, username: b.username, password: "changed")
        XCTAssertEqual(fixture.updateCount, 2)
        XCTAssertThrowsError(try vault.delete(id: b.id))
        XCTAssertEqual(fixture.deleteCount, 0)
        try vault.delete(id: changed.id)
        XCTAssertEqual(fixture.deleteCount, 1)
        XCTAssertEqual(try vault.list(), [a])
    }

    func testUntrustedOrAmbiguousMetadataStopsBeforeAnySecretQueryOrDeletion() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        let item = try vault.add(origin: "https://first.test", username: "a", password: "test")
        fixture.corruptMetadata = true
        XCTAssertThrowsError(try vault.password(for: item.id)) {
            XCTAssertEqual($0 as? VaultError, .invalidMetadata)
        }
        fixture.corruptMetadata = false
        fixture.duplicateMetadata = true
        XCTAssertThrowsError(try vault.delete(id: item.id)) {
            XCTAssertEqual($0 as? VaultError, .invalidMetadata)
        }
        XCTAssertTrue(fixture.secretQueries.isEmpty)
        XCTAssertEqual(fixture.deleteCount, 0)
    }

    func testCSVOnlyChecksOverlappingSecretsAndFailsBeforeWritingIfReadIsDenied() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        let existing = try vault.add(origin: "https://one.test", username: "a", password: "original")
        try vault.add(origin: "https://unrelated.test", username: "b", password: "untouched")
        let data = Data("url,username,password\nhttps://new.test,c,eligible\nhttps://one.test,a,original\n".utf8)
        fixture.readFailure = errSecUserCanceled
        XCTAssertThrowsError(try vault.importCSV(data)) {
            XCTAssertEqual($0 as? VaultError, .keychain(errSecUserCanceled))
        }
        XCTAssertEqual(fixture.secretQueries, [existing.account])
        XCTAssertEqual(fixture.contextSecretQueries, 1)
        XCTAssertEqual(fixture.insertCount, 2)
        XCTAssertEqual(try vault.list().count, 2)
        fixture.readFailure = nil
        fixture.authenticationContextIDs.removeAll()
        let preview = try vault.previewCSV(data)
        XCTAssertEqual(preview.added, 1)
        XCTAssertEqual(preview.duplicates, 1)
        XCTAssertEqual(fixture.insertCount, 2)
        XCTAssertEqual(fixture.secretQueries, [existing.account, existing.account])
        XCTAssertEqual(fixture.contextSecretQueries, 2)
        XCTAssertEqual(fixture.authenticationContextIDs.count, 1)
    }

    func testCSVWithNoOverlappingAccountsDoesNotReadSecrets() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        try vault.add(origin: "https://existing.test", username: "a", password: "original")
        let data = Data("url,username,password\nhttps://new.test,b,new-password\n".utf8)

        let report = try vault.previewCSV(data)

        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(fixture.contextSecretQueries, 0)
        XCTAssertTrue(fixture.secretQueries.isEmpty)
    }

    func testCSVPartialProgressAndDuplicateRaceNeverOverwrite() throws {
        let fixture = VaultSecurityFixture()
        let vault = fixture.makeVault()
        fixture.insertFailures = [2: errSecDuplicateItem, 3: errSecUserCanceled]
        let rows = ["url,username,password", "https://one.test,a,p", "https://two.test,b,p",
                    "https://three.test,c,p", "https://four.test,d,p", "https://four.test,d,p"]
        let report = try vault.importCSV(Data(rows.joined(separator: "\n").utf8))
        XCTAssertEqual(report.total, 5)
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.duplicates, 0)
        XCTAssertEqual(report.conflicts, 1)
        XCTAssertEqual(report.failed, 3)
        XCTAssertEqual(fixture.insertCount, 3)
        XCTAssertEqual(fixture.updateCount, 0)
        XCTAssertEqual(fixture.deleteCount, 0)
        XCTAssertEqual(try vault.list().map(\.origin), ["https://one.test"])
    }
}
