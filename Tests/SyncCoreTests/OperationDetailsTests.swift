import XCTest
@testable import SyncCore

final class OperationDetailsTests: XCTestCase {
    private let originalURL = "https://example.invalid/a"
    private let newURL = "https://example.invalid/b"

    private func mark(_ id: String, parent: String = "@bar", title: String = "旧标题") -> Mark {
        Mark(id: id, parent: parent, title: title, url: originalURL)
    }

    private func preview(_ chrome: [Mark], _ zen: [Mark], baseline: [BookmarkPair]? = nil) throws -> (BookmarkPlan, OperationDetails) {
        let input = Snapshots(chrome: Snapshot(items: chrome), zen: Snapshot(items: zen))
        let plan = try BookmarkMerger.plan(chrome: input.chrome, zen: input.zen, baseline: baseline.map { BookmarkBaseline(pairs: $0) })
        return (plan, OperationDetails(initial: input, plan: plan))
    }

    func testReboundUsesCurrentTitleAndPreservesUnselectedRoot() throws {
        let saved = BrowserLink(instance: "profile", bar: RootRef(id: "a", title: "旧标题", kind: .bar), other: nil)
        let current = RootRef(id: "a", title: "Bookmarks bar", kind: .bar)
        let roots = [RootRef(id: "other", title: "Other", kind: .other), current,
                     RootRef(id: "cloud", title: "Bookmarks bar", kind: .bar, syncing: true)]
        let result = try XCTUnwrap(saved.rebound(instance: "profile", roots: roots))
        XCTAssertEqual(result.bar, current)
        XCTAssertNil(result.other)
        XCTAssertEqual(result.signature, ["@bar"])
    }

    func testReboundRejectsChangedScopeAndAmbiguousRoots() {
        let saved = BrowserLink(instance: "p", bar: nil, other: RootRef(id: "1", title: "其他", kind: .other, syncing: true))
        let root = RootRef(id: "1", title: "Other", kind: .other, syncing: true)
        XCTAssertNil(saved.rebound(instance: "different", roots: [root]))
        XCTAssertNil(saved.rebound(instance: "p", roots: [root, root]))
        XCTAssertNil(saved.rebound(instance: "p", roots: [RootRef(id: "1", title: "", kind: .bar, syncing: true)]))
        XCTAssertNil(saved.rebound(instance: "p", roots: [RootRef(id: "1", title: "", kind: .other)]))
        XCTAssertNil(saved.rebound(instance: "p", roots: [RootRef(id: "2", title: "", kind: .other, syncing: true)]))
    }

    func testMoveThenRenameUnderNewParentUsesCorrectVersionForEachStep() throws {
        let pair = BookmarkPair(chrome: mark("c"), zen: mark("z"))
        let folder = Mark(id: "created", parent: "@other", title: "新文件夹")
        let updated = Mark(id: "c", parent: folder.id, title: "新标题", url: newURL)
        let (plan, detail) = try preview([folder, updated], [pair.zen], baseline: [pair])
        XCTAssertEqual(plan.operations.map(\.kind), [.create, .move, .update])
        let create = plan.operations[0], move = plan.operations[1], update = plan.operations[2]
        XCTAssertNil(detail.before(create))
        XCTAssertEqual(detail.after(create)?.path, "其他书签")
        XCTAssertTrue(detail.after(create)?.identifier.hasPrefix("待新增") == true)
        XCTAssertEqual(detail.before(move)?.path, "书签栏")
        XCTAssertEqual(detail.after(move)?.path, "其他书签 › 新文件夹")
        XCTAssertEqual(detail.after(move)?.item.title, "旧标题")
        XCTAssertEqual(detail.before(update)?.path, detail.after(move)?.path)
        XCTAssertEqual(detail.before(update)?.item.url, originalURL)
        XCTAssertEqual(detail.after(update)?.item.title, "新标题")
        XCTAssertEqual(detail.after(update)?.item.url, newURL)
        XCTAssertEqual(detail.after(update)?.item.id, "z")
    }

    func testDeleteIdenticalSiblingShowsExactOrdinalIDAndPath() throws {
        let a = BookmarkPair(chrome: mark("c1"), zen: mark("z1"))
        let b = BookmarkPair(chrome: mark("c2"), zen: mark("z2"))
        let (plan, detail) = try preview([a.chrome], [a.zen, b.zen], baseline: [a, b])
        let deletion = try XCTUnwrap(plan.operations.first)
        XCTAssertEqual(deletion.side, .zen)
        XCTAssertEqual(deletion.kind, .delete)
        let location = try XCTUnwrap(detail.before(deletion))
        XCTAssertEqual(location.item, b.zen)
        XCTAssertEqual(location.path, "书签栏")
        XCTAssertEqual(location.duplicate, "同名 2/2")
        XCTAssertTrue(location.identifier.contains("z2"))
        XCTAssertNil(detail.after(deletion))
    }

