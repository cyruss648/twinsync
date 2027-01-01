import Foundation

extension Vault {
    public convenience init(localStore: LocalVaultStore) { self.init(store: localStore) }
}

/// A replacement built from an explicitly chosen browser export. Legacy
/// credentials are inventoried by revision only, never read or modified.
public struct VaultUpgrade: Sendable {
    public let missing: [VaultItem]
    public let requiredChoices: Set<String>
    public let covered: Int
    private let original: [VaultItem]
    private let preview: VaultImportReport

    public init(legacy: [VaultItem], preview: VaultImportReport) {
        self.original = legacy
        self.preview = preview
        var revisions = Set<String>()
        var conflicts = Set<String>()
        for row in preview.rows {
            guard let revision = row.vaultID, let key = row.sourceKey,
                  row.status == .existing || row.status == .conflict else { continue }
            revisions.insert(revision)
            if row.status == .conflict { conflicts.insert(key) }
        }
        missing = legacy.filter { !revisions.contains($0.id) }
        covered = legacy.count - missing.count
        requiredChoices = conflicts
    }

    public func canInstall(choices: [String: Int]) -> Bool {
        guard preview.accountsOnly, !original.isEmpty, missing.isEmpty,
              requiredChoices.isSubset(of: choices.keys) else { return false }
        let applicable = preview.rows.filter { row in
            row.status == .conflict && row.canResolve && row.sourceKey.flatMap { choices[$0] } == row.id
        }
        return applicable.count == choices.count
    }

    public struct Receipt: Sendable {
        public let report: VaultImportReport
        public let resolved: Set<Int>
        public let count: Int
    }

    /// The ephemeral store gives the regular CSV parser an empty destination,
    /// so a legacy match cannot become an implicit read or write. Recheck the
    /// old inventory and use a single, non-overwriting atomic publication.
    public func install(from data: Data, source: VaultBrowser, legacy: Vault, into local: LocalVaultStore,
                        excluding: Set<String> = [], choices: [String: Int]) throws -> Receipt {
        guard canInstall(choices: choices), local.isUnlocked, !local.exists,
              try legacy.list() == original,
              try legacy.previewAccountsCSV(data, excluding: excluding) == preview
        else { throw VaultError.invalidConflict }
        let transient = MemoryVaultStore()
        let copy = Vault(store: transient)
        let report = try copy.importCSV(data, excluding: excluding)
        let selected = report.rows.filter { row in
            row.status == .conflict && row.sourceKey.flatMap { choices[$0] } == row.id
        }
        let resolved = try copy.resolveConflicts(selected, from: data, excluding: excluding)
        let accounts = transient.metadata()
        let keys = Set(accounts.map(\.sourceKey))
        guard report.failed == 0, resolved.count == choices.count,
              accounts.count == report.added + resolved.count,
              original.allSatisfy({ keys.contains($0.sourceKey) })
        else { throw VaultError.invalidConflict }
        var index = PrivateIndex()
        index.imported(report, from: source)
        index.resolved(resolved, from: source)
        let entries = try accounts.map { ($0, try transient.secret(for: $0)) }
        try Task.checkCancellation()
        guard try legacy.list() == original else { throw VaultError.invalidConflict }
        try local.initialize(entries, index: index)
        return Receipt(report: report, resolved: Set(resolved.keys), count: accounts.count)
    }
}
