import Foundation

public enum BookmarkMerger {
    /// Both inputs must come from the selected profiles and roots for this
    /// round. A missing browser is never represented by an empty snapshot.
    public static func plan(
        chrome: Snapshot,
        zen: Snapshot,
        baseline: BookmarkBaseline? = nil,
        resolutions: [String: Side] = [:]
    ) throws -> BookmarkPlan {
        try build(chrome: chrome, zen: zen, baseline: baseline, resolutions: resolutions, restore: nil)
    }

    /// Merge today's two trees and add missing records from the chosen backup.
    /// Backup IDs are never reused, even if they match current browser IDs.
    public static func restore(chrome: Snapshot, zen: Snapshot, from: Snapshot) throws -> BookmarkPlan {
        let result = try build(chrome: chrome, zen: zen, baseline: nil, resolutions: [:], restore: from)
        guard result.conflicts.isEmpty, result.operations.allSatisfy({ $0.kind == .create }) else {
            throw BookmarkMergeError("恢复计划包含新增以外的操作，已停止。")
        }
        return result
    }

    static func validate(_ baseline: BookmarkBaseline) throws {
        _ = try BookmarkHistory(baseline)
    }

    private static func build(
        chrome: Snapshot, zen: Snapshot, baseline: BookmarkBaseline?,
        resolutions: [String: Side], restore: Snapshot?
    ) throws -> BookmarkPlan {
        let history = try BookmarkHistory(baseline ?? BookmarkBaseline())
        let left = try BookmarkEndpoint(side: .chrome, snapshot: chrome, history: history,
                                        candidates: [], rejectAmbiguousFolders: true)
        let candidates = left.logical.order.filter { history.original.byID[$0.id] == nil }
        let right = try BookmarkEndpoint(side: .zen, snapshot: zen, history: history,
                                         candidates: candidates, rejectAmbiguousFolders: true)
        let merge = ThreeWay(history: history, chrome: left, zen: right, resolutions: resolutions)
        var (items, conflicts) = try merge.reconcile()
        if !conflicts.isEmpty {
            return BookmarkPlan(operations: [], conflicts: conflicts, isBulkDeletion: false,
                                isFirstSync: baseline == nil, baseline: baseline ?? BookmarkBaseline(),
                                chrome: chrome, zen: zen)
        }
        if let restore {
            let backup = try BookmarkForest(snapshot: restore, name: "恢复快照")
            let ids = try backup.matchingIDs(candidates: items, known: [:], prefix: "backup.",
                                             rejectAmbiguousFolders: true)
            let existing = Set(items.map(\.id))
            for item in backup.order {
                let converted = item.replacingIDs(ids)
                if !existing.contains(converted.id) { items.append(converted) }
            }
        }
        let tree = try BookmarkForest(items: items, name: "合并后的书签")
        var nextID = 0
        let a = Projection(endpoint: left, desired: tree, nextID: &nextID)
        let b = Projection(endpoint: right, desired: tree, nextID: &nextID)
        for (projection, input, name) in [(a, chrome, "Chrome"), (b, zen, "Zen")] {
            let protected = Set(input.protectedFolders ?? [])
            for operation in projection.writes + projection.deletions where operation.kind == .move || operation.kind == .delete {
                if let old = operation.before, old.folder, protected.contains(old.id) {
                    throw BookmarkMergeError("\(name) 的「\(old.displayTitle)」还包含未参与同步的内容。请先移出这些内容，再移动或删除目录。")
                }
            }
        }
        let pairs = zip(a.snapshot.items, b.snapshot.items).map { BookmarkPair(chrome: $0.0, zen: $0.1) }
        let bulk = a.deletions.count + b.deletions.count >= 10 || a.largeShare || b.largeShare
        return BookmarkPlan(operations: a.writes + b.writes + a.deletions + b.deletions,
                            conflicts: [], isBulkDeletion: bulk, isFirstSync: baseline == nil,
                            baseline: BookmarkBaseline(pairs: pairs), chrome: a.snapshot, zen: b.snapshot)
    }
}

private struct ThreeWay {
    let history: BookmarkHistory
    let chrome: BookmarkEndpoint
    let zen: BookmarkEndpoint
    let resolutions: [String: Side]

    func reconcile() throws -> ([Mark], [BookmarkConflict]) {
        var conflicts: [BookmarkConflict] = []
        var grouped: Set<String> = []
        var overrides: [String: Side] = [:]
        for (live, removed) in [(chrome, zen), (zen, chrome)] {
            try folderConflicts(live: live, removed: removed, grouped: &grouped,
                                overrides: &overrides, conflicts: &conflicts)
        }
        // Items removed on both sides do not enter the next baseline.
        let keys = chrome.logical.order.map(\.id) +
            zen.logical.order.lazy.map(\.id).filter { chrome.logical.byID[$0] == nil }
        var result: [String: Mark] = [:]
        for key in keys {
            let old = history.original.byID[key]
            let a = chrome.logical.byID[key]
            let b = zen.logical.byID[key]
            if grouped.contains(key) {
                if let choice = overrides[key] { result[key] = choice == .chrome ? a : b }
            } else if a == b {
                result[key] = a
            } else if a == old {
                result[key] = b
            } else if b == old {
                result[key] = a
            } else {
                let reason = (a == nil || b == nil)
                    ? "一端删除了此项，另一端修改或移动了它。选择删除的一端会同时移除另一端的记录。"
                    : "两端都改动了此项。请选择要保留的标题、网址和位置。"
                let row = try conflict(key: key, category: "item", reason: reason)
                if let choice = resolutions[row.id] {
                    result[key] = choice == .chrome ? a : b
                } else {
                    conflicts.append(row)
                }
            }
        }
        if conflicts.isEmpty {
            try resolveCycles(keys: keys, result: &result, conflicts: &conflicts)
        }
        return (keys.compactMap { result[$0] }, conflicts)
    }

