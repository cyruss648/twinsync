import Foundation

public extension Side {
    var browser: VaultBrowser { self == .chrome ? .chrome : .zen }
    func label(for peer: Side) -> String { self == peer ? title : "资料库" }
    func relabel(_ text: String) -> String {
        text.replacingOccurrences(of: other.title, with: "资料库")
    }
}

@MainActor
public final class LibraryPeer: BookClient {
    public let side: Side
    public let instance = "library"
    public let roots: [RootRef]
    public let link: BrowserLink
    private var content: Snapshot
    private let checkRevision: () -> Bool

    public init(remote: Side, link: BrowserLink, catalogue: Catalogue,
                checkRevision: @escaping () -> Bool = { true }) {
        self.side = remote.other
        let bar = link.bar.map { _ in RootRef(id: "bar", title: "书签栏", kind: .bar) }
        let other = link.other.map { _ in RootRef(id: "other", title: "其他书签", kind: .other) }
        roots = [bar, other].compactMap { $0 }
        self.link = BrowserLink(instance: instance, bar: bar, other: other)
        self.content = catalogue.scope(link.signature)
        self.checkRevision = checkRevision
    }

    public func pair(with remote: any BookClient, boundTo remoteLink: BrowserLink) throws -> Clients {
        var links = LinkPair()
        links[remote.side] = remoteLink
        links[side] = link
        return try Clients(chrome: remote.side == .chrome ? remote : self,
                           zen: remote.side == .zen ? remote : self, links: links)
    }
    public func read(_ link: BrowserLink) async throws -> Snapshot {
        guard self.link == link, checkRevision() else { throw Problem("资料库已有新内容，请重新核对。") }
        return content
    }
    // Apply to a staging copy only. Commit it with the verified mapping in one atomic save.
    public func apply(_ batch: [BookmarkOperation], link: BrowserLink) async throws -> [String: String] {
        guard self.link == link, checkRevision() else { throw Problem("资料库已变化，请重新核对。") }
        let index = BookIndex(content.items)
        var orderedIDs = content.items.map(\.id)
        var map = index.byID
        var created: [String: String] = [:]
        for op in batch {
            guard op.side == side else { throw Problem("写入方向不匹配。") }
            if op.kind == .create, let new = op.after {
                let id = UUID().uuidString
                created[new.id] = id
                orderedIDs.append(id)
            }
            let before = op.before?.resolved(created)
            let after = op.after?.resolved(created)
            guard let id = before?.id ?? after?.id, map[id] == before else { throw Problem("资料库快照已过期。") }
            map[id] = after
        }
        let next = Snapshot(items: orderedIDs.compactMap { map[$0] }, excluded: content.excluded)
        _ = try BookmarkForest(snapshot: next, name: "资料库")
        content = next
        return created
    }
}
