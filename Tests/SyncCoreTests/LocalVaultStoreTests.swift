import CryptoKit
import Darwin
import Foundation
import Security
import XCTest
@testable import SyncCore

/// The adapter intercepts every Security call. Only temporary, synthetic
/// records are ever passed to the store.
private final class LocalKeyFixture {
    var bytes: Data?
    var copyStatus: OSStatus?
    var addStatus: OSStatus = errSecSuccess
    var onCopy: (() -> Void)?
    var copies = 0
    var adds = 0

    func store(at directory: URL) -> LocalVaultStore {
        LocalVaultStore(directory: directory, security: VaultSecurity(
            copy: { query in
                self.check(query)
                XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
                XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
                self.copies += 1
                self.onCopy?()
                return (self.copyStatus ?? (self.bytes == nil ? errSecItemNotFound : errSecSuccess), self.bytes)
            },
            add: { query in
                self.check(query)
                self.adds += 1
                XCTAssertNil(self.bytes)
                guard self.addStatus == errSecSuccess else { return self.addStatus }
                self.bytes = query[kSecValueData as String] as? Data
                XCTAssertEqual(self.bytes?.count, 32)
                return errSecSuccess
            },
            update: { _, _ in XCTFail("must never replace a key"); return errSecParam },
            delete: { _ in XCTFail("must never remove a key"); return errSecParam }
        ))
    }

    private func check(_ query: VaultSecurity.Fields) {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "app.twinsync.local.vault-key")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, "master-v2")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrSynchronizable as String])
        XCTAssertNil(query[kSecUseAuthenticationUI as String])
    }
}

