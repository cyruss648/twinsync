import Foundation

/// Only persist a baseline returned by BookmarkPlan.verified. A preview may
/// still contain temporary IDs for records the browser has not created yet.
public struct BookmarkBaseline: Codable, Equatable, Sendable {
    public var pairs: [BookmarkPair]

    public init(pairs: [BookmarkPair] = []) {
        self.pairs = pairs
    }
}

public struct BookmarkPair: Codable, Equatable, Sendable {
    public var chrome: Mark
    public var zen: Mark

    public init(chrome: Mark, zen: Mark) {
        self.chrome = chrome
        self.zen = zen
    }
}

/// 'before' is the expected browser value immediately before this operation.
/// When a record is moved and renamed, the second operation expects the result
/// of the first. A nil 'before' means create and a nil 'after' means delete.
public struct BookmarkOperation: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case create, update, move, delete
    }

    public let id: String
    public let side: Side
    public let kind: Kind
    public var before: Mark?
    public var after: Mark?

    public init(id: String, side: Side, kind: Kind, before: Mark?, after: Mark?) {
        self.id = id
        self.side = side
        self.kind = kind
        self.before = before
        self.after = after
    }

    init(_ side: Side, _ kind: Kind, before: Mark?, after: Mark?) {
        let node = before?.id ?? after?.id ?? ""
        self.init(id: "\(side.rawValue).\(kind.rawValue).\(node)",
                  side: side, kind: kind, before: before, after: after)
    }
}

public struct BookmarkConflict: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let reason: String
    public let original: Mark
    public let chrome: Mark?
    public let zen: Mark?
}

public struct BookmarkMergeError: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

public struct BookmarkPlan: Codable, Equatable, Sendable {
    public let operations: [BookmarkOperation]
    public let conflicts: [BookmarkConflict]
    public let isBulkDeletion: Bool
    public let isFirstSync: Bool
    public let baseline: BookmarkBaseline
    public let chrome: Snapshot
    public let zen: Snapshot

    /// Compare the complete resulting forests, not just successful callbacks.
    /// Browser order is deliberately local. All IDs, parents, titles and URLs
    /// must match, and a change in exclusions invalidates the preview.
    public func verified(
        chrome: Snapshot,
        zen: Snapshot,
        chromeIDs: [String: String] = [:],
        zenIDs: [String: String] = [:]
    ) throws -> BookmarkBaseline {
        guard conflicts.isEmpty else {
            throw BookmarkMergeError("还有书签冲突未解决，不能保存同步记录。")
        }
        try verify(side: .chrome, expected: self.chrome, actual: chrome, ids: chromeIDs)
        try verify(side: .zen, expected: self.zen, actual: zen, ids: zenIDs)
        let result = BookmarkBaseline(pairs: baseline.pairs.map {
            BookmarkPair(chrome: $0.chrome.replacingIDs(chromeIDs), zen: $0.zen.replacingIDs(zenIDs))
        })
        try BookmarkMerger.validate(result)
        guard result.pairs.count == chrome.items.count, result.pairs.count == zen.items.count,
              Set(result.pairs.map(\.chrome)) == Set(chrome.items),
              Set(result.pairs.map(\.zen)) == Set(zen.items) else {
            throw BookmarkMergeError("书签配对记录与回读结果不一致，请重新预览。")
        }
        return result
    }

    private func verify(side: Side, expected: Snapshot, actual: Snapshot, ids: [String: String]) throws {
        _ = try BookmarkForest(snapshot: actual, name: side.title)
        let temporary = Set(expected.items.lazy.map(\.id).filter { $0.hasPrefix("@new.") })
        let removed = Set(operations.lazy.filter { $0.side == side && $0.kind == .delete }.compactMap { $0.before?.id })
        guard Set(ids.keys) == temporary, Set(ids.values).count == ids.count,
              ids.values.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("@") && !removed.contains($0) }) else {
            throw BookmarkMergeError("\(side.title) 新增书签的编号回执不完整或有重复，请重新读取。")
        }
        guard expected.items.count == actual.items.count,
              Set(expected.items.map { $0.replacingIDs(ids) }) == Set(actual.items),
              Set(expected.excluded) == Set(actual.excluded),
              Set(expected.protectedFolders ?? []) == Set(actual.protectedFolders ?? []) else {
            throw BookmarkMergeError("\(side.title) 回读内容与预期不一致，未更新同步记录。请重新预览。")
        }
    }
}

extension Mark {
    func replacingIDs(_ ids: [String: String]) -> Mark {
        Mark(id: ids[id] ?? id, parent: ids[parent] ?? parent, title: title, url: url)
    }
}