    func testIdenticalDirectoryNamesRemainDistinguishableAfterDelete() throws {
        let folders = (1...2).map { index in
            BookmarkPair(chrome: Mark(id: "c\(index)", parent: "@bar", title: "工作"),
                         zen: Mark(id: "z\(index)", parent: "@bar", title: "工作"))
        }
        let links = (1...2).map { index in
            BookmarkPair(chrome: mark("a\(index)", parent: "c\(index)"), zen: mark("b\(index)", parent: "z\(index)"))
        }
        let (plan, detail) = try preview(folders.map(\.chrome), (folders + links).map(\.zen), baseline: folders + links)
        let paths = Set(plan.operations.compactMap { detail.before($0)?.path })
        XCTAssertEqual(paths, ["书签栏 › 工作〔同名 1/2〕", "书签栏 › 工作〔同名 2/2〕"])
    }

    func testConflictShowsOriginalAndEachSidesActualValuesIncludingRemovedParent() throws {
        let old = BookmarkPair(chrome: Mark(id: "c1", parent: "@bar", title: "原目录"),
                               zen: Mark(id: "z1", parent: "@bar", title: "原目录"))
        let pair = BookmarkPair(chrome: mark("a", parent: "c1"), zen: mark("b", parent: "z1"))
        // The same local folder ID on different sides describes two different folders.
        let a = Mark(id: "same", parent: "@bar", title: "左")
        let b = Mark(id: "same", parent: "@other", title: "右")
        let left = Mark(id: "a", parent: a.id, title: "左改名", url: newURL)
        let right = mark("b", parent: b.id, title: "右改名")
        let (plan, detail) = try preview([a, left], [b, right], baseline: [old, pair])
        let conflict = try XCTUnwrap(plan.conflicts.first)
        XCTAssertEqual(detail.original(conflict).item, pair.chrome)
        XCTAssertEqual(detail.original(conflict).path, "书签栏 › 原目录")
        XCTAssertEqual(detail.candidate(.chrome, for: conflict)?.item, left)
        XCTAssertEqual(detail.candidate(.chrome, for: conflict)?.path, "书签栏 › 左")
        XCTAssertEqual(detail.candidate(.zen, for: conflict)?.item, right)
        XCTAssertEqual(detail.candidate(.zen, for: conflict)?.path, "其他书签 › 右")
    }

    func testDeleteVersusEditDoesNotInventAPathOnTheDeletedSide() throws {
        let pair = BookmarkPair(chrome: mark("a"), zen: mark("b"))
        let (plan, detail) = try preview([], [mark("b", parent: "@other", title: "已修改")], baseline: [pair])
        let conflict = try XCTUnwrap(plan.conflicts.first)
        XCTAssertNil(detail.candidate(.chrome, for: conflict))
        XCTAssertEqual(detail.original(conflict).path, "书签栏")
        XCTAssertEqual(detail.candidate(.zen, for: conflict)?.path, "其他书签")
    }

    func testRenamedParentShowsBothOriginalAndProjectedPaths() throws {
        let folder = BookmarkPair(chrome: Mark(id: "c", parent: "@bar", title: "过去"),
                                  zen: Mark(id: "z", parent: "@bar", title: "过去"))
        let pair = BookmarkPair(chrome: mark("a", parent: "c"), zen: mark("b", parent: "z"))
        let (plan, detail) = try preview([Mark(id: "c", parent: "@bar", title: "现在"),
                                         mark("a", parent: "c", title: "新书签名")],
                                        [folder.zen, pair.zen], baseline: [folder, pair])
        let child = try XCTUnwrap(plan.operations.first(where: { $0.before?.id == "b" }))
        XCTAssertEqual(detail.before(child)?.path, "书签栏 › 过去")
        XCTAssertEqual(detail.after(child)?.path, "书签栏 › 现在")
    }

    func testDeepProjectedPathsRemainCompleteAndEscapeLiteralSeparators() throws {
        var items = [Mark(id: "0", parent: "@other", title: "A › B")]
        for i in 1...64 { items.append(Mark(id: "\(i)", parent: "\(i-1)", title: "第\(i)层")) }
        items.append(mark("target", parent: "64"))
        let (plan, detail) = try preview([], items)
        let last = try XCTUnwrap(plan.operations.last)
        let location = try XCTUnwrap(detail.after(last))
        XCTAssertTrue(location.path.hasPrefix("其他书签 › A \\› B › 第1层"))
        XCTAssertTrue(location.path.hasSuffix("第64层"))
        XCTAssertFalse(location.path.contains("未知目录"))
    }
}
