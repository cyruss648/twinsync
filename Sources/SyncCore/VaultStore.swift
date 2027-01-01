import Foundation
import LocalAuthentication
import Security

/// Internal dependency boundary. The enclosing Vault serializes its calls.
protocol VaultStore: AnyObject {
    func metadata() throws -> [VaultItem]
    func secret(for item: VaultItem) throws -> Data
    func secrets(for items: [VaultItem]) throws -> [String: Data]
    func insert(_ item: VaultItem, password: Data) throws
    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws
    func remove(_ item: VaultItem) throws
}

extension VaultStore {
    /// Fall back to individual reads on stores without a bulk operation.
    func secrets(for items: [VaultItem]) throws -> [String: Data] {
        var result = [String: Data](minimumCapacity: items.count)
        for item in items { result[item.account] = try secret(for: item) }
        return result
    }
}

final class MemoryVaultStore: VaultStore {
    private var entries: [String: (item: VaultItem, secret: Data)] = [:]

    func metadata() -> [VaultItem] { entries.values.map(\.item) }

    func secret(for item: VaultItem) throws -> Data {
        guard let value = entries[item.account], value.item.id == item.id else { throw VaultError.notFound }
        return value.secret
    }

    func insert(_ item: VaultItem, password: Data) throws {
        guard entries[item.account] == nil else { throw VaultError.duplicate }
        entries[item.account] = (item, password)
    }

    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws {
        guard entries[old.account]?.item.id == old.id else { throw VaultError.notFound }
        guard old.account == item.account || entries[item.account] == nil else { throw VaultError.duplicate }
        entries.removeValue(forKey: old.account)
        entries[item.account] = (item, password)
    }

    func remove(_ item: VaultItem) throws {
        guard entries[item.account]?.item.id == item.id else { throw VaultError.notFound }
        entries.removeValue(forKey: item.account)
    }
}

/// The narrow adapter allows tests to inspect every Security request with synthetic data
/// without calling any keychain API on the computer.
struct VaultSecurity {
    typealias Fields = [String: Any]
    let copy: (Fields) -> (OSStatus, Any?)
    let add: (Fields) -> OSStatus
    let update: (Fields, Fields) -> OSStatus
    let delete: (Fields) -> OSStatus

    static var system: VaultSecurity {
        VaultSecurity(
            copy: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result)
            },
            add: { SecItemAdd($0 as CFDictionary, nil) },
            update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
            delete: { SecItemDelete($0 as CFDictionary) }
        )
    }
}

final class KeychainVaultStore: VaultStore {
    private let security: VaultSecurity
    private static let service = "app.twinsync.local.vault"
    private typealias Fields = VaultSecurity.Fields

    init(security: VaultSecurity = .system) { self.security = security }

    // A local, file-based macOS generic password with the operating system's default
    // access control. No iCloud sync, access groups or provisioning profile required.
    private var base: Fields {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecUseDataProtectionKeychain as String: false]
    }

    /// Only metadata is included here. The generic attribute is also an exact,
    /// versioned predicate for single-item queries, including updates and deletion.
    private func attributes(_ item: VaultItem) -> Fields {
        [kSecAttrAccount as String: item.account,
         kSecAttrGeneric as String: Data("1\0\(item.id)\0\(item.origin)\0\(item.username)".utf8)]
    }

    private func query(_ item: VaultItem) -> Fields {
        base.merging(attributes(item)) { _, value in value }
    }

    func metadata() throws -> [VaultItem] {
        var request = base
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        let (status, result) = security.copy(request)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let rows = result as? [Fields] else { throw VaultError.invalidMetadata }
        var ids = Set<String>()
        var accounts = Set<String>()
        return try rows.map { row in
            guard row[kSecAttrService as String] as? String == Self.service,
                  let account = row[kSecAttrAccount as String] as? String,
                  let metadata = row[kSecAttrGeneric as String] as? Data, metadata.count <= 8192,
                  let encoded = String(data: metadata, encoding: .utf8)
            else { throw VaultError.invalidMetadata }
            let parts = encoded.split(separator: "\0", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "1", UUID(uuidString: String(parts[1])) != nil,
                  let item = try? VaultItem(origin: String(parts[2]), username: String(parts[3]), id: String(parts[1])),
                  item.origin == parts[2], item.account == account,
                  ids.insert(item.id).inserted, accounts.insert(account).inserted
            else { throw VaultError.invalidMetadata }
            return item
        }
    }

    func secret(for item: VaultItem) throws -> Data {
        var request = query(item)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = security.copy(request)
        try check(status)
        guard let data = result as? Data else { throw VaultError.invalidMetadata }
        return data
    }

    /// Legacy item access controls can prompt separately even when queries
    /// share a context. Account previews and v2 setup must never enter here.
    func secrets(for items: [VaultItem]) throws -> [String: Data] {
        guard !items.isEmpty else { return [:] }
        let context = LAContext()
        context.localizedReason = "验证双栖密码库"
        var values = [String: Data](minimumCapacity: items.count)
        for item in items {
            var request = query(item)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            request[kSecUseAuthenticationContext as String] = context
            let (status, result) = security.copy(request)
            if status == errSecItemNotFound { throw VaultError.notFound }
            try check(status)
            guard let data = result as? Data else { throw VaultError.invalidMetadata }
            values[item.account] = data
        }
        return values
    }

    func insert(_ item: VaultItem, password: Data) throws {
        var request = query(item)
        request[kSecAttrLabel as String] = "TwinSync"
        request[kSecValueData as String] = password
        try check(security.add(request))
    }

    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws {
        var changes = attributes(item)
        changes[kSecValueData as String] = password
        // Never delete first. A duplicate destination or a stale version leaves both records intact.
        try check(security.update(query(old), changes))
    }

    func remove(_ item: VaultItem) throws {
        try check(security.delete(query(item)))
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw VaultError.notFound
        case errSecDuplicateItem: throw VaultError.duplicate
        default: throw VaultError.keychain(status)
        }
    }
}

/// Production code only uses v1 as an inventory and for single-item access.
/// Even a mistaken call to a write API cannot change these rollback records.
final class LegacyVaultReader: VaultStore {
    private let source: VaultStore
    init(_ source: VaultStore = KeychainVaultStore()) { self.source = source }

    func metadata() throws -> [VaultItem] { try source.metadata() }
    func secret(for item: VaultItem) throws -> Data { try source.secret(for: item) }
    func secrets(for items: [VaultItem]) throws -> [String: Data] { throw Self.readOnly }
    func insert(_ item: VaultItem, password: Data) throws { throw Self.readOnly }
    func replace(_ old: VaultItem, with item: VaultItem, password: Data) throws { throw Self.readOnly }
    func remove(_ item: VaultItem) throws { throw Self.readOnly }
    static let readOnly = Problem("旧库只支持账号浏览和单条查看，请先用完整的来源文件建立新版库。")
}
