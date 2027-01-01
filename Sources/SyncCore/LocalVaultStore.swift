import CryptoKit
import Foundation
import Security

/// The file was published but its final state could not be verified. The
/// caller must discard its cached inventory and inspect the current archive.
public struct UnconfirmedVaultWrite: LocalizedError, Sendable {
    public var errorDescription: String? { "无法确认密码库写入结果，请刷新列表核对，勿重复提交。" }
}

/// Account names remain available without authentication. The caller must
/// verify the person before supplying a new, fixed authorization deadline.
public final class LocalVaultStore: VaultStore, @unchecked Sendable {
    private struct Grant {
        let id: UUID
        let until: ContinuousClock.Instant
        let keys: LocalVaultKeys
    }

    private static let locked = Problem("密码授权已失效，请重新验证。")
    private static let missing = Problem("本机密码库文件已丢失。请先恢复原文件，未创建新库。")
    private let directory: URL
    private let security: VaultSecurity
    private let gate = NSLock()
    // Only this small state and the atomic rename run under gate. In particular
    // lock() must be able to invalidate a pending SecItemCopyMatching immediately.
    private var grant: Grant?
    private var pending: UUID?
    private var unlocking = false
    private var observedFile = false
    private var expiry: Task<Void, Never>?

    public convenience init(directory: URL) {
        self.init(directory: directory, security: .system)
    }

    init(directory: URL, security: VaultSecurity) {
        self.directory = directory
        self.security = security
    }

    deinit { expiry?.cancel() }

    /// A missing, previously observed file or an unsafe path must never cause
    /// the application to select the legacy store as if this were a fresh run.
    public var exists: Bool {
        do {
            let found = try LocalVaultStoreFiles(directory: directory)?.exists() ?? false
            try observe(found)
            return found
        } catch {
            gate.withLock { observedFile = true }
            return true
        }
    }

    private func observe(_ present: Bool) throws {
        try gate.withLock {
            if present { observedFile = true }
            else if observedFile { throw Self.missing }
        }
    }

    private func revoke() {
        expiry?.cancel()
        expiry = nil
        grant = nil
        pending = nil
    }

    public func lock() { gate.withLock { revoke() } }

    public var isUnlocked: Bool {
        gate.withLock {
            guard let grant else { return false }
            guard ContinuousClock.now < grant.until else { revoke(); return false }
            return true
        }
    }

    private func authorized<T>(_ id: UUID? = nil, _ body: (Grant) throws -> T) throws -> T {
        try gate.withLock {
            guard let grant, id == nil || id == grant.id, !Task.isCancelled,
                  ContinuousClock.now < grant.until else { throw Self.locked }
            return try body(grant)
        }
    }

    func indexKey() throws -> SymmetricKey { try authorized { $0.keys.index } }

