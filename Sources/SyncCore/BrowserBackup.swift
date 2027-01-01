import Foundation
import CryptoKit
import Security

public enum BrowserBackupPurpose: String, Codable, CaseIterable, Sendable {
    case bookmarks, passwords, direct, restore
}

/// Only a deliberate declaration may stand in for a missing export. Valid header-only
/// files are still archived byte for byte and remain distinguishable from a declaration.
public enum BrowserBackupInput: Sendable {
    case file(Data)
    case confirmedEmpty

    fileprivate var file: Data? {
        if case let .file(data) = self { return data }
        return nil
    }
}

public struct BrowserBackupCounts: Equatable, Sendable {
    public let bookmarkCount: Int
    public let folderCount: Int
    /// All nonempty CSV records, including duplicates and unsupported logins.
    public let passwordCount: Int
    public let skippedBookmarks: Int
    public let invalidPasswords: Int
}

public struct BrowserBackup: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let target: VaultBrowser
    public let profile: String?
    public let purpose: BrowserBackupPurpose
    public let bookmarkCount: Int
    public let folderCount: Int
    public let passwordCount: Int
    public let skippedBookmarks: Int
    public let invalidPasswords: Int
    /// True only when the user declared an empty library and supplied no file.
    public let bookmarksEmpty: Bool
    public let passwordsEmpty: Bool
}

public struct BrowserBackupContents: Equatable, Sendable {
    public let metadata: BrowserBackup
    public let bookmarks: Data?
    public let passwords: Data?
}

public struct BrowserBackupStore: Sendable {
    private let directory: URL
    private let keyProvider: @Sendable (Bool) throws -> SymmetricKey
    private static let lock = NSLock()

    /// The caller owns the app support directory and the interactive unlock step.
    /// Backup files are placed in its private BrowserBackups child directory.
    public init(directory: URL, testKey: SymmetricKey? = nil) {
        self.directory = directory
        keyProvider = { create in
            if let testKey { return testKey }
            return try Self.localKey(create: create, security: .system)
        }
    }

    init(directory: URL, keyProvider: @escaping @Sendable (Bool) throws -> SymmetricKey) {
        self.directory = directory
        self.keyProvider = keyProvider
    }

    /// A process-local reference to the exact authenticated ciphertext. A
    /// password ticket must not retain a key provider or any original files.
    struct PasswordProof: Sendable {
        fileprivate let directory: URL
        fileprivate let id: UUID
        fileprivate let digest: Data

        func verify(_ backup: BrowserBackup) throws {
            try BrowserBackupStore.lock.withLock {
                guard backup.id == id, backup.purpose == .passwords,
                      let files = try BrowserBackupFiles(directory: directory, create: false),
                      try Data(SHA256.hash(data: files.read(id))) == digest else {
                    throw Problem("备份无法验证，已取消写回。")
                }
            }
        }
    }

    public static func validate(bookmarks: BrowserBackupInput, passwords: BrowserBackupInput) throws -> BrowserBackupCounts {
        var links = 0, folders = 0, skipped = 0, total = 0, invalid = 0
        if let data = bookmarks.file {
            guard !data.isEmpty, let parsed = try? BookmarkHTML.parse(data) else {
                throw Problem("无法核对书签备份。请选择目标浏览器刚刚导出的完整书签 HTML 文件。")
            }
            folders = parsed.snapshot.items.lazy.filter(\.folder).count
            links = parsed.snapshot.items.count - folders
            skipped = parsed.skipped
        }
        if let data = passwords.file {
            guard !data.isEmpty, let report = try? Vault.inMemory().previewCSV(data) else {
                throw Problem("无法核对密码备份。请选择目标浏览器刚刚导出的完整密码 CSV 文件。")
            }
            total = report.total
            invalid = report.invalid
        }
        return BrowserBackupCounts(bookmarkCount: links, folderCount: folders, passwordCount: total,
                                   skippedBookmarks: skipped, invalidPasswords: invalid)
    }

    public func create(target: VaultBrowser, profile: String? = nil, purpose: BrowserBackupPurpose,
                       bookmarks: BrowserBackupInput, passwords: BrowserBackupInput) throws -> BrowserBackup {
        try createVerified(target: target, profile: profile, purpose: purpose,
                           bookmarks: bookmarks, passwords: passwords).contents.metadata
    }

