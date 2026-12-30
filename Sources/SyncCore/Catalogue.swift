import Foundation
import CryptoKit

public extension Mark {
    var displayTitle: String {
        if !title.isEmpty { return title }
        return url.flatMap { URL(string: $0)?.host } ?? "未命名文件夹"
    }
}

public struct ReviewItem: Codable, Equatable, Identifiable, Sendable {
    public enum Action: String, Codable, Sendable { case delete, edit }
    public let id: UUID
    public let date: Date
    public var target: VaultBrowser
    public let key: String
    public let action: Action
    public let title: String
    public let detail: String
    // Keep the actual source records separate from the human-readable path.
    // Password reviews and older versions of the catalogue omit this field.
    fileprivate var bookmarks: [Mark]?
    fileprivate var removedBookmark: Mark?
    // Aligned with bookmarks. An HTML file or a new pairing assigns fresh IDs.
    fileprivate var bookmarkPaths: [String]?
    fileprivate var removedPath: String?
    // The first historical location is already in detail. Later exports can
    // keep the very same Mark but under a renamed or relocated ancestor.
    fileprivate var laterFolders: [String]?
    public var bookmarkVersions: [Mark] { bookmarks ?? [] }
    public func bookmarkDetail(at index: Int) -> String? {
        guard let bookmarks, bookmarks.indices.contains(index) else { return nil }
        if index == 0 { return detail }
        let saved = laterFolders.flatMap { $0.indices.contains(index - 1) ? $0[index - 1] : nil }
        let folder = saved.flatMap { $0.isEmpty ? nil : $0 } ?? "旧版本未记录此目录"
        return [folder, bookmarks[index].url].compactMap { $0 }.joined(separator: "  ·  ")
    }

    public init(target: VaultBrowser, key: String, action: Action, title: String, detail: String) {
        self.id = UUID()
        self.date = Date()
        self.target = target
        self.key = key
        self.action = action
        self.title = title
        self.detail = detail
    }
}

public struct TrashEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let title: String
    public var items: [Mark]
    var sources: [String: Set<VaultBrowser>]
    fileprivate var previous: [Mark]?
    fileprivate var duplicateSiblings: Set<Mark>?
    fileprivate var itemPaths: [String: String]?
    fileprivate var previousPaths: [String]?
    init(items: [Mark], title: String, sources: [String: Set<VaultBrowser>]) {
        self.id = UUID()
        self.date = Date()
        self.title = title
        self.items = items
        self.sources = sources
    }
}

public struct BookIndex: Sendable {
    public let byID: [String: Mark]
    public let children: [String: [Mark]]
    public let order: [Mark]
    public let folders: [Mark]
    public let links: Int
    public let sameURL: Set<String>
    public init(_ list: [Mark]) {
        byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        children = Dictionary(grouping: list, by: \.parent)
        order = list
        folders = list.filter(\.folder)
        links = order.count - folders.count
        var seen = Set<String>()
        var duplicates = Set<String>()
        for item in list {
            if let url = item.url, !seen.insert(url).inserted { duplicates.insert(url) }
        }
        sameURL = duplicates
    }
    public func path(_ parent: String) -> String {
        var parts: [String] = []
        var key = parent
        while let mark = byID[key], parts.count < 32 {
            parts.append(mark.displayTitle)
            key = mark.parent
        }
        parts.append(key == "@bar" ? "书签栏" : key == "@other" ? "其他书签" : "…")
        return parts.reversed().joined(separator: " / ")
    }
    public func includingChildren(_ ids: Set<String>) -> Set<String> {
        var result = ids
        var queue = Array(ids)
        while let id = queue.popLast() {
            for item in children[id] ?? [] where result.insert(item.id).inserted {
                queue.append(item.id)
            }
        }
        return result
    }
    public func selection(_ ids: Set<String>?, includeDescendants: Bool = true) throws -> Snapshot {
        guard let ids else { return Snapshot(items: order) }
        guard !ids.isEmpty, ids.isSubset(of: Set(byID.keys)) else { throw Problem("选择已过期，请重新选择书签。") }
        var result = includeDescendants ? includingChildren(ids) : ids
        for id in ids {
            var current = byID[id]?.parent
            while let key = current, let mark = byID[key], result.insert(key).inserted { current = mark.parent }
        }
        return Snapshot(items: order.filter { result.contains($0.id) })
    }
}

