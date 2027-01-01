import Foundation
import Security
import CryptoKit

/// Metadata for password write-back reminders lives separately from the bookmark
/// catalogue. No passwords are stored here, even in the encrypted envelope.
public struct PrivateIndex: Codable, Sendable, Equatable {
    /// Cached union used by the GUI's per-account filters. "direct" lists only
    /// browsers that have actually supplied or received this exact identity.
    public private(set) var origins: [String: Set<VaultBrowser>] = [:]
    public private(set) var tasks: [ReviewItem] = []
    private var direct: [String: Set<VaultBrowser>] = [:]
    // A review always identifies the browser copy. After A -> B, this lookup
    // ties the A review to the live B account until the user verifies it.
    private var owners: [UUID: String] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case origins, tasks, owners }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        direct = try container.decode([String: Set<VaultBrowser>].self, forKey: .origins)
        tasks = try container.decode([ReviewItem].self, forKey: .tasks)
        if let saved = try container.decodeIfPresent([UUID: String].self, forKey: .owners) {
            owners = saved
        } else {
            // Older records keyed the review by B but displayed A. Recover A
            // from the two original fields without accessing any secret.
            for i in tasks.indices {
                let row = tasks[i]
                guard let source = try? VaultItem(origin: row.title, username: row.detail),
                      source.sourceKey != row.key else { continue }
                let migrated = ReviewItem(target: row.target, key: source.sourceKey, action: row.action,
                                          title: row.title, detail: row.detail)
                tasks[i] = migrated
                if row.action == .edit {
                    owners[migrated.id] = row.key
                    removeDirect(row.key, browser: row.target)
                }
            }
        }
        rebuildOrigins()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(direct, forKey: .origins)
        try container.encode(tasks, forKey: .tasks)
        try container.encode(owners, forKey: .owners)
    }

    private mutating func rebuildOrigins() {
        origins = direct
        for row in tasks {
            if let owner = owners[row.id] { origins[owner, default: []].insert(row.target) }
        }
    }

    private mutating func removeDirect(_ key: String, browser: VaultBrowser) {
        direct[key]?.remove(browser)
        if direct[key]?.isEmpty == true { direct.removeValue(forKey: key) }
    }

    /// A password-only edit keeps the same account. Its source must remain
    /// eligible for normal password comparison and explicit conflict resolution.
    public func excluded(for browser: VaultBrowser) -> Set<String> {
        Set(tasks.lazy.filter { $0.target == browser && ($0.action == .delete || owners[$0.id] != nil) }.map(\.key))
    }

    public mutating func imported(_ report: VaultImportReport, from browser: VaultBrowser) {
        var live = Set<String>()
        var confirmed = Set<String>()
        var conflicts = Set<String>()
        for row in report.rows {
            // A preview-only row or a dispute within the file has no live
            // credential. Only a committed choice can establish that link.
            guard let key = row.sourceKey, row.vaultID != nil else { continue }
            switch row.status {
            case .added, .duplicate:
                confirmed.insert(key)
            case .conflict:
                // A file-only disagreement says nothing about the local secret.
                // Only resolved(_:from:) records an explicitly applied choice.
                guard !report.accountsOnly else { continue }
                conflicts.insert(key)
            case .existing, .invalid, .failed, .held:
                continue
            }
            direct[key, default: []].insert(browser)
            live.insert(key)
        }
        confirmed.subtract(conflicts)
        reactivate(live, confirmed: confirmed, from: browser)
        rebuildOrigins()
    }

    /// Recording an export is not proof that an older identity was removed.
    public mutating func record(_ item: VaultItem, target: VaultBrowser) {
        let key = item.sourceKey
        direct[key, default: []].insert(target)
        origins[key, default: []].insert(target)
    }

    /// When an account comes back, a pending deletion or rename of its browser
    /// copy becomes a password check. Only a matching import verifies the copy.
    public mutating func recreated(_ item: VaultItem) {
        reactivate([item.sourceKey])
        rebuildOrigins()
    }

    private mutating func reactivate(_ live: Set<String>, confirmed: Set<String> = [],
                                     from source: VaultBrowser? = nil) {
        guard !live.isEmpty, !tasks.isEmpty else { return }
        var pending: [ReviewItem] = []
        for row in tasks {
            guard live.contains(row.key) else { pending.append(row); continue }
            direct[row.key, default: []].insert(row.target)
            let alias = owners.removeValue(forKey: row.id)
            if row.target == source, confirmed.contains(row.key) { continue }
            if row.action == .edit && alias == nil {
                pending.append(row)
            } else {
                pending.append(ReviewItem(target: row.target, key: row.key, action: .edit,
                                          title: row.title, detail: row.detail))
            }
        }
        tasks = pending
    }

    public mutating func change(_ old: VaultItem, into current: VaultItem?, except: VaultBrowser? = nil) {
        let oldKey = old.sourceKey
        let newKey = current?.sourceKey
        var same = direct.removeValue(forKey: oldKey) ?? []
        var copies: [(target: VaultBrowser, key: String, origin: String, username: String)] = []
        var pending: [ReviewItem] = []
        for row in tasks {
            guard row.action == .edit, (owners[row.id] ?? row.key) == oldKey else {
                pending.append(row)
                continue
            }
            owners.removeValue(forKey: row.id)
            if row.key == oldKey { same.insert(row.target) }
            else { copies.append((row.target, row.key, row.title, row.detail)) }
        }
        tasks = pending
        if let newKey, newKey != oldKey { reactivate([newKey]) }
        let action: ReviewItem.Action = current == nil ? .delete : .edit
        for target in same.sorted(by: { $0.rawValue < $1.rawValue }) {
            copies.append((target, oldKey, old.origin, old.username))
        }
        for copy in copies {
            // Confirmation of a same-account password change does not imply
            // that another, earlier browser identity was also removed.
            if copy.target == except, newKey != oldKey || copy.key == oldKey {
                if let newKey { direct[newKey, default: []].insert(copy.target) }
                continue
            }
            if copy.key == newKey { direct[copy.key, default: []].insert(copy.target) }
            let row = ReviewItem(target: copy.target, key: copy.key, action: action,
                                 title: copy.origin, detail: copy.username)
            if let newKey, copy.key != newKey { owners[row.id] = newKey }
            tasks.append(row)
        }
        rebuildOrigins()
    }

    /// Conflict resolution changes only the secret. Retain prior identity
    /// reminders and rebuild the same-identity reviews in one pass per batch.
    public mutating func resolved(_ items: [Int: VaultItem], from browser: VaultBrowser) {
        guard !items.isEmpty else { return }
        var changed: [String: VaultItem] = [:]
        for item in items.values { changed[item.sourceKey] = item }
        var remaining: [ReviewItem] = []
        for row in tasks {
            guard changed[row.key] != nil else { remaining.append(row); continue }
            owners.removeValue(forKey: row.id)
            direct[row.key, default: []].insert(row.target)
        }
        tasks = remaining
        for (key, item) in changed {
            direct[key, default: []].insert(browser)
            for target in direct[key] ?? [] where target != browser {
                tasks.append(ReviewItem(target: target, key: key, action: .edit,
                                        title: item.origin, detail: item.username))
            }
        }
        rebuildOrigins()
    }

    public mutating func acknowledge(_ ids: Set<UUID>) {
        for row in tasks where ids.contains(row.id) {
            if let owner = owners.removeValue(forKey: row.id) {
                direct[owner, default: []].insert(row.target)
            } else if row.action == .delete {
                removeDirect(row.key, browser: row.target)
            }
        }
        tasks.removeAll { ids.contains($0.id) }
        rebuildOrigins()
    }
}

