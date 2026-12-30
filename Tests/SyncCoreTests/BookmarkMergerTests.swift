import XCTest
import SyncCore

private func link(_ id: String, _ title: String, in parent: String = "@bar", url: String? = nil) -> Mark {
    Mark(id: id, parent: parent, title: title, url: url ?? "https://example.test/\(title.utf8.count)")
}

private func folder(_ id: String, _ title: String, in parent: String = "@bar") -> Mark {
    Mark(id: id, parent: parent, title: title)
}

/// An independent, in-memory model of the extension's ordered bookmark API.
/// Rejects stale preconditions, nonempty deletes and temporary folder loops.
private struct BrowserFixture {
    let side: Side
    var snapshot: Snapshot
    var ids: [String: String] = [:]
    var counter = 0

    mutating func apply(_ operations: [BookmarkOperation]) throws {
        for operation in operations where operation.side == side {
            if operation.kind == .create {
                let temporary = try XCTUnwrap(operation.after?.id)
                XCTAssertTrue(temporary.hasPrefix("@new."))
                XCTAssertNil(ids[temporary])
                var candidate: String
                repeat {
                    counter += 1
                    candidate = side.rawValue + "native" + String(counter)
                } while snapshot.items.contains { $0.id == candidate }
                ids[temporary] = candidate
            }
            let before = operation.before.map(resolve)
            let after = operation.after.map(resolve)
            if let next = after {
                var seen = Set([next.id])
                var parent = next.parent
                while parent != "@bar" && parent != "@other" {
                    guard seen.insert(parent).inserted else {
                        XCTFail("Invalid intermediate folder cycle")
                        return
                    }
                    parent = try XCTUnwrap(snapshot.items.first { $0.id == parent && $0.folder }).parent
                }
            }
            if let old = before {
                let index = try XCTUnwrap(snapshot.items.firstIndex { $0.id == old.id })
                XCTAssertEqual(snapshot.items[index], old)
                switch operation.kind {
                case .create:
                    XCTFail("Create with an existing item")
                case .delete:
                    XCTAssertNil(after)
                    XCTAssertFalse(snapshot.items.contains { $0.parent == old.id })
                    snapshot.items.remove(at: index)
                case .move:
                    let moved = try XCTUnwrap(after)
                    XCTAssertEqual(moved.id, old.id)
                    XCTAssertEqual(moved.url, old.url)
                    XCTAssertEqual(moved.title, old.title)
                    XCTAssertNotEqual(moved.parent, old.parent)
                    snapshot.items[index].parent = moved.parent
                case .update:
                    let updated = try XCTUnwrap(after)
                    XCTAssertEqual(updated.id, old.id)
                    XCTAssertEqual(updated.parent, old.parent)
                    XCTAssertEqual(updated.folder, old.folder)
                    snapshot.items[index] = updated
                }
            } else {
                XCTAssertEqual(operation.kind, .create)
                let new = try XCTUnwrap(after)
                XCTAssertFalse(snapshot.items.contains { $0.id == new.id })
                snapshot.items.append(new)
            }
        }
    }

    private func resolve(_ mark: Mark) -> Mark {
        Mark(id: ids[mark.id] ?? mark.id, parent: ids[mark.parent] ?? mark.parent,
             title: mark.title, url: mark.url)
    }
}

private struct PairFixture {
    var chrome: Snapshot
    var zen: Snapshot
    var baseline: BookmarkBaseline?

    init(chrome: [Mark] = [], zen: [Mark] = []) {
        self.chrome = Snapshot(items: chrome)
        self.zen = Snapshot(items: zen)
    }

    func plan(_ resolutions: [String: Side] = [:]) throws -> BookmarkPlan {
        try BookmarkMerger.plan(chrome: chrome, zen: zen, baseline: baseline, resolutions: resolutions)
    }