    public func unlock(until requested: ContinuousClock.Instant) throws {
        let id = UUID()
        let (cached, until) = try gate.withLock {
            let now = ContinuousClock.now
            guard !unlocking, !Task.isCancelled, now < requested else { throw Self.locked }
            let reusable = grant.flatMap { now < $0.until ? $0 : nil }
            // Reusing a cached key can shorten but never renew its grant.
            let deadline = min(requested, reusable?.until ?? now.advanced(by: .seconds(600)))
            revoke()
            unlocking = true
            pending = id
            return (reusable?.keys, deadline)
        }
        defer { gate.withLock { pending = nil; unlocking = false } }
        func check() throws {
            guard gate.withLock({ pending == id }), !Task.isCancelled, ContinuousClock.now < until
            else { throw Self.locked }
        }
        try check()
        guard let disk = try LocalVaultStoreFiles(directory: directory, create: true) else { throw Self.missing }
        let exists = try disk.exists()
        try observe(exists)
        let keys = try cached ?? loadKeys(disk, create: !exists, check: check)
        try check()
        try disk.locked(writing: false) {
            let image = try disk.read()
            try observe(image != nil)
            // The keyed tag covers all ciphertext, revisions and metadata,
            // including an empty vault. No password must be opened to verify it.
            _ = try LocalVaultRecords(image: image, keys: keys)
        }
        try gate.withLock {
            guard pending == id, !Task.isCancelled, ContinuousClock.now < until else { throw Self.locked }
            grant = Grant(id: id, until: until, keys: keys)
            expiry = Task.detached { [weak self] in
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        gate.withLock { if grant?.id == id { revoke() } }
    }

    private func loadKeys(_ disk: LocalVaultStoreFiles, create: Bool, check: () throws -> Void) throws -> LocalVaultKeys {
        // This local macOS generic password uses the system's default access
        // controls and never shares a service or account with legacy records.
        let query: VaultSecurity.Fields = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.twinsync.local.vault-key",
            kSecAttrAccount as String: "master-v2",
            kSecUseDataProtectionKeychain as String: false
        ]
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        try check()
        let (status, value) = security.copy(request)
        try check()
        if status == errSecSuccess {
            guard let data = value as? Data, data.count == 32 else { throw VaultError.invalidMetadata }
            return LocalVaultKeys(master: SymmetricKey(data: data))
        }
        guard status == errSecItemNotFound else { throw VaultError.keychain(status) }
        guard create else { throw Problem("系统钥匙串缺少本机密码库的密钥，已保留原文件。") }
        return try disk.locked(writing: true) {
            let appeared = try disk.exists()
            try observe(appeared)
            guard !appeared else { throw VaultError.invalidMetadata }
            let master = SymmetricKey(size: .bits256)
            var add = query
            add[kSecAttrLabel as String] = "TwinSync · 本机密码库"
            add[kSecValueData as String] = master.withUnsafeBytes { Data($0) }
            try check()
            let status = security.add(add)
            try check()
            guard status == errSecSuccess else { throw VaultError.keychain(status) }
            return LocalVaultKeys(master: master)
        }
    }

    func metadata() throws -> [VaultItem] {
        guard let disk = try LocalVaultStoreFiles(directory: directory) else { try observe(false); return [] }
        return try disk.locked(writing: false) {
            try observe(disk.exists())
            let image = try disk.read()
            try observe(image != nil)
            let keys = try? authorized { $0.keys }
            return try LocalVaultRecords(image: image, keys: keys).metadata()
        }
    }

    func secret(for item: VaultItem) throws -> Data {
        try access(writing: false) { try $0.secret(for: item) }
    }

    func secrets(for items: [VaultItem]) throws -> [String: Data] {
        guard !items.isEmpty else { return [:] }
        return try access(writing: false) { try $0.secrets(for: items) }
    }

    public func initialize(_ entries: [(VaultItem, Data)], index: PrivateIndex = PrivateIndex()) throws {
        try access(writing: true, initialize: true) { records in
            for (item, password) in entries { try records.insert(item, password: password) }
            try records.saveIndex(index)
        }
    }

    public func loadIndex() throws -> PrivateIndex {
        try access(writing: false) { try $0.loadIndex() }
    }

    public func saveIndex(_ index: PrivateIndex) throws {
        try access(writing: true) { try $0.saveIndex(index) }
    }

    func insert(_ item: VaultItem, password: Data) throws {
        try batch { try $0.insert(item, password: password) }
    }

    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws {
        try batch { try $0.replace(old, with: item, password: password) }
    }

    func remove(_ item: VaultItem) throws { try batch { try $0.remove(item) } }

    /// One immutable file image per export. Every row read and the final
    /// result are checked against the original authorization deadline.
    func readSnapshot<T>(_ body: (VaultStore) throws -> T) throws -> T {
        try access(writing: false, body)
    }

    /// Reuse one authenticated snapshot for a CSV import or conflict batch.
    /// A thrown error, cancellation or lock discards the unpublished changes.
    func batch<T>(_ body: (VaultStore) throws -> T) throws -> T {
        try access(writing: true) { try body($0) }
    }

    /// Publish an account change and its source/reminder update together.
    func transaction<T>(_ body: (VaultStore, inout PrivateIndex) throws -> T) throws -> T {
        try access(writing: true) { records in
            let original = try records.loadIndex()
            var index = original
            let result = try body(records, &index)
            if index != original { try records.saveIndex(index) }
            return result
        }
    }

    private func access<T>(writing: Bool, initialize: Bool = false,
                           _ body: (LocalVaultRecords) throws -> T) throws -> T {
        let session = try authorized { $0 }
        guard let disk = try LocalVaultStoreFiles(directory: directory) else { throw Self.missing }
        var published = false
        do {
            return try disk.locked(writing: writing) {
                try observe(disk.exists())
                let image = try disk.read()
                try observe(image != nil)
                guard !initialize || image == nil else { throw VaultError.duplicate }
                let records = try LocalVaultRecords(image: image, keys: session.keys) { [weak self, id = session.id] in
                    guard let self else { throw Self.locked }
                    try self.authorized(id) { _ in }
                }
                defer { records.close() }
                try authorized(session.id) { _ in }
                let result = try body(records)
                try authorized(session.id) { _ in }
                if writing && (initialize || records.changed) {
                    let bytes = try records.encode()
                    try disk.publish(bytes, replacing: image) { rename in
                        try authorized(session.id) { _ in
                            try rename()
                            published = true
                            observedFile = true
                        }
                    }
                }
                return result
            }
        } catch {
            if published {
                gate.withLock { if grant?.id == session.id { revoke() } }
                throw UnconfirmedVaultWrite()
            }
            throw error
        }
    }
}

private struct LocalVaultKeys {
    let password: SymmetricKey
    let manifest: SymmetricKey
    let index: SymmetricKey