public struct BookImport: Sendable {
    public let added: [Mark]
    public let matched: Set<String>
    public let duplicates: Int
    public let skipped: Int
    public let held: Int
    public let source: VaultBrowser
    public let revision: UUID
    public var links: Int { added.lazy.filter { !$0.folder }.count }
}

private struct BookKey: Hashable {
    let parent: String
    let title: String
    let url: String?
    init(_ item: Mark) { parent = item.parent; title = item.title; url = item.url }
    init(_ item: Mark, at path: String?) { parent = path ?? item.parent; title = item.title; url = item.url }
}

/// Historical locations must survive a new folder ID and an independently
/// acknowledged parent. Hash one normalized component at a time, retaining
/// the root separately. A name containing a separator cannot create a level.
/// Caching each folder avoids copying its full name into every child record.
private struct FolderPaths {
    let byID: [String: Mark]
    private var paths = ["@bar": "@bar", "@other": "@other"]
    private var labels = [String: String]()

    init(_ byID: [String: Mark]) { self.byID = byID }

    mutating func path(_ parent: String) -> String {
        if let known = paths[parent] { return known }
        var pending = [Mark]()
        var id = parent
        while paths[id] == nil {
            guard let folder = byID[id], folder.folder, pending.count < byID.count else {
                return parent // No structured parent survived in this legacy record.
            }
            pending.append(folder)
            id = folder.parent
        }
        guard var prefix = paths[id], let root = prefix.split(separator: ":").first else { return parent }
        for folder in pending.reversed() {
            var data = Data(prefix.utf8)
            data.append(0)
            data.append(contentsOf: folder.title.precomposedStringWithCanonicalMapping.utf8)
            prefix = root + ":" + Data(SHA256.hash(data: data)).base64EncodedString()
            paths[folder.id] = prefix
        }
        return prefix
    }

    mutating func key(_ item: Mark) -> BookKey {
        BookKey(item, at: path(item.parent))
    }

    mutating func mapping(for items: [Mark]) -> [String: String] {
        var result = [String: String]()
        for item in items where result[item.parent] == nil { result[item.parent] = path(item.parent) }
        return result
    }

    mutating func label(_ parent: String, in index: BookIndex) -> String {
        if let saved = labels[parent] { return saved }
        let full = index.path(parent)
        // Bound even a single extended grapheme with many combining scalars.
        let text = full.utf8.count <= 950 ? full :
            String(decoding: full.utf8.prefix(220), as: UTF8.self) + " … " +
            String(decoding: full.utf8.suffix(220), as: UTF8.self)
        labels[parent] = text
        return text
    }
}

private extension ReviewItem {
    func path(at index: Int) -> String? {
        guard let bookmarkPaths, bookmarkPaths.indices.contains(index) else { return nil }
        return bookmarkPaths[index]
    }

    func matches(_ item: Mark, location: String, at index: Int) -> Bool {
        guard bookmarkVersions[index] == item else { return false }
        guard let saved = path(at: index), saved.hasPrefix("@") else { return true }
        return saved == location
    }
}

func bookmarkAddress(_ value: String) throws -> String {
    let error = Problem("请使用完整的 HTTP 或 HTTPS 网址，网址中不能包含账号密码。")
    guard BookmarkHTML.isSafeURL(value),
          !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
          var parts = URLComponents(string: value),
          let scheme = parts.scheme?.lowercased(), let host = parts.host else { throw error }
    // Both browser APIs serialize an empty HTTP path as "/". Leave encoded
    // path segments, duplicate query parameters and fragments intact.
    parts.scheme = scheme
    parts.host = host.lowercased()
    if let port = parts.port {
        let standard = scheme == "https" ? 443 : 80
        parts.port = port == standard ? nil : port
    }
    if parts.percentEncodedPath.isEmpty { parts.path = "/" }
    guard let result = parts.url?.absoluteString, BookmarkHTML.isSafeURL(result) else { throw error }
    return result
}