    mutating func apply(_ plan: BookmarkPlan) throws {
        XCTAssertTrue(plan.conflicts.isEmpty)
        XCTAssertEqual(Set(plan.operations.map(\.id)).count, plan.operations.count)
        var a = BrowserFixture(side: .chrome, snapshot: chrome)
        var b = BrowserFixture(side: .zen, snapshot: zen)
        try a.apply(plan.operations)
        try b.apply(plan.operations)
        baseline = try plan.verified(chrome: a.snapshot, zen: b.snapshot, chromeIDs: a.ids, zenIDs: b.ids)
        chrome = a.snapshot
        zen = b.snapshot
        let next = try self.plan()
        XCTAssertFalse(next.isFirstSync)
        XCTAssertTrue(next.operations.isEmpty)
        XCTAssertTrue(next.conflicts.isEmpty)
    }

    static func standard() throws -> Self {
        let a = [folder("f", "项目"), link("a", "资料", in: "f"), folder("g", "归档", in: "@other"),
                 link("b", "常用", in: "@other")]
        let b = [folder("zf", "项目"), link("za", "资料", in: "zf"), folder("zg", "归档", in: "@other"),
                 link("zb", "常用", in: "@other")]
        var state = PairFixture(chrome: a, zen: b)
        let initial = try state.plan()
        XCTAssertTrue(initial.isFirstSync)
        XCTAssertTrue(initial.operations.isEmpty)
        try state.apply(initial)
        return state
    }
}

final class BookmarkMergerTests: XCTestCase {
    func testFirstRunMergesBothRootsAndPreservesEmptyFoldersAndRepeatedURLs() throws {
        let url = "https://example.test/a?tag=z&tag=c#fragment"
        var state = PairFixture(chrome: [
            link("a", "标签", in: "f", url: url), link("b", "标签", in: "f", url: url),
            folder("f", "A/B"), folder("e", ""), link("x", "标签", in: "@other", url: url)
        ], zen: [
            folder("h", "A/B"), link("a", "标签", in: "h", url: url),
            link("b", "不同名称", in: "h", url: url), link("x", "标签", in: "h", url: url + "2")
        ])
        let plan = try state.plan()
        XCTAssertEqual(plan.operations.count, 5)
        XCTAssertTrue(plan.operations.allSatisfy { $0.kind == .create })
        try state.apply(plan)
        XCTAssertEqual(state.chrome.items.count, 7)
        XCTAssertEqual(state.zen.items.filter { $0.parent == "h" && $0.url == url && $0.title == "标签" }.count, 2)
        XCTAssertTrue(state.zen.items.contains { $0.folder && $0.title.isEmpty })
    }

    func testFreshDuplicateFolderNamesAcrossEndsRequireDisambiguation() throws {
        let state = PairFixture(chrome: [folder("a", "研发"), folder("b", "研发")], zen: [folder("c", "研发")])
        XCTAssertThrowsError(try state.plan()) { error in
            XCTAssertTrue(error.localizedDescription.contains("同名"))
        }
        let reverse = PairFixture(chrome: state.zen.items, zen: state.chrome.items)
        XCTAssertThrowsError(try reverse.plan())
        var unambiguous = PairFixture(chrome: state.chrome.items)
        try unambiguous.apply(unambiguous.plan())
        XCTAssertEqual(unambiguous.zen.items.count, 2)
    }

    func testIdenticalLocalIDsDoNotJoinUnrelatedBookmarksOrCollapsePaths() throws {
        var state = PairFixture(
            chrome: [folder("same", "A/B"), link("x", "叶子", in: "same")],
            zen: [folder("same", "A"), folder("sub", "B", in: "same"), link("x", "叶子", in: "sub")]
        )
        try state.apply(state.plan())
        XCTAssertEqual(state.chrome.items.count, 5)
        XCTAssertEqual(state.zen.items.filter { $0.title == "叶子" }.count, 2)
    }