    init(master: SymmetricKey) {
        func key(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master,
                                   info: Data("app.twinsync.local.vault.v2.\(purpose)".utf8),
                                   outputByteCount: 32)
        }
        password = key("password")
        manifest = key("manifest")
        index = key("private-index")
    }
}

/// A transaction contains only metadata and sealed boxes. Even when importing
/// thousands of items, only overlapping accounts need password decryption.
private final class LocalVaultRecords: VaultStore {
    private struct Row: Codable {
        let id: String
        let origin: String
        let username: String
        let sealed: Data

        func item() throws -> VaultItem {
            guard (29...16_412).contains(sealed.count),
                  let item = try? VaultItem(origin: origin, username: username, id: id),
                  item.origin.utf8.elementsEqual(origin.utf8) else { throw VaultError.invalidMetadata }
            return item
        }
    }

    private struct Manifest: Codable {
        let rows: [Row]
        let index: Data
    }

    private static let indexBinding = Data("TwinSync-v2/private-index".utf8)
    private var sealedIndex: Data?
    private static let header = Data("TwinSync vault v2\n".utf8)
    private var keys: LocalVaultKeys?
    private var check: (() throws -> Void)?
    private var rows: [String: (VaultItem, Row)] = [:]
    private var revisions = Set<UUID>()
    private(set) var changed = false

    init(image: LocalVaultStoreFiles.Image?, keys: LocalVaultKeys?, check: @escaping () throws -> Void = {}) throws {
        self.keys = keys
        self.check = check
        guard let image else { return }
        let file = image.bytes
        // This public checksum catches accidental damage while locked. It covers
        // the encrypted file, never the plaintext passwords. Only the independent
        // keyed tag below can establish authenticity before returning any secret.
        guard file.count > Self.header.count + 64, file.starts(with: Self.header),
              file.suffix(32).elementsEqual(SHA256.hash(data: file.dropLast(32)))
        else { throw VaultError.invalidMetadata }
        let signed = file.dropLast(64)
        if let keys {
            guard HMAC<SHA256>.isValidAuthenticationCode(file.dropLast(32).suffix(32),
                                                         authenticating: signed, using: keys.manifest)
            else { throw VaultError.invalidMetadata }
        }
        guard let decoded = try? JSONDecoder().decode(Manifest.self, from: signed.dropFirst(Self.header.count)),
              decoded.index.count > 28 else { throw VaultError.invalidMetadata }
        sealedIndex = decoded.index
        rows.reserveCapacity(decoded.rows.count)
        for row in decoded.rows {
            let item = try row.item()
            guard let revision = UUID(uuidString: row.id), revisions.insert(revision).inserted,
                  rows.updateValue((item, row), forKey: item.account) == nil else { throw VaultError.invalidMetadata }
        }
    }

