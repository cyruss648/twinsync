import Foundation

public struct ExportComparison: Sendable {
    public let newBooks: Snapshot?
    public let newPasswords: Set<String>
    public let differing: Set<String>
    public let same: Int
    public let total: Int
    public private(set) var ambiguity: String? = nil
    public var newCount: Int { total - differing.count - same }

    /// Existing equal entries and explicit replacements are independent choices.
    /// A stale row from a different comparison can never extend the selected scope.
    public func passwordSelection(within scope: Set<String>, includeUnchanged: Bool,
                                  replacements: Set<String>) -> Set<String> {
        let initial = includeUnchanged ? scope.subtracting(differing) : newPasswords
        return initial.union(differing.intersection(replacements)).intersection(scope)
    }

    public static func bookmarks(_ outgoing: Snapshot, backup: BrowserBackupContents) throws -> ExportComparison {
        let target = try backup.bookmarks.map { try BookmarkHTML.parse($0).snapshot } ?? Snapshot(items: [])
        func normalized(_ value: Snapshot) throws -> Snapshot {
            var copy = value
            for i in copy.items.indices {
                if let url = copy.items[i].url { copy.items[i].url = try bookmarkAddress(url) }
            }
            return copy
        }
        let source = try BookmarkForest(snapshot: normalized(outgoing), name: "导出书签")
        let existing = try BookmarkForest(snapshot: normalized(target), name: "浏览器备份")
        // IDs in the target and in the library belong to different namespaces.
        let ids: [String: String]
        do {
            ids = try source.matchingIDs(candidates: existing.order, known: [:], prefix: "@out.",
                                         rejectAmbiguousFolders: true)
        } catch let issue as BookmarkMergeError {
            // Valid forests, but no safe per-folder correspondence. The GUI must
            // require explicit full-scope consent before enabling export.
            return ExportComparison(newBooks: nil, newPasswords: [], differing: [], same: 0,
                                    total: source.order.count, ambiguity: issue.message)
        }
        var included = Set<String>()
        let changed = source.order.filter { ids[$0.id]?.hasPrefix("@out.") == true }
        for mark in changed {
            var key = mark.id
            while let current = source.byID[key], included.insert(key).inserted { key = current.parent }
        }
        return ExportComparison(newBooks: Snapshot(items: outgoing.items.filter { included.contains($0.id) }),
                                newPasswords: [], differing: [], same: source.order.count - changed.count, total: source.order.count)
    }

    public static func passwords(_ ids: Set<String>, vault: Vault, backup: BrowserBackupContents) throws -> ExportComparison {
        let live = Set(try vault.list().map(\.id))
        guard !ids.isEmpty, ids.isSubset(of: live) else { throw Problem("选择已过期，请重新选择需要的账号。") }
        let records = try backup.passwords.map { try vault.previewCSV($0).rows } ?? []
        let identical = Set(records.compactMap { $0.status == .duplicate ? $0.vaultID : nil }).intersection(ids)
        let conflict = Set(records.compactMap { $0.status == .conflict ? $0.vaultID : nil }).intersection(ids)
        let unchanged = identical.subtracting(conflict)
        return ExportComparison(newBooks: nil, newPasswords: ids.subtracting(unchanged).subtracting(conflict),
                                differing: conflict, same: unchanged.count, total: ids.count)
    }
}