public struct PrivateIndexFile: Sendable {
    private let url: URL
    private let testKey: SymmetricKey?
    public init(directory: URL, testKey: SymmetricKey? = nil) {
        self.url = directory.appendingPathComponent("password-reminders.sealed")
        self.testKey = testKey
    }
    public func load() throws -> PrivateIndex {
        guard FileManager.default.fileExists(atPath: url.path) else { return PrivateIndex() }
        let key = try key(create: false)
        do {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            let plain = try AES.GCM.open(box, using: key)
            return try JSONDecoder().decode(PrivateIndex.self, from: plain)
        } catch { throw Problem("密码回写清单无法解锁，已保留原文件。") }
    }
    public func save(_ index: PrivateIndex) throws {
        let current = FileManager.default.fileExists(atPath: url.path)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(index), using: key(create: !current))
        guard let combined = sealed.combined else { throw Problem("无法保存密码回写清单。") }
        try combined.write(to: url, options: .atomic)
        guard chmod(url.path, 0o600) == 0 else { throw Problem("无法限制密码清单的文件权限。") }
    }
    private func key(create: Bool) throws -> SymmetricKey {
        if let testKey { return testKey }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.twinsync.local.reminders",
            kSecAttrAccount as String: "local-index-v1",
            kSecUseDataProtectionKeychain as String: false
        ]
        var find = query
        find[kSecReturnData as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &value)
        if status == errSecSuccess, let bytes = value as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard create && status == errSecItemNotFound else { throw Problem("无法从系统钥匙串获取回写清单的密钥。") }
        let key = SymmetricKey(size: .bits256)
        var add = query
        add[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        add[kSecAttrLabel as String] = "TwinSync · 回写清单"
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw Problem("系统钥匙串没有保存清单密钥。") }
        return key
    }
}