public struct Catalogue: Equatable, Codable, Sendable {
    public private(set) var revision = UUID()
    public private(set) var items: [Mark] = []
    public private(set) var sources: [String: Set<VaultBrowser>] = [:]
    public private(set) var trash: [TrashEntry] = []
    public private(set) var reviews: [ReviewItem] = []
    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(UUID.self, forKey: .revision)
        items = try values.decode([Mark].self, forKey: .items)
        sources = try values.decode([String: Set<VaultBrowser>].self, forKey: .sources)
        trash = try values.decode([TrashEntry].self, forKey: .trash)
        reviews = try values.decode([ReviewItem].self, forKey: .reviews)
        // Migrate before the user confirms a parent or empties the bin. Never
        // try to split a display string, which may be abbreviated or ambiguous.
        guard reviews.contains(where: { $0.bookmarks != nil && $0.bookmarkPaths == nil }) ||
                trash.contains(where: { $0.itemPaths == nil }) else { return }
        var folders = [String: Mark]()
        for row in reviews {
            for mark in row.bookmarkVersions where mark.folder { folders[mark.id] = mark }
        }
        for entry in trash {
            for mark in entry.items where mark.folder { folders[mark.id] = mark }
        }
        for mark in items where mark.folder { folders[mark.id] = mark }
        var paths = FolderPaths(folders)
        for i in reviews.indices where reviews[i].bookmarkPaths == nil {
            reviews[i].bookmarkPaths = reviews[i].bookmarks?.map { paths.path($0.parent) }
            if let removed = reviews[i].removedBookmark { reviews[i].removedPath = paths.path(removed.parent) }
        }
        for i in trash.indices where trash[i].itemPaths == nil {
            trash[i].itemPaths = paths.mapping(for: trash[i].items)
            trash[i].previousPaths = trash[i].previous?.map { paths.path($0.parent) }
        }
    }

    public func validate() throws {
        _ = try BookmarkForest(snapshot: Snapshot(items: items), name: "资料库")
    }

    private func retiredKeys(for source: VaultBrowser, matching folders: [String: Mark]) -> Set<BookKey> {
        var paths = FolderPaths(folders)
        var keys = Set<BookKey>()
        func remember(_ item: Mark, _ path: String?) {
            // Prefer the original ID when it is still in the same place. In a
            // direct pairing, two same-named siblings can intentionally coexist.
            let exact = path == nil || path == paths.path(item.parent)
            keys.insert(BookKey(item, at: exact ? nil : path))
        }
        for entry in trash {
            for item in entry.items { remember(item, entry.itemPaths?[item.parent]) }
            for (i, item) in (entry.previous ?? []).enumerated() {
                let path = entry.previousPaths.flatMap { $0.indices.contains(i) ? $0[i] : nil }
                remember(item, path)
            }
        }
        // Clearing the bin does not mean the browser's old copy was removed.
        for row in reviews where row.target == source {
            for (i, item) in row.bookmarkVersions.enumerated() { remember(item, row.path(at: i)) }
            if let removed = row.removedBookmark { remember(removed, row.removedPath) }
        }
        return keys
    }

    /// For a direct-sync preview, count records (including children) that
    /// would reintroduce a discarded or superseded version into the library.
    public func heldReimports(in projection: Snapshot, source: VaultBrowser) -> Int {
        guard !trash.isEmpty || !reviews.isEmpty else { return 0 }
        let projected = BookIndex(projection.items)
        let retired = retiredKeys(for: source, matching: projected.byID)
        guard !retired.isEmpty else { return 0 }
        let live = BookIndex(items)
        var paths = FolderPaths(projected.byID)
        var current = FolderPaths(live.byID)
        let blocked = Set(projection.items.compactMap { item -> String? in
            let key = paths.key(item)
            guard retired.contains(key) || retired.contains(BookKey(item)),
                  live.byID[item.id] != item || current.key(item) != key else { return nil }
            return item.id
        })
        return blocked.isEmpty ? 0 : projected.includingChildren(blocked).count
    }

    public func preview(_ snapshot: Snapshot, source: VaultBrowser, skipped: Int = 0) throws -> BookImport {
        let forest = try BookmarkForest(snapshot: snapshot, name: "导入文件")
        // Same parent, title and full URL only. Folder paths are resolved by ID,
        // so a folder called "A/B" and a pair of nested folders remain distinct.
        var known: [BookKey: [String]] = [:]
        for item in items { known[BookKey(item), default: []].append(item.id) }
        var folderIDs: [String: Mark] = [:]
        if !trash.isEmpty || !reviews.isEmpty {
            for item in items where item.folder { folderIDs[item.id] = item }
        }
        let retired = retiredKeys(for: source, matching: folderIDs)
        var paths = FolderPaths(forest.byID)
        var folders = Set<BookKey>()
        var mapped: [String: String] = [:]
        var withheld: Set<String> = []
        var added: [Mark] = []
        var matched: Set<String> = []
        var duplicates = 0
        for var mark in forest.order {
            let original = mark.id
            let originalParent = mark.parent
            if withheld.contains(mark.parent) { withheld.insert(original); continue }
            if let url = mark.url {
                mark.url = try bookmarkAddress(url)
            } else if !folders.insert(BookKey(mark)).inserted {
                throw Problem("导入文件中同一位置有多个名为「\(mark.displayTitle)」的文件夹。请先区分它们，再导入。")
            }
            mark.parent = mapped[mark.parent] ?? mark.parent
            let key = BookKey(mark)
            if let matches = known[key], let id = matches.first {
                if matches.count > 1 && mark.folder {
                    throw Problem("同一位置有多个名为「\(mark.displayTitle)」的文件夹。请先区分它们，再导入。")
                }
                duplicates += 1
                matched.insert(id)
                mapped[original] = id
                continue
            }
            if !retired.isEmpty && (retired.contains(key) ||
                retired.contains(BookKey(mark, at: paths.path(originalParent)))) {
                withheld.insert(original)
                continue
            }
            mark.id = UUID().uuidString
            mapped[original] = mark.id
            known[key] = [mark.id]
            added.append(mark)
        }
        return BookImport(added: added, matched: matched, duplicates: duplicates, skipped: skipped,
                          held: withheld.count, source: source, revision: revision)
    }
    public mutating func merge(_ preview: BookImport) throws {
        guard preview.revision == revision else { throw Problem("资料库已变化，请重新选择文件预览。") }
        items += preview.added
        track(preview.matched.union(preview.added.map(\.id)), target: preview.source)
        revision = UUID()
    }
    public mutating func noteExport(_ ids: Set<String>, target: VaultBrowser) {
        track(ids.intersection(items.map(\.id)), target: target)
        revision = UUID()
    }

    private mutating func track(_ ids: Set<String>, target: VaultBrowser) {
        for id in ids { sources[id, default: []].insert(target) }
        guard !reviews.isEmpty else { return }
        // Exporting a new version does not confirm deletion of the old one.
        let known = BookIndex(items)
        var paths = FolderPaths(known.byID)
        for i in reviews.indices where reviews[i].target == target && ids.contains(reviews[i].key) {
            guard let item = known.byID[reviews[i].key], var versions = reviews[i].bookmarks,
                  !versions.isEmpty else { continue }
            let location = paths.path(item.parent)
            if versions.indices.contains(where: { reviews[i].matches(item, location: location, at: $0) }) {
                continue
            }
            var saved = reviews[i].bookmarkPaths ?? versions.map { paths.path($0.parent) }
            saved.append(location)
            reviews[i].bookmarkPaths = saved
            var labels = reviews[i].laterFolders ?? Array(repeating: "", count: versions.count - 1)
            labels.append(paths.label(item.parent, in: known))
            reviews[i].laterFolders = labels
            versions.append(item)
            reviews[i].bookmarks = versions
        }
    }

    @discardableResult
    public mutating func save(id: String? = nil, parent: String, title: String, url: String?) throws -> Mark {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 8192, !title.utf8.contains(0) else {
            throw Problem("请填写有效名称，长度最多 8192 字节。")
        }
        let address = try url.map { try bookmarkAddress($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let mark = Mark(id: id ?? UUID().uuidString, parent: parent, title: title, url: address)
        guard !items.contains(where: { $0.id != id && BookKey($0) == BookKey(mark) }) else {
            throw Problem("这个文件夹中已有相同项目。")
        }
        var next = items
        var prior: Mark?
        if let id {
            guard let index = next.firstIndex(where: { $0.id == id }), next[index].folder == mark.folder else {
                throw Problem("项目已更改或不存在。")
            }
            prior = next[index]
            next[index] = mark
        } else { next.append(mark) }
        let validated = try BookmarkForest(snapshot: Snapshot(items: next), name: "资料库")
        if let prior, prior != mark {
            flag([prior], action: .edit, index: BookIndex(items), updated: validated.byID)
        }
        items = next
        revision = UUID()
        return mark
    }

    // Build the review index once per batch. A large folder can have thousands
    // of descendants, each with pending changes in several browsers.
    private mutating func flag(_ original: [Mark], action: ReviewItem.Action, index: BookIndex,
                               updated: [String: Mark] = [:]) {
        guard !original.isEmpty else { return }
        var affected = original
        var ids = Set(original.map(\.id))
        // Freeze each source's location before an ancestor changes. Descendant
        // Mark values carry only the immediate parent ID and may not change.
        // A direct batch can move several ancestors and delete a sibling at
        // once. Traverse their union once, preserving already retired items.
        if action == .edit {
            let folders = Set(original.lazy.filter(\.folder).map(\.id))
            if !folders.isEmpty {
                let subtree = index.includingChildren(folders)
                for mark in index.order where subtree.contains(mark.id) && updated[mark.id] != nil
                    && sources[mark.id] != nil && ids.insert(mark.id).inserted {
                    affected.append(mark)
                }
            }
        }
        let previous = Dictionary(grouping: reviews.filter { ids.contains($0.key) }, by: \.key)
        reviews.removeAll { ids.contains($0.key) }
        var locations = FolderPaths(index.byID)
        var currentPaths = FolderPaths(updated)
        for mark in affected {
            guard let targets = sources[mark.id], !targets.isEmpty else { continue }
            let folder = locations.label(mark.parent, in: index)
            let detail = [folder, mark.url].compactMap { $0 }.joined(separator: "  ·  ")
            for target in targets.sorted(by: { $0.rawValue < $1.rawValue }) {
                let old = previous[mark.id]?.first { $0.target == target }
                let versions = old?.bookmarks ?? [mark]
                var row = ReviewItem(target: target, key: mark.id, action: action,
                                     title: old?.title ?? mark.displayTitle, detail: old?.detail ?? detail)
                row.bookmarks = versions
                row.bookmarkPaths = old?.bookmarkPaths ?? versions.map { locations.path($0.parent) }
                row.laterFolders = old?.laterFolders
                if action == .edit, let current = updated[mark.id] {
                    let path = currentPaths.path(current.parent)
                    if versions.indices.allSatisfy({ row.matches(current, location: path, at: $0) }) {
                        continue // An undo only cancels versions that were never exported elsewhere.
                    }
                } else if action == .delete {
                    let path = locations.path(mark.parent)
                    if !versions.indices.contains(where: { row.matches(mark, location: path, at: $0) }) {
                        row.removedBookmark = mark
                        row.removedPath = path
                    }
                }
                reviews.append(row)
            }
        }
    }

    private mutating func retire(_ deleted: [Mark], title: String, index: BookIndex) {
        let all = Set(deleted.map(\.id))
        let origins = sources.filter { all.contains($0.key) }
        let keys = Set(deleted.map(BookKey.init))
        var locations = FolderPaths(index.byID)
        var prior = [Mark]()
        var priorPaths = [String]()
        var seen = Set(deleted.map { locations.key($0) })
        for row in reviews where all.contains(row.key) {
            for (i, mark) in row.bookmarkVersions.enumerated() {
                let path = row.path(at: i) ?? locations.path(mark.parent)
                let key = BookKey(mark, at: path)
                if seen.insert(key).inserted {
                    prior.append(mark)
                    priorPaths.append(path)
                }
            }
        }
        let siblings = Set(items.lazy.filter { !all.contains($0.id) && keys.contains(BookKey($0)) })
        var entry = TrashEntry(items: deleted, title: title, sources: origins)
        entry.itemPaths = locations.mapping(for: deleted)
        if !prior.isEmpty {
            entry.previous = prior
            entry.previousPaths = priorPaths
        }
        if !siblings.isEmpty { entry.duplicateSiblings = siblings }
        trash.insert(entry, at: 0)
        flag(deleted, action: .delete, index: index)
        sources = sources.filter { !all.contains($0.key) }
    }

    public mutating func remove(_ ids: Set<String>) throws {
        let index = BookIndex(items)
        guard !ids.isEmpty, ids.isSubset(of: Set(index.byID.keys)) else { throw Problem("项目已变化，请刷新。") }
        let all = index.includingChildren(ids)
        let deleted = items.filter { all.contains($0.id) }
        let title = items.first { ids.contains($0.id) }?.displayTitle ?? "书签"
        retire(deleted, title: title, index: index)
        items.removeAll { all.contains($0.id) }
        revision = UUID()
    }

    public mutating func restore(_ id: UUID) throws {
        guard let entry = trash.first(where: { $0.id == id }) else { throw Problem("这次删除已处理。") }
        let currentIDs = Set(items.map(\.id))
        let restored = Set(entry.items.map(\.id))
        guard currentIDs.isDisjoint(with: restored) else { throw Problem("记录已恢复，请重新查看资料库。") }
        // Directly connected browsers may contain intentional duplicates.
        // Permit only duplicates that already coexisted before this deletion.
        let occupied = Set(items.lazy.filter { entry.duplicateSiblings?.contains($0) != true }.map(BookKey.init))
        let combined = currentIDs.union(restored)
        var origins: [BookKey: BookKey] = [:]
        var recovered: [Mark] = []
        for var mark in entry.items {
            let original = BookKey(mark)
            if !combined.contains(mark.parent) && !BookmarkForest.roots.contains(mark.parent) {
                mark.parent = "@other"
            }
            let key = BookKey(mark)
            guard !occupied.contains(key), origins[key] == nil || origins[key] == original else {
                throw Problem("目标目录已有同名同内容的项目。请先调整现有项目再恢复。")
            }
            origins[key] = original
            recovered.append(mark)
        }
        _ = try BookmarkForest(snapshot: Snapshot(items: items + recovered), name: "恢复后的资料库")
        let byID = BookIndex(recovered).byID
        items += recovered
        sources.merge(entry.sources) { $0.union($1) }
        var paths = FolderPaths(BookIndex(items).byID)
        reviews = reviews.compactMap { row in
            guard row.action == .delete, let item = byID[row.key] else { return row }
            // Restoring an edited item cancels its deletion, not the still
            // outstanding difference between the browser and local versions.
            let path = paths.path(item.parent)
            guard let versions = row.bookmarks, versions.indices.contains(where: {
                !row.matches(item, location: path, at: $0)
            }) else { return nil }
            var pending = ReviewItem(target: row.target, key: row.key, action: .edit,
                                     title: row.title, detail: row.detail)
            pending.bookmarks = versions
            pending.bookmarkPaths = row.bookmarkPaths
            pending.laterFolders = row.laterFolders
            return pending
        }
        trash.removeAll { $0.id == id }
        revision = UUID()
    }
    public mutating func forget(_ id: UUID) {
        trash.removeAll { $0.id == id }
        revision = UUID()
    }
    public mutating func acknowledge(_ ids: Set<UUID>) {
        let count = reviews.count
        reviews.removeAll { ids.contains($0.id) }
        if reviews.count != count { revision = UUID() }
    }

    // A connected browser only sees the library roots selected in its pairing.
    public func scope(_ roots: Set<String>) -> Snapshot {
        let included = BookIndex(items).includingChildren(roots)
        return Snapshot(items: items.filter { included.contains($0.id) },
                        excluded: items.filter { !included.contains($0.id) }.map(\.id))
    }
    public mutating func integrate(_ snapshot: Snapshot, roots: Set<String>, target: VaultBrowser,
                                   verifiedDeletions: Set<String> = []) throws {
        let source = scope(roots)
        let oldIDs = Set(source.items.map(\.id))
        let newIDs = Set(snapshot.items.map(\.id))
        guard !roots.isEmpty, roots.isSubset(of: BookmarkForest.roots),
              Set(source.excluded) == Set(snapshot.excluded),
              snapshot.items.allSatisfy({ roots.contains($0.parent) || newIDs.contains($0.parent) }) else {
            throw Problem("未选择的文件夹已变化，请重试。")
        }
        _ = try BookmarkForest(snapshot: snapshot, name: "同步后的资料库")
        let combined = items.filter { !oldIDs.contains($0.id) } + snapshot.items
        let index = BookIndex(items)
        let gone = source.items.filter { !newIDs.contains($0.id) }
        if !gone.isEmpty {
            // A child moved out of a deleted folder may survive the same batch.
            retire(gone, title: gone.first?.displayTitle ?? "同步移除", index: index)
        }
        let changed = snapshot.items.compactMap { current -> Mark? in
            guard let old = index.byID[current.id], old != current else { return nil }
            return old
        }
        if !changed.isEmpty {
            flag(changed, action: .edit, index: index, updated: BookIndex(snapshot.items).byID)
        }
        items = combined
        // A scoped read cannot retire older file exports in an unselected tree.
        // If an old folder can no longer be placed, keep the human review.
        let allRoots = roots == Set(BookmarkForest.roots)
        var rootCache: [String: Bool] = [:]
        func covered(_ mark: Mark, path: String?) -> Bool {
            if allRoots { return true }
            if let path, path.hasPrefix("@"), let root = path.split(separator: ":").first {
                return roots.contains(String(root))
            }
            var visited: [String] = []
            var parent = mark.parent
            while rootCache[parent] == nil, let node = index.byID[parent] {
                visited.append(parent)
                parent = node.parent
            }
            let answer = rootCache[parent] ?? roots.contains(parent)
            for id in visited { rootCache[id] = answer }
            return answer
        }
        let current = BookIndex(snapshot.items)
        var paths = FolderPaths(current.byID)
        let existing = Set(snapshot.items.map { paths.key($0) })
        var previous = FolderPaths(index.byID)
        reviews.removeAll { row in
            guard row.target == target,
                  oldIDs.contains(row.key) || newIDs.contains(row.key)
                    || (row.action == .delete && verifiedDeletions.contains(row.key)),
                  let versions = row.bookmarks, !versions.isEmpty else { return false }
            return versions.enumerated().allSatisfy { i, prior in
                let path = row.path(at: i)
                guard covered(prior, path: path) else { return false }
                // A different ID may still hold the exact old copy after a file import.
                let key = BookKey(prior, at: path ?? previous.path(prior.parent))
                return !existing.contains(key) || (current.byID[row.key] == prior && paths.key(prior) == key)
            }
        }
        track(newIDs, target: target)
        revision = UUID()
    }
}
