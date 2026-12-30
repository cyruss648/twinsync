import Foundation

/// A complete, validated snapshot. Iterative traversal supports deep folders
/// and makes the ordering guarantee independent of the wire format.
struct BookmarkForest {
    static let roots = ["@bar", "@other"]

    let byID: [String: Mark]
    let children: [String: [Mark]]
    let order: [Mark]

    init(snapshot: Snapshot, name: String) throws {
        let excluded = Set(snapshot.excluded)
        guard excluded.count == snapshot.excluded.count,
              excluded.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("@") }) else {
            throw BookmarkMergeError("\(name) 的排除列表有无效或重复编号，请重新读取。")
        }
        for item in snapshot.items {
            guard !excluded.contains(item.id) else {
                throw BookmarkMergeError("\(name) 的同一书签同时出现在同步和排除范围内，请重新读取。")
            }
            if let url = item.url, !BookmarkHTML.isSafeURL(url) {
                throw BookmarkMergeError("\(name) 中含有不支持的网址，请检查同步范围。")
            }
        }
        try self.init(items: snapshot.items, name: name)
    }

    init(items: [Mark], name: String) throws {
        var records: [String: Mark] = [:]
        var childMap: [String: [Mark]] = [:]
        for mark in items {
            guard !mark.id.isEmpty, !mark.id.hasPrefix("@"), records[mark.id] == nil else {
                throw BookmarkMergeError("\(name) 的书签编号有误或重复，请重新读取。")
            }
            records[mark.id] = mark
            childMap[mark.parent, default: []].append(mark)
        }
        for parent in childMap.keys where !Self.roots.contains(parent) {
            guard records[parent]?.folder == true else {
                throw BookmarkMergeError("\(name) 的上级文件夹缺失或无效。请检查目录和同步范围。")
            }
        }
        var sequence = Self.roots.flatMap { childMap[$0] ?? [] }
        var index = 0
        while index < sequence.count {
            if let items = childMap[sequence[index].id] { sequence.append(contentsOf: items) }
            index += 1
        }
        guard sequence.count == items.count else {
            throw BookmarkMergeError("\(name) 的文件夹层级形成循环。请调整目录后重新预览。")
        }
        byID = records
        children = childMap
        order = sequence
    }

    /// Only unpaired nodes participate in content matching. Grouping by the
    /// already-paired parent keeps names containing "/" and duplicate URLs safe.
    private struct Signature: Hashable {
        let parent: String
        let title: String
        let url: String?

        init(_ mark: Mark, parent logicalParent: String? = nil) {
            parent = logicalParent ?? mark.parent
            title = mark.title
            url = mark.url
        }
    }

    func matchingIDs(
        candidates: [Mark],
        known: [String: String],
        prefix: String,
        rejectAmbiguousFolders: Bool
    ) throws -> [String: String] {
        let buckets = Dictionary(grouping: candidates) { Signature($0) }
        let fresh = order.filter { known[$0.id] == nil }
        var siblingCount: [Signature: Int] = [:]
        for item in fresh where item.folder {
            siblingCount[Signature(item), default: 0] += 1
        }
        var ids = known
        var consumed: [Signature: Int] = [:]
        for item in fresh {
            let key = Signature(item, parent: ids[item.parent])
            if let matches = buckets[key] {
                if rejectAmbiguousFolders, item.folder,
                   matches.count > 1 || siblingCount[Signature(item), default: 0] > 1 {
                    let label = item.title.isEmpty ? "未命名" : item.title
                    throw BookmarkMergeError("两端都有「\(label)」文件夹，且同一位置存在多个未配对的同名目录。请先重命名以区分它们。")
                }
                let index = consumed[key, default: 0]
                if index < matches.count {
                    ids[item.id] = matches[index].id
                    consumed[key] = index + 1
                    continue
                }
            }
            ids[item.id] = prefix + item.id
        }
        return ids
    }
}

/// IDs from different browsers are deliberately kept in separate maps. The
/// same literal ID may refer to completely unrelated records in the two trees.
struct BookmarkHistory {
    let original: BookmarkForest
    let chrome: [String: String]
    let zen: [String: String]
    let pairs: [String: BookmarkPair]

    init(_ baseline: BookmarkBaseline) throws {
        let left = try BookmarkForest(snapshot: Snapshot(items: baseline.pairs.map(\.chrome)), name: "Chrome 同步记录")
        let right = try BookmarkForest(snapshot: Snapshot(items: baseline.pairs.map(\.zen)), name: "Zen 同步记录")
        var chromeKeys: [String: String] = [:]
        var zenKeys: [String: String] = [:]
        var originalPairs: [String: BookmarkPair] = [:]
        for pair in baseline.pairs {
            let logicalID = "pair." + pair.chrome.id
            chromeKeys[pair.chrome.id] = logicalID
            zenKeys[pair.zen.id] = logicalID
            originalPairs[logicalID] = pair
        }
        let source = try BookmarkForest(items: left.order.map { $0.replacingIDs(chromeKeys) }, name: "原始配对")
        guard right.order.allSatisfy({ item in
            let logical = item.replacingIDs(zenKeys)
            return source.byID[logical.id] == logical
        }) else {
            throw BookmarkMergeError("上次记录的两端书签内容或目录关系不一致。已暂停同步。")
        }
        original = source
        chrome = chromeKeys
        zen = zenKeys
        pairs = originalPairs
    }
}

struct BookmarkEndpoint {
    let snapshot: Snapshot
    let side: Side
    let local: BookmarkForest
    let logical: BookmarkForest
    let localIDs: [String: String]

    init(
        side: Side,
        snapshot: Snapshot,
        history: BookmarkHistory,
        candidates: [Mark],
        rejectAmbiguousFolders: Bool
    ) throws {
        self.snapshot = snapshot
        self.side = side
        let forest = try BookmarkForest(snapshot: snapshot, name: side.title)
        let known = side == .chrome ? history.chrome : history.zen
        let excluded = Set(snapshot.excluded)
        for (id, key) in known {
            if excluded.contains(id) {
                let label = history.original.byID[key]?.title ?? ""
                throw BookmarkMergeError("\(side.title) 中已配对的「\(label)」移出了同步范围。请移回原范围或重新配对，避免另一端被误删。")
            }
            if let node = forest.byID[id], node.folder != history.original.byID[key]?.folder {
                throw BookmarkMergeError("\(side.title) 的书签编号已指向另一种类型的项目，请重新检查浏览器配置。")
            }
        }
        let keys = try forest.matchingIDs(candidates: candidates, known: known, prefix: side.rawValue + ".",
                                          rejectAmbiguousFolders: rejectAmbiguousFolders)
        var nativeIDs: [String: String] = [:]
        let items = forest.order.map { item in
            let converted = item.replacingIDs(keys)
            nativeIDs[converted.id] = item.id
            return converted
        }
        local = forest
        logical = try BookmarkForest(items: items, name: side.title)
        localIDs = nativeIDs
    }
}
