import Foundation

public struct Snapshots: Codable, Equatable, Sendable {
    public var chrome: Snapshot
    public var zen: Snapshot
    public init(chrome: Snapshot, zen: Snapshot) {
        self.chrome = chrome
        self.zen = zen
    }
    public subscript(_ side: Side) -> Snapshot {
        get { side == .chrome ? chrome : zen }
        set {
            if side == .chrome { chrome = newValue } else { zen = newValue }
        }
    }
    public func matches(_ other: Snapshots) -> Bool {
        Side.allCases.allSatisfy { side in
            let a = self[side], b = other[side]
            return a.items.count == b.items.count && Set(a.items) == Set(b.items)
                && Set(a.excluded) == Set(b.excluded)
                && Set(a.protectedFolders ?? []) == Set(b.protectedFolders ?? [])
        }
    }
}

@MainActor
public protocol BookClient: AnyObject {
    var side: Side { get }
    var instance: String { get }
    var roots: [RootRef] { get }
    func read(_ link: BrowserLink) async throws -> Snapshot
    func apply(_ batch: [BookmarkOperation], link: BrowserLink) async throws -> [String: String]
}

public struct Checkpoint: Equatable {
    public let baseline: BookmarkBaseline
    public let snapshots: Snapshots
}

@MainActor
public struct Clients {
    private let chrome: any BookClient
    private let zen: any BookClient
    private let cLink: BrowserLink
    private let zLink: BrowserLink
    public init(chrome: any BookClient, zen: any BookClient, links: LinkPair) throws {
        guard let c = links.chrome, let z = links.zen, links.ready,
              chrome.side == .chrome, zen.side == .zen,
              c.accepts(instance: chrome.instance, roots: chrome.roots),
              z.accepts(instance: zen.instance, roots: zen.roots)
        else { throw Problem("浏览器配置或根目录已变化。请重新核对配对和同步范围。") }
        self.chrome = chrome
        self.zen = zen
        self.cLink = c
        self.zLink = z
    }
    public func read() async throws -> Snapshots {
        async let left = chrome.read(cLink)
        async let right = zen.read(zLink)
        let snapshots = try await Snapshots(chrome: left, zen: right)
        for side in Side.allCases {
            let snapshot = snapshots[side]
            let items = snapshot.items
            let ids = Set(items.map(\.id))
            let validRoots = side == .chrome ? cLink.signature : zLink.signature
            guard ids.count == items.count, ids.isDisjoint(with: snapshot.excluded), items.allSatisfy({
                !$0.id.isEmpty && !$0.id.hasPrefix("@") &&
                ($0.parent.hasPrefix("@") ? validRoots.contains($0.parent) : ids.contains($0.parent))
            }) else { throw Problem("\(side.title) 返回了范围不匹配或不完整的书签，已暂停。") }
        }
        return snapshots
    }

    // Read -> compare -> durable journal -> bounded batches -> read both sides
    // after each batch. A failed or missing acknowledgement is never replayed.
    public func execute(plan: BookmarkPlan, expected: Snapshots,
                        validate: () throws -> Void = {}, beforeWriting: () throws -> Void) async throws -> Checkpoint {
        guard plan.conflicts.isEmpty else { throw Problem("请先处理全部冲突。") }
        try validate()
        var actual = try await read()
        try validate()
        guard expected.matches(actual) else { throw Problem("预览后书签已变化。请刷新预览再确认。") }
        if !plan.operations.isEmpty { try beforeWriting() }
        var mappings: [Side: [String: String]] = [.chrome: [:], .zen: [:]]
        var offset = 0
        let encoder = JSONEncoder()
        while offset < plan.operations.count {
            let side = plan.operations[offset].side
            let peer = side == .chrome ? chrome : zen
            let link = side == .chrome ? cLink : zLink
            var ids = mappings[side, default: [:]]
            var batch: [BookmarkOperation] = []
            var size = 0
            while offset < plan.operations.count, batch.count < 180 {
                var op = plan.operations[offset]
                if op.side != side { break }
                op.before = op.before?.resolved(ids)
                op.after = op.after?.resolved(ids)
                let length = try encoder.encode(op).count + 1
                guard length < 400 * 1024 else { throw Problem("单条书签过长，无法安全写入。") }
                if size + length > 400 * 1024 { break }
                size += length
                batch.append(op)
                offset += 1
            }
            try validate()
            let created = try await peer.apply(batch, link: link)
            try validate()
            let pending = Set(batch.compactMap { $0.kind == .create ? $0.after?.id : nil })
            guard Set(created.keys) == pending, Set(created.values).count == created.count,
                  created.values.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("@") }) else {
                throw Problem("新增书签的回执不完整，已停止后续操作。")
            }
            ids.merge(created) { previous, _ in previous }
            mappings[side] = ids
            var shadow = Dictionary(uniqueKeysWithValues: actual[side].items.map { ($0.id, $0) })
            for op in batch {
                let before = op.before?.resolved(ids)
                let after = op.after?.resolved(ids)
                guard let id = after?.id ?? before?.id, shadow[id] == before else {
                    throw Problem("写入回执和预览不一致，请先核对现状。")
                }
                shadow[id] = after
            }
            actual[side].items = Array(shadow.values)
            let verified = try await read()
            try validate()
            guard actual.matches(verified) else {
                throw Problem("操作期间出现其他修改。已停止写入，请核对两端书签。")
            }
            actual = verified
        }
        let baseline = try plan.verified(chrome: actual.chrome, zen: actual.zen,
                                         chromeIDs: mappings[.chrome] ?? [:], zenIDs: mappings[.zen] ?? [:])
        return Checkpoint(baseline: baseline, snapshots: actual)
    }
}

public extension Mark {
    func resolved(_ ids: [String: String]) -> Mark {
        Mark(id: ids[id] ?? id, parent: ids[parent] ?? parent, title: title, url: url)
    }
}

public extension BookmarkPlan {
    var deletions: Int { operations.lazy.filter { $0.kind == .delete }.count }
    var creations: Int { operations.lazy.filter { $0.kind == .create }.count }
    var modifications: Int { operations.count - creations - deletions }
}
