import CryptoKit
import Darwin
import Foundation
import Security

/// Safe to use for a list or a picker. A credential's password is never part of this value.
/// IDs identify revisions. A stale selection cannot edit or delete a replacement entry.
public struct VaultItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let origin: String
    public let username: String

    /// Stable across password changes. Use this value for source tracking, never for authorization.
    public var sourceKey: String { account }

    init(origin: String, username: String, id: String = UUID().uuidString) throws {
        let origin = try Vault.normalizedOrigin(for: origin)
        // Some legitimate exports contain password-only entries with no username.
        guard username.utf8.count <= 4096,
              !username.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw VaultError.invalidUsername }
        self.id = id
        self.origin = origin
        self.username = username
    }

    /// A bounded, stable primary key for kSecAttrAccount. Hashes metadata only.
    /// Usernames (including their case, whitespace and Unicode spelling) are byte-exact.
    var account: String {
        var data = Data(origin.utf8)
        data.append(0)
        data.append(contentsOf: username.utf8)
        return "v1-" + Data(SHA256.hash(data: data)).base64EncodedString()
    }
}

public enum VaultError: LocalizedError, Equatable, Sendable {
    case invalidOrigin, insecureOrigin, invalidUsername, invalidPassword, invalidLength
    case duplicate, notFound, invalidMetadata, keychain(OSStatus), randomUnavailable
    case invalidUTF8, invalidCSV, invalidHeader, tooLarge
    case invalidConflict, emptySelection, exportNeedsBatches, incompatibleField

    public var errorDescription: String? {
        switch self {
        case .invalidOrigin: return "请输入有效的 HTTP 或 HTTPS 网址，网址中不能包含登录信息。"
        case .insecureOrigin: return "仅允许在 HTTPS 网页上使用密码。HTTP 记录仅可手动管理。"
        case .invalidUsername: return "用户名含控制字符或超过 4096 字节。"
        case .invalidPassword: return "密码不能为空、含空字符或超过 16 KiB。"
        case .invalidLength: return "密码长度应为 12 到 128 个字符。"
        case .duplicate: return "此站点已有相同用户名。请编辑已有记录，或使用其他用户名。"
        case .notFound: return "这条记录已更改或已删除。请刷新后重试。"
        case .invalidMetadata: return "无法确认密码记录的归属或版本，已停止操作。"
        case .keychain(errSecUserCanceled): return "已取消钥匙串授权。"
        case .keychain(errSecInteractionNotAllowed), .keychain(errSecAuthFailed):
            return "钥匙串未解锁或未授权访问。请解锁后重试。"
        case .keychain(let status): return "系统钥匙串操作失败（\(status)）。"
        case .randomUnavailable: return "无法获取系统随机数，请稍后重试。"
        case .invalidUTF8: return "文件必须使用 UTF-8 编码。请从浏览器重新导出。"
        case .invalidCSV: return "CSV 格式有误。请检查引号和分隔符，或从浏览器重新导出。"
        case .invalidHeader: return "请使用含 url、username、password 三列的浏览器密码 CSV。"
        case .tooLarge: return "每次最多导入 16 MiB、50,000 行和 128 列。"
        case .invalidConflict: return "导入文件或冲突记录已变更。请重新预览，再选择要使用的记录。"
        case .emptySelection: return "请至少选择一条要导出的记录。"
        case .exportNeedsBatches: return "所选内容超过单文件导入上限。请分批导出。"
        case .incompatibleField: return "有记录超出 Chromium 导入限制（用户名和密码各 1000 字节、网址 2048 字节）。未截断或导出。"
        }
    }
}

/// The GUI is responsible for authorizing each sensitive operation before calling this
/// synchronous API. Do keychain work off the main thread. No browser store is queried.
public final class Vault: @unchecked Sendable {
    public static let maxCSVBytes = 16 * 1024 * 1024

    private let store: VaultStore
    private let lock = NSLock()
    // Ephemeral, local to this Vault. A report contains neither plaintext nor an
    // unkeyed verifier for the source file. Re-opening the app invalidates old reports.
    private let importKey: SymmetricKey

    public convenience init() { self.init(store: LegacyVaultReader()) }

    public static func inMemory() -> Vault { Vault(store: MemoryVaultStore()) }

    init(store: VaultStore, importKey: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.store = store
        self.importKey = importKey
    }

    /// Use one revision-checked snapshot for the credential and its browser
    /// associations. The temporary view accepts previews of this Vault only.
    public func withLocalTransaction<T>(_ change: (Vault, inout PrivateIndex) throws -> T) throws -> T {
        guard let local = store as? LocalVaultStore else { throw VaultError.invalidMetadata }
        return try lock.withLock {
            try local.transaction { staging, index in
                let view = Vault(store: staging, importKey: importKey)
                return try change(view, &index)
            }
        }
    }