final class LocalVaultStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var file: URL { folder.appendingPathComponent(LocalVaultStoreFiles.name) }
    private let keychain = LocalKeyFixture()
    private let password = Data("synthetic-p@ss-for-local-tests".utf8)
    private var until: ContinuousClock.Instant { .now.advanced(by: .seconds(600)) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        keychain.onCopy = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func item(_ user: String = "fixture-account") throws -> VaultItem {
        try VaultItem(origin: "https://local-vault.example.test", username: user)
    }

    private func unlock() throws -> LocalVaultStore {
        let store = keychain.store(at: folder)
        try store.unlock(until: until)
        return store
    }

    func testLockedListAndFixedSessionUseOneDedicatedKey() throws {
        let store = keychain.store(at: folder)
        let account = try item()
        XCTAssertFalse(store.exists)
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(try store.metadata(), [])
        XCTAssertThrowsError(try store.initialize([(account, password)]))
        XCTAssertThrowsError(try store.indexKey())
        XCTAssertThrowsError(try store.loadIndex())
        XCTAssertThrowsError(try store.insert(account, password: password))
        XCTAssertEqual(keychain.copies, 0)
        try store.unlock(until: until)
        XCTAssertTrue(store.isUnlocked)
        XCTAssertFalse(store.exists)
        XCTAssertEqual(try store.loadIndex(), PrivateIndex())
        let derived = try store.indexKey().withUnsafeBytes { Data($0) }
        XCTAssertEqual(derived.count, 32)
        XCTAssertNotEqual(derived, keychain.bytes)
        try store.insert(account, password: password)
        try store.unlock(until: until)
        let vault = Vault(store: store)
        XCTAssertEqual(try vault.list(), [account])
        XCTAssertEqual(try store.secret(for: account), password)
        XCTAssertEqual(try store.secrets(for: [account]), [account.account: password])
        XCTAssertTrue(try vault.exportCSV(for: .chrome, ids: [account.id]).contains(password))
        XCTAssertEqual(keychain.adds, 1)
        XCTAssertEqual(keychain.copies, 1)
        store.lock()
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(try vault.list(), [account])
        XCTAssertThrowsError(try store.secret(for: account))
        XCTAssertThrowsError(try store.secrets(for: [account]))
        XCTAssertThrowsError(try store.indexKey())
        XCTAssertThrowsError(try store.remove(account))
        XCTAssertThrowsError(try store.saveIndex(PrivateIndex()))
        XCTAssertThrowsError(try vault.exportCSV(for: .chrome, ids: nil))
        let reopened = keychain.store(at: folder)
        XCTAssertTrue(reopened.exists)
        XCTAssertEqual(try reopened.metadata(), [account])
        XCTAssertEqual(keychain.copies, 1)
        try reopened.unlock(until: until)
        XCTAssertEqual(try reopened.indexKey().withUnsafeBytes { Data($0) }, derived)
        XCTAssertEqual(try reopened.secret(for: account), password)
        XCTAssertEqual(keychain.copies, 2)
        XCTAssertEqual(keychain.adds, 1)
    }

    func testInitializeAtomicallyIncludesEncryptedIndexAndNoPlaintextOrPasswordDigest() throws {
        let store = try unlock()
        let account = try item()
        let hidden = try item("private-reminder-only")
        var index = PrivateIndex()
        index.record(account, target: .chrome)
        index.record(hidden, target: .zen)
        index.change(hidden, into: nil)
        try store.initialize([(account, password)], index: index)
        let original = try Data(contentsOf: file)
        XCTAssertTrue(original.contains(Data(account.username.utf8)))
        XCTAssertFalse(original.contains(password))
        XCTAssertFalse(original.contains(Data(password.base64EncodedString().utf8)))
        XCTAssertFalse(original.contains(Data(SHA256.hash(data: password))))
        XCTAssertFalse(original.contains(Data(hidden.username.utf8)))
        XCTAssertFalse(original.contains(Data(account.sourceKey.utf8)))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [LocalVaultStoreFiles.name])
        XCTAssertThrowsError(try store.initialize([], index: PrivateIndex()))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try store.loadIndex(), index)
        let new = try item()
        try store.replace(account, with: new, password: Data("second-password".utf8))
        XCTAssertEqual(try store.loadIndex(), index)
        index.record(new, target: .zen)
        try store.saveIndex(index)
        store.lock()
        let reopened = try unlock()
        XCTAssertEqual(try reopened.loadIndex(), index)
        XCTAssertEqual(try reopened.secret(for: new), Data("second-password".utf8))
        XCTAssertEqual(try reopened.metadata(), [new])
        XCTAssertEqual(keychain.copies, 2)
    }

    func testInvalidEntriesAndAbortedBatchNeverPublishPartialVault() throws {
        let store = try unlock()
        let first = try item("first")
        let second = try item("second")
        let reused = try VaultItem(origin: first.origin, username: "other", id: first.id)
        for invalid in [Data(), Data([0]), Data([0xff]), Data(repeating: 97, count: 16_385)] {
            XCTAssertThrowsError(try store.initialize([(first, password), (second, invalid)]))
            XCTAssertFalse(store.exists)
        }
        XCTAssertThrowsError(try store.initialize([(first, password), (first, password)]))
        XCTAssertThrowsError(try store.initialize([(first, password), (reused, password)]))
        XCTAssertFalse(store.exists)
        try store.initialize([(first, password)])
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try store.batch { tx in
            try tx.remove(first)
            try tx.insert(second, password: self.password)
            throw VaultError.invalidConflict
        })
        XCTAssertThrowsError(try store.batch { tx in
            try tx.insert(second, password: self.password)
            store.lock()
        })
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try store.metadata(), [first])
        XCTAssertFalse(store.isUnlocked)
    }

    func testTransactionCommitsOrDiscardsAccountAndIndexTogether() throws {
        let store = try unlock()
        let account = try item()
        let result = try store.transaction { tx, index in
            try tx.insert(account, password: password)
            index.record(account, target: .chrome)
            return account.id
        }
        XCTAssertEqual(result, account.id)
        let original = try Data(contentsOf: file)
        let next = try item("renamed")
        XCTAssertThrowsError(try store.transaction { tx, index in
            try tx.replace(account, with: next, password: self.password)
            index.change(account, into: next)
            throw VaultError.invalidConflict
        })
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try store.metadata(), [account])
        XCTAssertEqual(try store.loadIndex().origins[account.account], [.chrome])
        try store.transaction { tx, index in
            try tx.replace(account, with: next, password: password)
            index.change(account, into: next)
        }
        let reopened = try unlock()
        XCTAssertEqual(try reopened.metadata(), [next])
        XCTAssertEqual(try reopened.loadIndex().origins[next.account], [.chrome])
        XCTAssertEqual(try reopened.loadIndex().tasks.count, 1)
    }

    func testFailedKeyCreationAndLateDeadlineNeverPublishOrUnlock() throws {
        let store = keychain.store(at: folder)
        keychain.addStatus = errSecUserCanceled
        XCTAssertThrowsError(try store.unlock(until: until)) {
            XCTAssertEqual($0 as? VaultError, .keychain(errSecUserCanceled))
        }
        XCTAssertFalse(store.isUnlocked)
        XCTAssertFalse(store.exists)
        keychain.addStatus = errSecSuccess
        keychain.onCopy = { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertThrowsError(try store.unlock(until: .now.advanced(by: .milliseconds(50))))
        XCTAssertEqual(keychain.adds, 1)
        XCTAssertNil(keychain.bytes)
        XCTAssertFalse(store.isUnlocked)
    }

    func testRevisionChecksAndByteExactAccountIdentity() throws {
        let a = try item("e\u{0301}")
        let b = try item("\u{00E9}")
        let c = try item("moved")
        let store = try unlock()
        try store.initialize([(a, password), (b, Data("other".utf8))])
        let other = try unlock()
        XCTAssertThrowsError(try store.replace(a, with: b, password: password)) {
            XCTAssertEqual($0 as? VaultError, .duplicate)
        }
        try other.replace(a, with: c, password: password)
        for action in [
            { _ = try store.secret(for: a) },
            { try store.remove(a) },
            { try store.replace(a, with: try self.item("new"), password: self.password) }
        ] {
            XCTAssertThrowsError(try action()) { XCTAssertEqual($0 as? VaultError, .notFound) }
        }
        XCTAssertEqual(try store.secret(for: b), Data("other".utf8))
        XCTAssertEqual(try store.secret(for: c), password)
        try store.remove(c)
        XCTAssertEqual(try other.metadata(), [b])
    }

    func testNoFileOrKeyRecreationWhenKnownFileDisappears() throws {
        let store = try unlock()
        try store.initialize([])
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(store.exists)
        XCTAssertThrowsError(try store.metadata())
        XCTAssertThrowsError(try store.insert(try item(), password: password))
        XCTAssertThrowsError(try store.saveIndex(PrivateIndex()))
        store.lock()
        keychain.bytes = nil
        XCTAssertThrowsError(try store.unlock(until: until))
        XCTAssertEqual(keychain.adds, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMissingWrongMalformedOrDeniedKeyPreservesEvenAnEmptyVault() throws {
        let store = try unlock()
        try store.initialize([])
        let original = try Data(contentsOf: file)
        let master = try XCTUnwrap(keychain.bytes)
        store.lock()
        for value in [nil, Data(repeating: 4, count: 32), Data([31])] {
            keychain.bytes = value
            let reopened = keychain.store(at: folder)
            XCTAssertThrowsError(try reopened.unlock(until: until))
            XCTAssertFalse(reopened.isUnlocked)
            XCTAssertThrowsError(try reopened.initialize([]))
            XCTAssertThrowsError(try reopened.saveIndex(PrivateIndex()))
        }
        keychain.bytes = master
        keychain.copyStatus = errSecUserCanceled
        XCTAssertThrowsError(try store.unlock(until: until)) {
            XCTAssertEqual($0 as? VaultError, .keychain(errSecUserCanceled))
        }
        XCTAssertEqual(keychain.adds, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
        keychain.copyStatus = nil
        try store.unlock(until: until)
        XCTAssertEqual(try store.loadIndex(), PrivateIndex())
    }

    func testDamageOrResignedPublicChecksumNeverPermitsUseOrOverwrite() throws {
        let account = try item()
        let store = try unlock()
        try store.initialize([(account, password)])
        let original = try Data(contentsOf: file)
        var tampered = original
        let range = try XCTUnwrap(tampered.range(of: Data(account.username.utf8)))
        tampered[range.lowerBound] ^= 1
        try tampered.write(to: file)
        XCTAssertThrowsError(try store.metadata())
        XCTAssertThrowsError(try store.secret(for: account))
        XCTAssertThrowsError(try store.saveIndex(PrivateIndex()))
        XCTAssertEqual(try Data(contentsOf: file), tampered)
        // An attacker who can recompute the public file checksum still
        // cannot produce the independent keyed manifest tag.
        tampered.removeLast(32)
        tampered.append(contentsOf: SHA256.hash(data: tampered))
        try tampered.write(to: file)
        XCTAssertThrowsError(try store.unlock(until: until))
        XCTAssertFalse(store.isUnlocked)
        let fresh = keychain.store(at: folder)
        XCTAssertThrowsError(try fresh.unlock(until: until))
        XCTAssertThrowsError(try fresh.insert(try item("other"), password: password))
        XCTAssertEqual(try Data(contentsOf: file), tampered)
        XCTAssertEqual(keychain.adds, 1)
    }

    func testExpiredCancelledOrRevokedUnlockCannotGrantAccess() async throws {
        let store = keychain.store(at: folder)
        XCTAssertThrowsError(try store.unlock(until: .now))
        XCTAssertEqual(keychain.copies, 0)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        keychain.onCopy = {
            entered.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 4), .success)
        }
        let deadline = until
        let delayed = Task.detached { try store.unlock(until: deadline) }
        XCTAssertEqual(entered.wait(timeout: .now() + 4), .success)
        XCTAssertThrowsError(try store.unlock(until: deadline))
        store.lock()
        release.signal()
        do { try await delayed.value; XCTFail("late grant") } catch {}
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(keychain.adds, 0)
        let cancelled = Task.detached { try store.unlock(until: deadline) }
        XCTAssertEqual(entered.wait(timeout: .now() + 4), .success)
        cancelled.cancel()
        release.signal()
        do { try await cancelled.value; XCTFail("cancelled grant") } catch {}
        XCTAssertFalse(store.isUnlocked)
        XCTAssertEqual(keychain.adds, 0)
        keychain.onCopy = nil
        try store.unlock(until: .now.advanced(by: .milliseconds(400)))
        try store.unlock(until: .now.advanced(by: .seconds(600)))
        XCTAssertTrue(store.isUnlocked)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(store.isUnlocked)
        XCTAssertThrowsError(try store.indexKey())
        XCTAssertThrowsError(try store.initialize([]))
    }

    func testLinksUnsafePermissionsAndParentAliasNeverBecomeWriteTargets() throws {
        let fm = FileManager.default
        let store = try unlock()
        let alternate = folder.appendingPathComponent("other")
        let marker = Data("do-not-overwrite".utf8)
        try marker.write(to: alternate)
        XCTAssertEqual(chmod(alternate.path, 0o600), 0)
        try fm.createSymbolicLink(at: file, withDestinationURL: alternate)
        XCTAssertThrowsError(try store.initialize([]))
        XCTAssertThrowsError(try store.metadata())
        let unsafe = keychain.store(at: folder)
        XCTAssertTrue(unsafe.exists)
        XCTAssertThrowsError(try unsafe.unlock(until: until))
        try fm.removeItem(at: file)
        try fm.linkItem(at: alternate, to: file)
        XCTAssertThrowsError(try store.initialize([]))
        XCTAssertThrowsError(try store.metadata())
        try fm.removeItem(at: file)
        XCTAssertEqual(try Data(contentsOf: alternate), marker)
        let target = folder.appendingPathComponent("target")
        let alias = folder.appendingPathComponent("alias")
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        XCTAssertThrowsError(try keychain.store(at: alias).unlock(until: until))
        try store.initialize([])
        let original = try Data(contentsOf: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        XCTAssertThrowsError(try store.metadata())
        XCTAssertThrowsError(try store.insert(try item(), password: password))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testConcurrentFileReplacementIsPreservedAndNoStagingFileIsLeft() throws {
        let store = try unlock()
        let first = try item("first")
        try store.initialize([(first, password)])
        let replacement = Data("other-writer".utf8)
        XCTAssertThrowsError(try store.batch { tx in
            try tx.remove(first)
            try replacement.write(to: self.file, options: .atomic)
            XCTAssertEqual(chmod(self.file.path, 0o600), 0)
        })
        XCTAssertEqual(try Data(contentsOf: file), replacement)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [LocalVaultStoreFiles.name])
    }

    func testBulkInitializationAndUpdatesUseOneKeyAndKeepIndividualSecrets() throws {
        let store = try unlock()
        let entries = try (0..<2_000).map { (try item("user-\($0)"), Data("pw-\($0)".utf8)) }
        try store.initialize(entries)
        try store.batch { tx in
            for (item, _) in entries.prefix(500) { try tx.remove(item) }
            for n in 2_000..<2_500 {
                try tx.insert(try self.item("user-\(n)"), password: Data("pw-\(n)".utf8))
            }
        }
        let all = try store.metadata()
        XCTAssertEqual(all.count, 2_000)
        let passwords = try store.secrets(for: all)
        for item in all {
            XCTAssertEqual(passwords[item.account], Data("pw-\(item.username.dropFirst(5))".utf8))
        }
        XCTAssertEqual(keychain.copies, 1)
        XCTAssertEqual(keychain.adds, 1)
    }
}
