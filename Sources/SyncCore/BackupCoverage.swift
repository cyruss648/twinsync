import Foundation

/// Checks whether a fresh browser export contains the *selected* extension tree.
/// HTML has no native IDs or profile identity. Extra items, ordering and excluded
/// entries cannot establish provenance, freshness or coverage of a password CSV.
public enum BackupCoverage {
    public static func verify(bookmarks: BrowserBackupInput, covers expected: Snapshot) throws {
        guard expected.items.count <= BookmarkHTML.maxItems,
              let live = try? BookmarkForest(snapshot: expected, name: "浏览器") else {
            throw Problem("无法核实当前书签范围，请刷新直连预览。")
        }
        guard case let .file(data) = bookmarks else {
            guard live.order.isEmpty else {
                throw Problem("当前直连范围中已有书签或文件夹，不能声明书签为空。请重新导出目标浏览器的完整 HTML。")
            }
            return
        }
        guard let parsed = try? BookmarkHTML.parse(data),
              let saved = try? BookmarkForest(snapshot: parsed.snapshot, name: "备份") else {
            throw Problem("无法核实备份 HTML，请从目标浏览器的当前配置重新导出完整书签。")
        }
        if live.order.isEmpty { return }
        guard live.order.count <= saved.order.count else { throw missing }
        let check = CoverageMatcher()
        let needed = try check.index(live)
        let available = try check.index(saved)
        guard try check.covers(needed.bar, with: available.bar) else { throw missing }
        if try check.covers(needed.other, with: available.other) { return }

        // Chromium often puts other bookmarks at the top level. The parser
        // already consumes Gecko's UNFILED flag, independent of the UI locale.
        // Only retry a single, recognized, unmarked root wrapper. Never merge
        // part of its contents with unmatched records from elsewhere.
        let wrappers = (saved.children["@other"] ?? []).filter {
            $0.folder && otherNames.contains($0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        guard wrappers.count == 1, let wrapper = available.folders[wrappers[0].id],
              !hasUnfiledMarker(data), try check.covers(needed.other, with: wrapper) else { throw missing }
    }

    private static let missing = Problem("备份 HTML 未覆盖当前直连范围的全部书签和文件夹。请核对目标配置与同步范围，重新导出完整书签。")
    private static let otherNames: Set<String> = [
        "other bookmarks", "unfiled bookmarks", "unsorted bookmarks", "其他书签", "其它书签", "未分类书签",
        "未归类书签", "其他書籤", "其它書籤", "未分類的書籤", "その他のブックマーク", "기타 북마크",
        "autres marque-pages", "autres favoris", "weitere lesezeichen", "andere lesezeichen",
        "otros marcadores", "altri segnalibri", "altri preferiti", "outros favoritos", "outros marcadores",
        "другие закладки", "прочие закладки", "andere bladwijzers"
    ]

    private static func hasUnfiledMarker(_ data: Data) -> Bool {
        let utf16 = data.starts(with: [0xfe, 0xff]) || data.starts(with: [0xff, 0xfe])
        guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8) else { return true }
        return text.range(of: "unfiled_bookmarks_folder", options: .caseInsensitive) != nil
    }
}

/// Intern complete folder contents bottom-up. A directory name stays a single
/// path component even if it contains "/" or is empty. Equal subtrees, including
/// duplicates in different orders, receive the same local number in both trees.
private final class CoverageMatcher {
    private struct Link: Hashable {
        let title: String
        let url: String

        init(_ name: String, _ address: String) throws {
            guard let source = URLComponents(string: address), let url = source.url,
                  let scheme = source.scheme?.lowercased(), let host = source.encodedHost?.lowercased(),
                  let standardized = URLComponents(url: url.standardized, resolvingAgainstBaseURL: false) else {
                throw Problem("书签网址无法核实，请检查直连范围与浏览器导出文件。")
            }
            var normalized = scheme + "://" + host
            if let port = source.port, port != (scheme == "https" ? 443 : 80) { normalized += ":\(port)" }
            // Retain path case, escaped separators, duplicate query keys, their
            // order, fragments, and even a present-but-empty ? or # delimiter.
            let path = standardized.percentEncodedPath
            normalized += path.isEmpty ? "/" : path
            if let query = source.percentEncodedQuery { normalized += "?" + query }
            if let fragment = source.percentEncodedFragment { normalized += "#" + fragment }
            title = name
            self.url = normalized
        }
    }

    private typealias Counts = [Int: Int]
    private struct Level: Hashable {
        var links: [Link: Int] = [:]
        var folders: [String: Counts] = [:]
    }
    private struct Pair: Hashable {
        let need: Int
        let have: Int
    }
    private var levels = [Level()]
    private var ids = [Level(): 0]
    private var cache: [Pair: Bool] = [:]
    private var remainingWork = 2_000_000