    /// A directory may look unchanged while a descendant was edited, moved
    /// into it, or created. Protect the affected subtree as one decision.
    private func folderConflicts(
        live: BookmarkEndpoint, removed: BookmarkEndpoint, grouped: inout Set<String>,
        overrides: inout [String: Side], conflicts: inout [BookmarkConflict]
    ) throws {
        var changed: Set<String> = []
        for item in live.logical.order.reversed() {
            if item != history.original.byID[item.id] || changed.contains(item.id) {
                changed.insert(item.id)
                changed.insert(item.parent)
            }
        }
        var covered: Set<String> = []
        for folder in live.logical.order where folder.folder && changed.contains(folder.id) {
            guard history.pairs[folder.id] != nil, removed.logical.byID[folder.id] == nil,
                  !covered.contains(folder.id) else { continue }
            var pending = [folder]
            var affected: [String] = []
            while let item = pending.popLast() {
                covered.insert(item.id)
                // Preserve independent moves out of this folder on the deleting
                // side if the remaining side did not edit that particular item.
                if removed.logical.byID[item.id] == nil || history.original.byID[item.id] != item {
                    affected.append(item.id)
                    grouped.insert(item.id)
                }
                if let descendants = live.logical.children[item.id] {
                    pending.append(contentsOf: descendants)
                }
            }
            let reason = "\(removed.side.title) 删除了文件夹，\(live.side.title) 改动了目录或其中的内容。" +
                "此选择影响 \(affected.count) 项，选择 \(removed.side.title) 会放弃另一端在此目录中的新增和修改。"
            let row = try conflict(key: folder.id, category: "folder", reason: reason)
            guard let choice = resolutions[row.id] else {
                conflicts.append(row)
                continue
            }
            for key in affected {
                if let other = overrides[key], other != choice {
                    throw BookmarkMergeError("两个文件夹的选择影响了同一项，请为这些目录选择同一端。")
                }
                overrides[key] = choice
            }
        }
    }

    /// Individually valid moves can form a loop after merging, e.g. A under B
    /// on Chrome and B under A on Zen. Resolve only the affected parent links.
    private func resolveCycles(
        keys: [String], result: inout [String: Mark], conflicts: inout [BookmarkConflict]
    ) throws {
        var visited: Set<String> = []
        for key in keys where !visited.contains(key) {
            var path: [String] = []
            var positions: [String: Int] = [:]
            var cursor = key
            while let item = result[cursor], !visited.contains(cursor) {
                if let start = positions[cursor] {
                    let joint = path[start...].filter {
                        history.pairs[$0] != nil && chrome.logical.byID[$0] != nil && zen.logical.byID[$0] != nil
                    }.sorted()
                    guard let first = joint.first else {
                        throw BookmarkMergeError("两端的移动会形成文件夹循环，请先调整文件夹位置。")
                    }
                    let row = try conflict(key: first, category: "cycle",
                                           reason: "两端的移动合并后会形成循环。请选择一端的文件夹位置以解除循环。")
                    if let choice = resolutions[row.id] {
                        let chosen = choice == .chrome ? chrome : zen
                        for id in joint {
                            if let parent = chosen.logical.byID[id]?.parent { result[id]?.parent = parent }
                        }
                    } else {
                        conflicts.append(row)
                    }
                    break
                }
                positions[cursor] = path.count
                path.append(cursor)
                cursor = item.parent
            }
            visited.formUnion(path)
        }
    }

    private func conflict(key: String, category: String, reason: String) throws -> BookmarkConflict {
        guard let pair = history.pairs[key] else {
            throw BookmarkMergeError("书签缺少可核对的原始记录，请重新读取两端。")
        }
        return BookmarkConflict(id: category + "." + key, reason: reason, original: pair.chrome,
                                chrome: chrome.local.byID[pair.chrome.id], zen: zen.local.byID[pair.zen.id])
    }
}

private struct Projection {
    let snapshot: Snapshot
    let writes: [BookmarkOperation]
    let deletions: [BookmarkOperation]
    let largeShare: Bool

    init(endpoint: BookmarkEndpoint, desired: BookmarkForest, nextID: inout Int) {
        var ids = endpoint.localIDs
        var output: [Mark] = []
        var edits: [BookmarkOperation] = []
        for node in desired.order {
            if ids[node.id] == nil {
                nextID += 1
                ids[node.id] = "@new.\(nextID)"
            }
            // Parent-first traversal guarantees the parent ID has been assigned.
            let target = node.replacingIDs(ids)
            output.append(target)
            guard var current = endpoint.local.byID[target.id] else {
                edits.append(BookmarkOperation(endpoint.side, .create, before: nil, after: target))
                continue
            }
            if current.parent != target.parent {
                var moved = current
                moved.parent = target.parent
                edits.append(BookmarkOperation(endpoint.side, .move, before: current, after: moved))
                current = moved
            }
            if current != target {
                edits.append(BookmarkOperation(endpoint.side, .update, before: current, after: target))
            }
        }
        let retained = Set(output.map(\.id))
        let removals = endpoint.local.order.reversed().compactMap { mark -> BookmarkOperation? in
            guard !retained.contains(mark.id) else { return nil }
            return BookmarkOperation(endpoint.side, .delete, before: mark, after: nil)
        }
        snapshot = Snapshot(items: output, excluded: endpoint.snapshot.excluded, protectedFolders: endpoint.snapshot.protectedFolders)
        writes = edits
        deletions = removals
        largeShare = !removals.isEmpty && removals.count * 4 >= endpoint.local.order.count
    }
}
