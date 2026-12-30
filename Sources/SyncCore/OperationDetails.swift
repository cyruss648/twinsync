import Foundation

public extension BrowserLink {
    /// A localized root name can change without the underlying directory changing.
    /// Return the live picker values only when all selected roots still match.
    func rebound(instance: String, roots: [RootRef]) -> BrowserLink? {
        guard accepts(instance: instance, roots: roots) else { return nil }
        func live(_ saved: RootRef?) -> RootRef? {
            guard let saved else { return nil }
            return roots.first { $0.id == saved.id && $0.kind == saved.kind && $0.syncing == saved.syncing }
        }
        return BrowserLink(instance: instance, bar: live(bar), other: live(other))
    }
}

/// Index each side and version once per review. Paths are assembled only for
/// visible rows, without retaining a copy of every ancestor string per child.
public struct OperationDetails: Sendable {
    public struct Location: Equatable, Sendable {
        public let item: Mark
        public let path: String
        public let duplicate: String?

        public var identifier: String {
            let id = item.id.hasPrefix("@new.") ? "待新增 \(item.id.dropFirst(5))" : "编号 \(item.id)"
            return duplicate.map { "\($0)  ·  \(id)" } ?? id
        }
    }

    private struct Sibling: Hashable {
        let parent: String
        let title: String
        let url: String?
        init(_ mark: Mark) {
            parent = mark.parent
            title = mark.title
            url = mark.url
        }
    }

    private struct Index: Sendable {
        let items: [String: Mark]
        let duplicates: [String: String]

        init(_ marks: [Mark]) {
            var byID: [String: Mark] = [:]
            var counts: [Sibling: Int] = [:]
            for mark in marks {
                byID[mark.id] = mark
                counts[Sibling(mark), default: 0] += 1
            }
            var ordinals: [Sibling: Int] = [:]
            var labels: [String: String] = [:]
            for mark in marks {
                let key = Sibling(mark)
                guard let count = counts[key], count > 1 else { continue }
                ordinals[key, default: 0] += 1
                labels[mark.id] = "同名 \(ordinals[key, default: 0])/\(count)"
            }
            items = byID
            duplicates = labels
        }

        func locate(_ mark: Mark) -> Location {
            var parts = [String]()
            var parent = mark.parent
            while let folder = items[parent], parts.count < items.count {
                let title = folder.title.isEmpty ? "（空标题）" : folder.title
                let escaped = title.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "›", with: "\\›")
                parts.append(escaped + (duplicates[parent].map { "〔\($0)〕" } ?? ""))
                parent = folder.parent
            }
            parts.append(parent == "@bar" ? "书签栏" : parent == "@other" ? "其他书签" : "未知目录")
            let path = parts.reversed().joined(separator: " › ")
            // A moved item awaiting a rename has an intermediate title or URL.
            // Never assign the final sibling ordinal to that intermediate value.
            let duplicate = items[mark.id] == mark ? duplicates[mark.id] : nil
            return Location(item: mark, path: path, duplicate: duplicate)
        }
    }

    private struct Both: Sendable {
        let chrome: Index
        let zen: Index
        init(_ chrome: Snapshot, _ zen: Snapshot) {
            self.chrome = Index(chrome.items)
            self.zen = Index(zen.items)
        }
        subscript(_ side: Side) -> Index { side == .chrome ? chrome : zen }
    }

    private let initial: Both
    private let projected: Both
    private let previous: Index

    public init(initial: Snapshots, plan: BookmarkPlan) {
        self.initial = Both(initial.chrome, initial.zen)
        if plan.conflicts.isEmpty {
            projected = Both(plan.chrome, plan.zen)
            previous = Index([])
        } else {
            projected = self.initial
            // BookmarkMerger stores conflict.original in the baseline's Chrome ID namespace.
            previous = Index(plan.baseline.pairs.map(\.chrome))
        }
    }

    public func before(_ operation: BookmarkOperation) -> Location? {
        guard let mark = operation.before else { return nil }
        let existing = initial[operation.side]
        // A single item may be moved and then renamed. The second operation
        // starts in its new parent, which may itself be newly created.
        if existing.items[mark.id]?.parent != mark.parent {
            return projected[operation.side].locate(mark)
        }
        return existing.locate(mark)
    }

    public func after(_ operation: BookmarkOperation) -> Location? {
        operation.after.map { projected[operation.side].locate($0) }
    }

    public func original(_ conflict: BookmarkConflict) -> Location {
        previous.locate(conflict.original)
    }

    public func candidate(_ side: Side, for conflict: BookmarkConflict) -> Location? {
        (side == .chrome ? conflict.chrome : conflict.zen).map { initial[side].locate($0) }
    }
}