    func testBothDirectionsAddDeleteAndDeleteLastWithoutResurrection() throws {
        for source in Side.allCases {
            var state = PairFixture()
            let new = link("s", "唯一书签", in: "@other")
            if source == .chrome { state.chrome.items = [new] } else { state.zen.items = [new] }
            let add = try state.plan()
            XCTAssertEqual(add.operations.map(\.side), [source.other])
            try state.apply(add)
            if source == .chrome { state.zen.items = [] } else { state.chrome.items = [] }
            let deletion = try state.plan()
            XCTAssertTrue(deletion.isBulkDeletion)
            XCTAssertEqual(deletion.operations.map(\.side), [source])
            XCTAssertEqual(deletion.operations.map(\.kind), [.delete])
            try state.apply(deletion)
            XCTAssertEqual(state.baseline?.pairs.count, 0)
            XCTAssertTrue(state.chrome.items.isEmpty && state.zen.items.isEmpty)
        }
    }

    func testSimultaneousAddsPairByMultiplicityAndChangesToParentTitleDoNotMatter() throws {
        var state = try PairFixture.standard()
        state.chrome.items[0].title = "改名"
        state.chrome.items += [link("1", "共同新增", in: "f"), link("2", "共同新增", in: "f")]
        state.zen.items += [link("one", "共同新增", in: "zf")]
        let plan = try state.plan()
        XCTAssertEqual(plan.operations.map(\.kind), [.update, .create])
        try state.apply(plan)
        XCTAssertEqual(state.zen.items.filter { $0.title == "共同新增" }.count, 2)
        XCTAssertEqual(state.zen.items[0].title, "改名")
    }

    func testIndependentEditsAndMoveIntoFreshFolderUseCorrectIntermediateValues() throws {
        var state = try PairFixture.standard()
        state.chrome.items.append(folder("new", "新目录", in: "g"))
        state.chrome.items[1] = link("a", "新标题", in: "new", url: "https://new.example.test/")
        state.zen.items[3].title = "另一端的改动"
        let plan = try state.plan()
        let right = plan.operations.filter { $0.side == .zen }
        XCTAssertEqual(right.map(\.kind), [.create, .move, .update])
        XCTAssertEqual(right[1].after?.parent, right[0].after?.id)
        XCTAssertEqual(right[2].before, right[1].after)
        try state.apply(plan)
        XCTAssertEqual(state.chrome.items[3].title, "另一端的改动")
        XCTAssertEqual(state.zen.items[1].title, "新标题")
    }

    func testDeleteOnBothEndsRetiresPairWithoutWritesAndMatchingEditsAdvanceBaseline() throws {
        var state = try PairFixture.standard()
        state.chrome.items.remove(at: 1)
        state.zen.items.remove(at: 1)
        state.chrome.items[0].title = "相同改名"
        state.zen.items[0].title = "相同改名"
        let plan = try state.plan()
        XCTAssertTrue(plan.operations.isEmpty)
        try state.apply(plan)
        XCTAssertEqual(state.baseline?.pairs.count, 3)
        XCTAssertTrue(state.baseline?.pairs.contains { $0.zen.title == "相同改名" } == true)
    }