    func close() {
        keys = nil
        check = nil
    }

    private func authorized() throws -> LocalVaultKeys {
        guard let keys, let check else { throw VaultError.invalidMetadata }
        try check()
        return keys
    }

    func encode() throws -> Data {
        let keys = try authorized()
        if sealedIndex == nil { try saveIndex(PrivateIndex()) }
        guard let sealedIndex else { throw VaultError.invalidMetadata }
        let manifest = Manifest(rows: rows.values.map { $0.1 }, index: sealedIndex)
        var file = Self.header
        file.append(try JSONEncoder().encode(manifest))
        file.append(contentsOf: HMAC<SHA256>.authenticationCode(for: file, using: keys.manifest))
        file.append(contentsOf: SHA256.hash(data: file))
        return file
    }

    func loadIndex() throws -> PrivateIndex {
        let keys = try authorized()
        guard let sealedIndex else { return PrivateIndex() }
        guard let box = try? AES.GCM.SealedBox(combined: sealedIndex),
              let bytes = try? AES.GCM.open(box, using: keys.index, authenticating: Self.indexBinding),
              let index = try? JSONDecoder().decode(PrivateIndex.self, from: bytes)
        else { throw VaultError.invalidMetadata }
        return index
    }

    func saveIndex(_ index: PrivateIndex) throws {
        let keys = try authorized()
        let bytes = try JSONEncoder().encode(index)
        guard let sealed = try AES.GCM.seal(bytes, using: keys.index, authenticating: Self.indexBinding).combined
        else { throw VaultError.invalidMetadata }
        sealedIndex = sealed
        changed = true
    }

    func metadata() -> [VaultItem] { rows.values.map { $0.0 } }

    private static func binding(_ item: VaultItem) -> Data {
        // NUL cannot occur inside any of the validated fields.
        Data("TwinSync-v2\0\(item.id)\0\(item.origin)\0\(item.username)".utf8)
    }

    private func current(_ item: VaultItem) throws -> Row {
        guard let (saved, row) = rows[item.account], saved.id == item.id,
              saved.origin == item.origin, saved.username.utf8.elementsEqual(item.username.utf8)
        else { throw VaultError.notFound }
        return row
    }

    func secret(for item: VaultItem) throws -> Data {
        let keys = try authorized()
        let row = try current(item)
        guard let box = try? AES.GCM.SealedBox(combined: row.sealed),
              let bytes = try? AES.GCM.open(box, using: keys.password, authenticating: Self.binding(item)),
              let password = String(data: bytes, encoding: .utf8), Vault.validPassword(password)
        else { throw VaultError.invalidMetadata }
        _ = try authorized()
        return bytes
    }

    private func seal(_ item: VaultItem, _ bytes: Data) throws -> Row {
        let keys = try authorized()
        guard let revision = UUID(uuidString: item.id), !revisions.contains(revision)
        else { throw VaultError.invalidMetadata }
        guard let password = String(data: bytes, encoding: .utf8), Vault.validPassword(password)
        else { throw VaultError.invalidPassword }
        guard let sealed = try AES.GCM.seal(bytes, using: keys.password, authenticating: Self.binding(item)).combined
        else { throw VaultError.invalidMetadata }
        revisions.insert(revision)
        return Row(id: item.id, origin: item.origin, username: item.username, sealed: sealed)
    }

    func insert(_ item: VaultItem, password: Data) throws {
        let account = item.account
        guard rows[account] == nil else { throw VaultError.duplicate }
        let row = try seal(item, password)
        rows[account] = (item, row)
        changed = true
    }

    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws {
        _ = try current(old)
        let account = item.account
        guard old.account == account || rows[account] == nil else { throw VaultError.duplicate }
        let row = try seal(item, password)
        rows.removeValue(forKey: old.account)
        rows[account] = (item, row)
        changed = true
    }

    func remove(_ item: VaultItem) throws {
        _ = try authorized()
        _ = try current(item)
        rows.removeValue(forKey: item.account)
        changed = true
    }
}