    func index(_ tree: BookmarkForest) throws -> (bar: Int, other: Int, folders: [String: Int]) {
        var folders: [String: Int] = [:]
        var heights: [String: Int] = [:]
        func level(_ parent: String) throws -> Int {
            var contents = Level()
            var height = 0
            for child in tree.children[parent] ?? [] {
                if let address = child.url {
                    let link = try Link(child.title, address)
                    contents.links[link, default: 0] += 1
                } else {
                    guard let id = folders[child.id], let depth = heights[child.id], depth < BookmarkHTML.maxDepth else {
                        throw Problem("当前目录超过备份可验证的层级，已停止直连写入。")
                    }
                    height = max(height, depth + 1)
                    contents.folders[child.title, default: [:]][id, default: 0] += 1
                }
            }
            heights[parent] = height
            if let id = ids[contents] { return id }
            let id = levels.count
            levels.append(contents)
            ids[contents] = id
            return id
        }
        for mark in tree.order.reversed() where mark.folder { folders[mark.id] = try level(mark.id) }
        return (try level("@bar"), try level("@other"), folders)
    }

    func covers(_ need: Int, with have: Int) throws -> Bool {
        if need == have || need == 0 { return true }
        let pair = Pair(need: need, have: have)
        if let known = cache[pair] { return known }
        let result = try covers(levels[need], with: levels[have])
        cache[pair] = result
        return result
    }

    private func covers(_ need: Level, with have: Level) throws -> Bool {
        for (link, count) in need.links {
            try charge()
            if have.links[link, default: 0] < count { return false }
        }
        for (name, required) in need.folders {
            try charge()
            guard let candidates = have.folders[name], try coversSiblings(required, candidates) else { return false }
        }
        return true
    }

    private func coversSiblings(_ required: Counts, _ candidates: Counts) throws -> Bool {
        guard required.values.reduce(0, +) <= candidates.values.reduce(0, +) else { return false }
        if required.count == 1, let (shape, count) = required.first {
            if shape == 0 || candidates[shape, default: 0] >= count { return true }
            var total = 0
            for (other, available) in candidates {
                try charge()
                if try covers(shape, with: other) { total += available }
                if total >= count { return true }
            }
            return false
        }

        // An exact match is always exchangeable for any superset. Cancel it
        // first. Empty folders can occupy any remaining slot after matching.
        var need = required, have = candidates
        for (shape, n) in required {
            guard let m = have[shape] else { continue }
            need[shape] = n > m ? n - m : nil
            have[shape] = m > n ? m - n : nil
        }
        need[0] = nil
        if need.isEmpty { return true }

        // Distinct same-name folders must each have their own matching subtree.
        // A greedy first match can incorrectly consume the only candidate for a
        // more specific sibling. Use a capacity per shape and augmenting paths
        // so neither duplicate folders nor repeated links get reused.
        let start = -1, end = -2
        var edges: [Int: Counts] = [:]
        for (shape, count) in need {
            edges[start, default: [:]][shape] = count
            for candidate in have.keys {
                try charge()
                if try covers(shape, with: candidate) { edges[shape, default: [:]][candidate] = count }
            }
            guard edges[shape] != nil else { return false }
        }
        for (shape, capacity) in have { edges[shape, default: [:]][end] = capacity }
        var missing = need.values.reduce(0, +)
        while missing > 0 {
            var seen = [start: start]
            var queue = [start], cursor = 0
            while cursor < queue.count && seen[end] == nil {
                let current = queue[cursor]
                cursor += 1
                for (next, count) in edges[current] ?? [:] {
                    try charge()
                    if count > 0 && seen[next] == nil {
                        seen[next] = current
                        queue.append(next)
                    }
                }
            }
            guard seen[end] != nil else { return false }
            var amount = missing, current = end
            while current != start, let previous = seen[current] {
                amount = min(amount, edges[previous]?[current] ?? 0)
                current = previous
            }
            guard amount > 0 else { return false }
            current = end
            while current != start, let previous = seen[current] {
                edges[previous, default: [:]][current, default: 0] -= amount
                edges[current, default: [:]][previous, default: 0] += amount
                current = previous
            }
            missing -= amount
        }
        return true
    }

    /// Protect the GUI from deliberately ambiguous forests with a quadratic
    /// number of possible sibling pairings. Never accept an unverified match.
    private func charge() throws {
        guard remainingWork > 0 else {
            throw Problem("同名书签文件夹组合过多，无法可靠核对备份。请先区分同名目录后重试。")
        }
        remainingWork -= 1
    }
}