    func createVerified(target: VaultBrowser, profile: String?, purpose: BrowserBackupPurpose,
                        bookmarks: BrowserBackupInput, passwords: BrowserBackupInput) throws
        -> (contents: BrowserBackupContents, proof: PasswordProof?) {
        let counts = try Self.validate(bookmarks: bookmarks, passwords: passwords)
        let alias = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard alias.utf8.count <= 256, alias.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem("配置别名过长或包含控制字符，请缩短后重试。")
        }
        return try Self.lock.withLock {
            guard let files = try BrowserBackupFiles(directory: directory, create: true) else {
                throw Problem("无法创建本机备份目录。")
            }
            let existing = try files.entries()
            let empty = existing.ids.isEmpty && existing.malformed == 0
            let key = try key(create: empty)
            // A damaged entry must not strand a healthy recovery point. At least
            // one authentic backup must corroborate the key in a nonempty store.
            if !empty && !existing.ids.contains(where: { (try? Self.archive($0, files: files, key: key)) != nil }) {
                throw Problem("没有可用本机密钥验证的历史备份。请检查原钥匙串和备份目录，已停止回写。")
            }
            let record = BrowserBackup(
                id: UUID(), date: Date(), target: target, profile: alias.isEmpty ? nil : alias, purpose: purpose,
                bookmarkCount: counts.bookmarkCount, folderCount: counts.folderCount, passwordCount: counts.passwordCount,
                skippedBookmarks: counts.skippedBookmarks, invalidPasswords: counts.invalidPasswords,
                bookmarksEmpty: bookmarks.file == nil, passwordsEmpty: passwords.file == nil
            )
            let contents = BrowserBackupContents(metadata: record, bookmarks: bookmarks.file, passwords: passwords.file)
            let encrypted = try BrowserBackupArchive.seal(contents, key: key)
            try files.write(encrypted, id: record.id) {
                // Re-open the final path. Compare the original bytes, including fields the
                // application cannot represent, before the caller may continue a write-back.
                let persisted = try files.read(record.id)
                guard persisted == encrypted,
                      try BrowserBackupArchive(persisted, id: record.id, key: key).open(key: key) == contents else {
                    throw Problem("备份回读与原件不一致，已停止回写。")
                }
            }
            let proof = purpose == .passwords
                ? PasswordProof(directory: directory, id: record.id, digest: Data(SHA256.hash(data: encrypted)))
                : nil
            return (contents, proof)
        }
    }

    /// Strict callers may only accept a complete history.
    public func list() throws -> [BrowserBackup] {
        let result = try inventory()
        guard result.unavailable == 0 else { throw Problem("部分本机备份无法验证，未能读取完整历史。") }
        return result.available
    }

    /// Only the authenticated metadata is decrypted. Unreadable entries stay on
    /// disk and expose neither a filename nor unauthenticated metadata to the UI.
    public func inventory() throws -> (available: [BrowserBackup], unavailable: Int) {
        try Self.lock.withLock {
            guard let files = try BrowserBackupFiles(directory: directory, create: false) else { return ([], 0) }
            let entries = try files.entries()
            guard !entries.ids.isEmpty else { return ([], entries.malformed) }
            let key = try key(create: false)
            let available = entries.ids.compactMap { try? Self.archive($0, files: files, key: key).metadata }
                .sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date }
            return (available, entries.malformed + entries.ids.count - available.count)
        }
    }

    public func read(_ id: UUID) throws -> BrowserBackupContents {
        try Self.lock.withLock {
            let files = try existingDirectory()
            let key = try key(create: false)
            return try Self.archive(id, files: files, key: key).open(key: key)
        }
    }

    public func delete(_ id: UUID) throws {
        try Self.lock.withLock {
            let files = try existingDirectory()
            let key = try key(create: false)
            try files.delete(id) { data in
                _ = try BrowserBackupArchive(data, id: id, key: key)
            }
        }
    }

    private func existingDirectory() throws -> BrowserBackupFiles {
        guard let files = try BrowserBackupFiles(directory: directory, create: false) else {
            throw Problem("找不到所选的本机备份。")
        }
        return files
    }

    private static func archive(_ id: UUID, files: BrowserBackupFiles, key: SymmetricKey) throws -> BrowserBackupArchive {
        try BrowserBackupArchive(files.read(id), id: id, key: key)
    }

    private func key(create: Bool) throws -> SymmetricKey {
        let value = try keyProvider(create)
        guard value.bitCount == 256 else { throw Problem("备份密钥长度无效。") }
        return value
    }

    /// Use the local macOS file keychain. There is no synchronizable attribute,
    /// shared access group, iCloud fallback or disk copy of the wrapping key.
    static func localKey(create: Bool, security: VaultSecurity) throws -> SymmetricKey {
        let query: VaultSecurity.Fields = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.twinsync.local.backups",
            kSecAttrAccount as String: "browser-backup-v1",
            kSecUseDataProtectionKeychain as String: false
        ]
        var find = query
        find[kSecReturnData as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = security.copy(find)
        if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard create, status == errSecItemNotFound else {
            throw Problem("无法从本机钥匙串获取备份密钥。请在创建备份的 Mac 上解锁原钥匙串。")
        }
        let generated = SymmetricKey(size: .bits256)
        var add = query
        add[kSecValueData as String] = generated.withUnsafeBytes { Data($0) }
        add[kSecAttrLabel as String] = "TwinSync · 浏览器备份"
        let added = security.add(add)
        guard added == errSecSuccess || added == errSecDuplicateItem else {
            throw Problem("系统钥匙串未能保存本机备份密钥，已停止回写。")
        }
        let stored = try localKey(create: false, security: security)
        guard added != errSecSuccess || stored == generated else {
            throw Problem("系统钥匙串中的备份密钥无法核实，已停止回写。")
        }
        return stored
    }
}