    func testConflictsHaveIndependentDecisionsAndCannotBePartiallyApplied() throws {
        var state = try PairFixture.standard()
        state.chrome.items[1].title = "Chrome 标题"
        state.zen.items[1].title = "Zen 标题"
        state.chrome.items.removeLast()
        state.zen.items[3].url = "https://changed.example.test/"
        let blocked = try state.plan()
        XCTAssertEqual(blocked.conflicts.count, 2)
        XCTAssertTrue(blocked.operations.isEmpty)
        XCTAssertThrowsError(try blocked.verified(chrome: state.chrome, zen: state.zen))
        let first = try XCTUnwrap(blocked.conflicts.first { $0.chrome != nil })
        let second = try XCTUnwrap(blocked.conflicts.first { $0.chrome == nil })
        let partial = try state.plan([first.id: .chrome])
        XCTAssertEqual(partial.conflicts, [second])
        XCTAssertTrue(partial.operations.isEmpty)
        var deleteVersion = state
        try deleteVersion.apply(deleteVersion.plan([first.id: .zen, second.id: .chrome]))
        XCTAssertEqual(deleteVersion.chrome.items[1].title, "Zen 标题")
        XCTAssertEqual(deleteVersion.zen.items.count, 3)
        try state.apply(state.plan([first.id: .chrome, second.id: .zen]))
        XCTAssertEqual(state.zen.items[1].title, "Chrome 标题")
        XCTAssertTrue(state.chrome.items.contains { $0.url == "https://changed.example.test/" })
    }

    func testDeletedFolderProtectsOppositeNewAndEditedDescendantsAsOneChoice() throws {
        var state = try PairFixture.standard()
        state.chrome.items.removeFirst(2)
        state.zen.items.append(folder("nested", "子目录", in: "zf"))
        state.zen.items.append(link("extra", "新增", in: "nested"))
        state.zen.items[1].title = "已编辑"
        let blocked = try state.plan()
        XCTAssertEqual(blocked.conflicts.count, 1)
        let conflict = try XCTUnwrap(blocked.conflicts.first)
        XCTAssertTrue(conflict.original.folder)
        XCTAssertNil(conflict.chrome)
        var deleting = state
        let deletion = try deleting.plan([conflict.id: .chrome])
        XCTAssertEqual(deletion.operations.count, 4)
        XCTAssertEqual(deletion.operations.last?.before?.id, "zf")
        XCTAssertTrue(deletion.operations.allSatisfy { $0.kind == .delete })
        try deleting.apply(deletion)
        let restoring = try state.plan([conflict.id: .zen])
        XCTAssertTrue(restoring.operations.allSatisfy { $0.kind == .create })
        try state.apply(restoring)
        XCTAssertEqual(state.chrome.items.count, 6)
    }

    func testMovedInChildIsKeptAtOriginalLocationWhenChoosingDeletingSide() throws {
        var state = try PairFixture.standard()
        state.chrome.items[3].parent = "f"
        state.zen.items.removeFirst(2)
        let blocked = try state.plan()
        let id = try XCTUnwrap(blocked.conflicts.first?.id)
        let result = try state.plan([id: .zen])
        XCTAssertEqual(result.operations.map(\.kind), [.move, .delete, .delete])
        try state.apply(result)
        XCTAssertEqual(state.chrome.items.first { $0.id == "b" }?.parent, "@other")
    }

    func testMovingChildOutThenRemovingFolderDoesNotDeleteThatChild() throws {
        var state = try PairFixture.standard()
        state.chrome.items[1].parent = "g"
        state.chrome.items.removeFirst()
        let result = try state.plan()
        XCTAssertEqual(result.operations.map(\.kind), [.move, .delete])
        try state.apply(result)
        XCTAssertEqual(state.zen.items.first { $0.id == "za" }?.parent, "zg")
    }

    func testOpposingMovesRequireChoiceAndDoNotCreateCycles() throws {
        for choice in Side.allCases {
            var state = try PairFixture.standard()
            state.chrome.items[0].parent = "g"
            state.zen.items[2].parent = "zf"
            let blocked = try state.plan()
            let first = try XCTUnwrap(blocked.conflicts.first)
            XCTAssertTrue(first.reason.contains("循环"))
            let chosen = try state.plan([first.id: choice])
            XCTAssertEqual(chosen.operations.count, 2)
            XCTAssertEqual(chosen.operations.map(\.side), [choice.other, choice.other])
            try state.apply(chosen)
        }
    }