    /// Origins have no path, query or fragment. Keep subdomains, non-default ports
    /// and trailing dots distinct. Refuse ambiguous authorities instead of widening a match.
    public static func normalizedOrigin(for input: String) throws -> String {
        guard input.utf8.count <= 65_536,
              !input.contains("\\"),
              !input.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: input),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              parts.user == nil, parts.password == nil,
              let rawHost = parts.url?.host(percentEncoded: true), !rawHost.isEmpty
        else { throw VaultError.invalidOrigin }

        let prefix = scheme + "://"
        let authority = input.dropFirst(prefix.count).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard input.prefix(prefix.count).lowercased() == prefix,
              !authority.isEmpty, !authority.contains("%"), !authority.hasSuffix(":"),
              // An integer-overflowing port can be reported as nil by URLComponents.
              parts.port != nil || !authority.contains(":") || authority.hasSuffix("]"),
              !authority.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
        else { throw VaultError.invalidOrigin }

        let host = try canonicalHost(rawHost.lowercased())
        if let port = parts.port {
            guard (1...65_535).contains(port) else { throw VaultError.invalidOrigin }
            if port != (scheme == "https" ? 443 : 80) { return "\(prefix)\(host):\(port)" }
        }
        return prefix + host
    }

    /// Use this stricter predicate for browser requests. HTTP entries are retained
    /// purely for deliberate manual maintenance and file-to-file migration.
    public static func normalizedSecureOrigin(for input: String) throws -> String {
        let origin = try normalizedOrigin(for: input)
        guard origin.hasPrefix("https://") else { throw VaultError.insecureOrigin }
        return origin
    }

    private static func canonicalHost(_ host: String) throws -> String {
        if host.contains(":") {
            // URL.host(percentEncoded:) omits square brackets around an IPv6 literal.
            let literal = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            var address = in6_addr()
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, literal, &address) == 1,
                  inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil
            else { throw VaultError.invalidOrigin }
            let ascii = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return "[" + String(decoding: ascii, as: UTF8.self) + "]"
        }
        let body = host.hasSuffix(".") ? host.dropLast() : host[...]
        let labels = body.split(separator: ".", omittingEmptySubsequences: false)
        guard !body.isEmpty, body.utf8.count <= 253, labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }) else { throw VaultError.invalidOrigin }
        if let last = labels.last, last.allSatisfy(\.isNumber) ||
            (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)) {
            // Do not accept short, hexadecimal or octal IPv4 aliases.
            guard labels.count == 4, labels.allSatisfy({ label in
                guard let byte = UInt8(label) else { return false }
                return label == String(byte)
            }) else { throw VaultError.invalidOrigin }
        }
        return host
    }

    public static func generatePassword(length: Int = 24) throws -> String {
        guard (12...128).contains(length) else { throw VaultError.invalidLength }
        // Exactly 64 possible characters, so the low six bits are uniform.
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789!#$%+-=?".utf8)
        var bytes = [UInt8](repeating: 0, count: length)
        while true {
            let status = bytes.withUnsafeMutableBytes { buffer in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            guard status == errSecSuccess else { throw VaultError.randomUnavailable }
            var groups = 0
            for index in bytes.indices {
                let position = Int(bytes[index] & 63)
                groups |= position < 24 ? 1 : position < 48 ? 2 : position < 56 ? 4 : 8
                bytes[index] = alphabet[position]
            }
            if groups == 15 { return String(decoding: bytes, as: UTF8.self) }
        }
    }

    public func list(origin: String? = nil) throws -> [VaultItem] {
        let target = try origin.map { try Self.normalizedOrigin(for: $0) }
        let items = try lock.withLock { try store.metadata() }
        return items.filter { target == nil || $0.origin == target }.sorted(by: Self.ordered)
    }

    public func password(for id: String) throws -> String {
        try lock.withLock {
            let data = try store.secret(for: find(id))
            guard let value = String(data: data, encoding: .utf8), Self.validPassword(value)
            else { throw VaultError.invalidMetadata }
            return value
        }
    }

    /// A user selected this exact site and username before authentication.
    /// Check all three attributes in the same read, including for browser fill.
    public func password(for item: VaultItem) throws -> String {
        try lock.withLock {
            guard UUID(uuidString: item.id) != nil else { throw VaultError.invalidMetadata }
            let bytes = try store.secret(for: item)
            guard let value = String(data: bytes, encoding: .utf8), Self.validPassword(value)
            else { throw VaultError.invalidMetadata }
            return value
        }
    }

    @discardableResult
    public func add(origin: String, username: String, password: String) throws -> VaultItem {
        guard Self.validPassword(password) else { throw VaultError.invalidPassword }
        let item = try VaultItem(origin: origin, username: username)
        try lock.withLock { try store.insert(item, password: Data(password.utf8)) }
        return item
    }

    @discardableResult
    public func update(id: String, origin: String, username: String, password: String) throws -> VaultItem {
        guard Self.validPassword(password) else { throw VaultError.invalidPassword }
        let item = try VaultItem(origin: origin, username: username)
        try lock.withLock {
            let old = try find(id)
            try store.replace(old, with: item, password: Data(password.utf8))
        }
        return item
    }

    public func delete(id: String) throws {
        try lock.withLock { try store.remove(find(id)) }
    }

    private func find(_ id: String) throws -> VaultItem {
        guard UUID(uuidString: id) != nil, let item = try store.metadata().first(where: { $0.id == id })
        else { throw VaultError.notFound }
        return item
    }

    static func validPassword(_ password: String) -> Bool {
        !password.isEmpty && password.utf8.count <= 16_384 && !password.utf8.contains(0)
    }

    /// Compare passwords exactly for callers that have authorized secret access.
    public func previewCSV(_ data: Data, excluding: Set<String> = []) throws -> VaultImportReport {
        try processCSV(data, commit: false, excluding: excluding)
    }

    /// Classify user-selected CSV bytes using local account metadata only.
    /// Existing accounts are skipped unless the user explicitly chooses a row.
    public func previewAccountsCSV(_ data: Data, excluding: Set<String> = []) throws -> VaultImportReport {
        try processCSV(data, commit: false, excluding: excluding, accountsOnly: true)
    }

    /// The UI must authorize disclosure and re-read the selected file first.
    /// Return one CSV value without reading any saved password or mutating the vault.
    public func previewConflictPassword(_ row: VaultImportRow, from data: Data,
                                        confirming preview: VaultImportReport,
                                        excluding: Set<String> = []) throws -> String {
        guard data.count <= Self.maxCSVBytes, preview.containsPreviewConflict(row, excluding: excluding),
              let ticket = row.ticket,
              HMAC<SHA256>.isValidAuthenticationCode(ticket, authenticating: data, using: importKey)
        else { throw VaultError.invalidConflict }
        let (item, bytes) = try VaultCSV(data: data, excluding: excluding).selected(row)
        return try lock.withLock {
            // An internal CSV conflict must still have no local record. For
            // existing accounts the revision must be unchanged since preview.
            let current = try store.metadata().filter { $0.account == item.account }
            guard current.count <= 1, current.first?.id == row.vaultID,
                  let value = String(data: bytes, encoding: .utf8), Self.validPassword(value)
            else { throw VaultError.invalidConflict }
            return value
        }
    }

    public func importCSV(_ data: Data, excluding: Set<String> = [],
                          confirming preview: VaultImportReport? = nil) throws -> VaultImportReport {
        try processCSV(data, commit: true, excluding: excluding,
                       accountsOnly: preview?.accountsOnly ?? false, confirming: preview)
    }

    /// Stage local CSV writes in one snapshot. The store publishes that snapshot
    /// before returning any receipt. Previews never begin a write transaction.
    private func withCSVStore<T>(writing: Bool, _ body: (VaultStore) throws -> T) throws -> T {
        try lock.withLock {
            if writing, let local = store as? LocalVaultStore { return try local.batch(body) }
            return try body(store)
        }
    }

    private func processCSV(_ data: Data, commit: Bool, excluding: Set<String>,
                            accountsOnly: Bool = false,
                            confirming preview: VaultImportReport? = nil) throws -> VaultImportReport {
        let parsed = try VaultCSV(data: data, excluding: excluding)
        let ticket = Data(HMAC<SHA256>.authenticationCode(for: data, using: importKey))
        return try withCSVStore(writing: commit) { store in
            let report = try parsed.apply(to: store, commit: commit, ticket: ticket, accountsOnly: accountsOnly, confirming: preview)
            if commit && self.store is LocalVaultStore && report.failed != 0 { throw VaultError.invalidConflict }
            return report
        }
    }

    /// Call only after the person explicitly confirms this single conflicting row.
    /// A changed file, account, vault instance or local revision requires a fresh preview.
    @discardableResult
    public func resolveConflict(_ row: VaultImportRow, from data: Data) throws -> VaultItem {
        guard row.canResolve, let ticket = row.ticket, data.count <= Self.maxCSVBytes,
              HMAC<SHA256>.isValidAuthenticationCode(ticket, authenticating: data, using: importKey)
        else { throw VaultError.invalidConflict }
        let (item, secret) = try VaultCSV(data: data).selected(row)
        try lock.withLock {
            if let id = row.vaultID {
                let old = try find(id)
                guard old.account == item.account else { throw VaultError.invalidConflict }
                try store.replace(old, with: item, password: secret)
            } else {
                // Two different passwords in the same file, with no local record.
                // A concurrent insert must be preserved, even after confirmation.
                try store.insert(item, password: secret)
            }
        }
        return item
    }

    /// Keys in the result are the CSV row numbers actually committed. Validate
    /// the file once and read only metadata, then use the same revision predicate
    /// as a single edit. A denied row stops the batch, preserving earlier
    /// successes. Failed publication of a local batch throws without a receipt.
    public func resolveConflicts(_ rows: [VaultImportRow], from data: Data,
                                 excluding: Set<String> = []) throws -> [Int: VaultItem] {
        guard !rows.isEmpty else { return [:] }
        let parsed = try VaultCSV(data: data, excluding: excluding)
        let ticket = Data(HMAC<SHA256>.authenticationCode(for: data, using: importKey))
        let selections = parsed.selected(rows, ticket: ticket)
        if store is LocalVaultStore, selections.count != rows.count { throw VaultError.invalidConflict }
        guard !selections.isEmpty else { return [:] }
        func resolve(_ store: VaultStore) throws -> [Int: VaultItem] {
            var existing: [String: VaultItem] = [:]
            var ids = Set<String>()
            for item in try store.metadata() {
                guard ids.insert(item.id).inserted,
                      existing.updateValue(item, forKey: item.account) == nil else {
                    throw VaultError.invalidMetadata
                }
            }
            var completed: [Int: VaultItem] = [:]
            for choice in selections {
                let prior = existing[choice.item.account]
                // A missing revision must still be absent. A changed or deleted
                // local credential must never be overwritten by a stale preview.
                guard prior?.id == choice.row.vaultID else { continue }
                do {
                    if let prior {
                        try store.replace(prior, with: choice.item, password: choice.password)
                    } else {
                        try store.insert(choice.item, password: choice.password)
                    }
                    completed[choice.row.id] = choice.item
                } catch VaultError.duplicate, VaultError.notFound {
                    continue // A concurrent change to this account was preserved.
                } catch {
                    break // Do not repeat a denied Keychain prompt for every row.
                }
            }
            return completed
        }
        return try withCSVStore(writing: true) { snapshot in
            let completed = try resolve(snapshot)
            if store is LocalVaultStore, completed.count != rows.count { throw VaultError.invalidConflict }
            return completed
        }
    }

    /// Explicit nil means all records. An empty or stale selection never expands to all.
    /// Plaintext bytes are returned only to the authorizing UI, with no file or logging I/O.
    public func exportCSV(for browser: VaultBrowser, ids: Set<String>?) throws -> Data {
        let files = try export(browser, ids: ids, allowBatches: false)
        guard let file = files.first else { throw VaultError.emptySelection }
        return file
    }

    public func exportCSVBatches(for browser: VaultBrowser, ids: Set<String>?) throws -> [Data] {
        try export(browser, ids: ids, allowBatches: true)
    }

    private func export(_ browser: VaultBrowser, ids: Set<String>?, allowBatches: Bool) throws -> [Data] {
        guard !(store is LegacyVaultReader) else { throw LegacyVaultReader.readOnly }
        guard ids?.isEmpty != true else { throw VaultError.emptySelection }
        func encode(_ store: VaultStore) throws -> [Data] {
            let selected = try store.metadata().filter { ids?.contains($0.id) ?? true }
            guard ids == nil || ids?.count == selected.count else { throw VaultError.notFound }
            guard !selected.isEmpty else { throw VaultError.emptySelection }
            return try VaultCSVWriter(browser: browser).encode(selected.sorted(by: Self.ordered),
                                                              from: store, allowBatches: allowBatches)
        }
        return try lock.withLock {
            if let local = store as? LocalVaultStore { return try local.readSnapshot(encode) }
            return try encode(store)
        }
    }

    private static func ordered(_ lhs: VaultItem, _ rhs: VaultItem) -> Bool {
        if lhs.origin != rhs.origin { return lhs.origin < rhs.origin }
        return lhs.username.utf8.lexicographicallyPrecedes(rhs.username.utf8)
    }
}