    func testReorderAndSnapshotCollectionOrderDoNotTriggerMoves() throws {
        var state = try PairFixture.standard()
        state.chrome.items.reverse()
        state.zen.items.swapAt(1, 2)
        let plan = try state.plan()
        XCTAssertTrue(plan.operations.isEmpty)
        _ = try plan.verified(chrome: state.chrome, zen: state.zen)
    }

    func testExcludedPreviouslyPairedIDIsNeverTreatedAsDeletion() throws {
        var state = try PairFixture.standard()
        state.chrome.items.remove(at: 1)
        state.chrome.excluded = ["a"]
        XCTAssertThrowsError(try state.plan()) { error in
            XCTAssertTrue(error.localizedDescription.contains("同步范围"))
        }
        state.chrome.excluded = ["unrelated"]
        state.zen.items[1] = folder("za", "类型变化", in: "zf")
        XCTAssertThrowsError(try state.plan())
    }

    func testBrokenTreesAndBaselineAreRejectedBeforePlanningWrites() throws {
        let empty = Snapshot(items: [])
        let malformed = [
            Snapshot(items: [link("a", "重复"), link("a", "重复")]),
            Snapshot(items: [link("@bar", "保留编号")]),
            Snapshot(items: [link("a", "丢失父级", in: "unknown")]),
            Snapshot(items: [link("a", "不是目录"), link("b", "子项", in: "a")]),
            Snapshot(items: [folder("a", "A", in: "b"), folder("b", "B", in: "a")]),
            Snapshot(items: [link("a", "重叠")], excluded: ["a"]),
            Snapshot(items: [link("a", "本地地址", url: "file:///tmp/example")]),
            Snapshot(items: [link("a", "含用户信息", url: "https://user@example.test/")]),
            Snapshot(items: [link("a", "含换行", url: "https://example.test/\n")]),
            Snapshot(items: [link("a", "无主机", url: "https://")])
        ]
        for input in malformed {
            XCTAssertThrowsError(try BookmarkMerger.plan(chrome: input, zen: empty))
        }
        var state = try PairFixture.standard()
        state.baseline?.pairs[0].zen.title = "被改坏的记录"
        XCTAssertThrowsError(try state.plan())
        var duplicate = try PairFixture.standard()
        let pair = try XCTUnwrap(duplicate.baseline?.pairs[0])
        duplicate.baseline?.pairs.append(pair)
        XCTAssertThrowsError(try duplicate.plan())
    }

    func testVerificationRequiresExactIDsAndContentButIgnoresOrder() throws {
        let state = PairFixture(chrome: [folder("f", "文件夹"), link("l", "书签", in: "f")])
        let plan = try state.plan()
        var target = BrowserFixture(side: .zen, snapshot: state.zen)
        try target.apply(plan.operations)
        target.snapshot.items.reverse()
        XCTAssertThrowsError(try plan.verified(chrome: state.chrome, zen: target.snapshot))
        var wrong = target.ids
        wrong["extra"] = "not-created"
        XCTAssertThrowsError(try plan.verified(chrome: state.chrome, zen: target.snapshot, zenIDs: wrong))
        wrong = target.ids.mapValues { _ in "duplicate" }
        XCTAssertThrowsError(try plan.verified(chrome: state.chrome, zen: target.snapshot, zenIDs: wrong))
        var changed = target.snapshot
        changed.items[0].parent = "@other"
        XCTAssertThrowsError(try plan.verified(chrome: state.chrome, zen: changed, zenIDs: target.ids))
        changed = target.snapshot
        changed.excluded.append("newExcluded")
        XCTAssertThrowsError(try plan.verified(chrome: state.chrome, zen: changed, zenIDs: target.ids))
        let confirmed = try plan.verified(chrome: state.chrome, zen: target.snapshot, zenIDs: target.ids)
        XCTAssertTrue(confirmed.pairs.allSatisfy { !$0.zen.id.hasPrefix("@") })
        let persistedPlan = try JSONDecoder().decode(BookmarkPlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(plan, persistedPlan)
        let persisted = try JSONDecoder().decode(BookmarkBaseline.self, from: JSONEncoder().encode(confirmed))
        XCTAssertTrue(try BookmarkMerger.plan(chrome: state.chrome, zen: target.snapshot, baseline: persisted).operations.isEmpty)
    }

    func testFreshReadAfterLostResponseDoesNotRepeatAlreadyCompletedCreates() throws {
        var state = try PairFixture.standard()
        state.chrome.items += [folder("q", "新目录"), link("r", "新书签", in: "q")]
        let original = try state.plan()
        XCTAssertEqual(original.operations.count, 2)
        var zen = BrowserFixture(side: .zen, snapshot: state.zen)
        try zen.apply(Array(original.operations.prefix(1)))
        state.zen = zen.snapshot
        let retry = try state.plan()
        XCTAssertEqual(retry.operations.count, 1)
        XCTAssertEqual(retry.operations.first?.after?.title, "新书签")
        try state.apply(retry)
        XCTAssertEqual(state.zen.items.filter { $0.title == "新目录" }.count, 1)
    }

    func testBulkDeletionUsesBothAbsoluteAndRelativeCounts() throws {
        func deletion(count: Int, remove: Int) throws -> BookmarkPlan {
            var state = PairFixture(chrome: (0..<count).map { link(String($0), "项目\($0)") })
            try state.apply(state.plan())
            state.chrome.items.removeFirst(remove)
            return try state.plan()
        }
        XCTAssertFalse(try deletion(count: 5, remove: 1).isBulkDeletion)
        XCTAssertTrue(try deletion(count: 4, remove: 1).isBulkDeletion)
        XCTAssertTrue(try deletion(count: 100, remove: 10).isBulkDeletion)
        XCTAssertFalse(try deletion(count: 100, remove: 9).isBulkDeletion)
    }

    func testRestoreAddsOnlyMissingOccurrencesAndNeverReplacesCurrentItems() throws {
        var state = PairFixture(
            chrome: [folder("f", "目录"), link("x", "现有内容", in: "f"), link("a", "重复", in: "f")],
            zen: [folder("g", "目录"), link("z", "另一端新增", in: "g"), link("y", "重复", in: "g")]
        )
        let backup = Snapshot(items: [
            folder("f", "目录"), link("x", "旧标题", in: "f"), link("a", "重复", in: "f"),
            link("b", "重复", in: "f"), folder("nested", "新目录", in: "f"),
            link("c", "子书签", in: "nested"), folder("empty", "空目录", in: "@other")
        ])
        let plan = try BookmarkMerger.restore(chrome: state.chrome, zen: state.zen, from: backup)
        XCTAssertTrue(plan.operations.allSatisfy { $0.kind == .create })
        XCTAssertEqual(plan.operations.count, 12)
        try state.apply(plan)
        XCTAssertEqual(state.chrome.items.first { $0.id == "x" }?.title, "现有内容")
        XCTAssertEqual(state.zen.items.filter { $0.title == "重复" }.count, 2)
        XCTAssertEqual(state.chrome.items.count, 9)
        XCTAssertTrue(try BookmarkMerger.restore(chrome: state.chrome, zen: state.zen, from: backup).operations.isEmpty)
    }

    func testDeepImportedTreeNeverUsesRecursionAndDeletesLeavesFirst() throws {
        let count = 2_000
        let items = (0..<count).map { folder("n\($0)", "目录", in: $0 == 0 ? "@bar" : "n\($0 - 1)") }
        var state = PairFixture(chrome: items, zen: items.reversed())
        try state.apply(state.plan())
        state.zen.items.removeAll()
        let plan = try state.plan()
        XCTAssertEqual(plan.operations.first?.before?.id, "n1999")
        XCTAssertEqual(plan.operations.last?.before?.id, "n0")
        XCTAssertEqual(plan.operations.count, count)
    }
}
