import Foundation
import XCTest
import SyncCore

final class CatalogueTests: XCTestCase {
    private func link(_ id: String, _ title: String = "A", _ url: String = "https://example.test/",
                      in parent: String = "@bar") -> Mark {
        Mark(id: id, parent: parent, title: title, url: url)
    }

    @discardableResult
    private func load(_ records: [Mark], into catalogue: inout Catalogue,
                      from browser: VaultBrowser = .chrome) throws -> BookImport {
        // A second import gets unrelated file IDs, just like a real HTML export.
        let html = try BookmarkHTML.export(Snapshot(items: records))
        let file = try BookmarkHTML.parse(html)
        let preview = try catalogue.preview(file.snapshot, source: browser, skipped: file.skipped)
        try catalogue.merge(preview)
        return preview
    }

    private func roundTrip(_ catalogue: Catalogue) throws -> Catalogue {
        try JSONDecoder().decode(Catalogue.self, from: JSONEncoder().encode(catalogue))
    }

    func testSaveAndHTMLUseBrowserAuthoritySpellingAndPreserveURLDetails() throws {
        let cases = [
            ("HTTPS://Example.TEST:443", "https://example.test/"),
            ("http://Example.test:80?x=1&x=%2F+#F", "http://example.test/?x=1&x=%2F+#F"),
            ("https://example.test:8443#F", "https://example.test:8443/#F"),
            ("https://example.test?#", "https://example.test/?#"),
            ("https://[::1]:443?q=a%2Fb", "https://[::1]/?q=a%2Fb"),
            ("https://example.test/a%2Fb//c?x=&x#frag", "https://example.test/a%2Fb//c?x=&x#frag"),
            ("https://例子.测试", "https://xn--fsqu00a.xn--0zwm56d/")
        ]
        for (raw, expected) in cases {
            var catalogue = Catalogue()
            let saved = try catalogue.save(parent: "@bar", title: "A", url: raw)
            XCTAssertEqual(saved.url, expected)
            let file = try load([link("f", "A", raw)], into: &catalogue)
            XCTAssertEqual(file.duplicates, 1)
            XCTAssertEqual(file.matched, [saved.id])
            XCTAssertEqual(catalogue.items.count, 1)
            let added = try catalogue.preview(Snapshot(items: [link("g", "B", raw)]), source: .zen)
            XCTAssertEqual(added.added.first?.url, expected)
        }
    }

    func testSaveRefusesUnsafeURLInvalidTitleAndPreventsCyclesAtomically() throws {
        var catalogue = Catalogue()
        let a = try catalogue.save(parent: "@bar", title: "a", url: nil)
        let b = try catalogue.save(parent: a.id, title: "b", url: nil)
        let original = catalogue
        for value in ["file:///x", "javascript:1", "https://u:secret@example.test/",
                      "https://x:65536", "https://a%2Fb", "https://test\\evil", "https://x/\u{1}"] {
            XCTAssertThrowsError(try catalogue.save(parent: "@bar", title: "x", url: value), value)
        }
        XCTAssertThrowsError(try catalogue.save(parent: "@bar", title: "bad\0name", url: nil))
        XCTAssertThrowsError(try catalogue.save(id: a.id, parent: b.id, title: "a", url: nil))
        XCTAssertThrowsError(try catalogue.save(parent: "gone", title: "c", url: nil))
        XCTAssertThrowsError(try catalogue.save(parent: "@bar", title: "a", url: nil))
        XCTAssertEqual(catalogue, original)
    }

    func testRejectsAmbiguousSiblingFoldersInFileAndInLibraryWithoutPartialMerge() throws {
        let incoming = [Mark(id: "a", parent: "@bar", title: "同名"),
                        Mark(id: "b", parent: "@bar", title: "同名"),
                        link("c", "C", in: "a"), link("d", "D", in: "b")]
        var catalogue = Catalogue()
        XCTAssertThrowsError(try load(incoming, into: &catalogue))
        XCTAssertTrue(catalogue.items.isEmpty)
        try catalogue.integrate(Snapshot(items: incoming), roots: ["@bar"], target: .chrome)
        let original = catalogue
        XCTAssertThrowsError(try load([incoming[0], incoming[2]], into: &catalogue, from: .zen))
        XCTAssertEqual(catalogue, original)
    }

    func testDifferentPathsAndFragmentsSurviveWhileIdenticalFileLinksDeduplicate() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "1", parent: "@bar", title: "a/b"),
                    Mark(id: "2", parent: "@bar", title: "a"),
                    Mark(id: "3", parent: "2", title: "b"),
                    link("4", in: "1"), link("5", in: "3"), link("6", in: "3"),
                    link("7", "A", "https://example.test/#F", in: "3")]
        let first = try load(rows, into: &catalogue)
        XCTAssertEqual(first.links, 3)
        XCTAssertEqual(first.duplicates, 1)
        let second = try load(rows, into: &catalogue, from: .zen)
        XCTAssertEqual(second.duplicates, 7)
        XCTAssertEqual(second.added.count, 0)
        XCTAssertEqual(catalogue.items.count, 6)
        for mark in catalogue.items { XCTAssertEqual(catalogue.sources[mark.id], [.chrome, .zen]) }
    }

    func testEditDeleteRestorePreservesOriginalIdentityAndHoldsReimportsAfterRelaunch() throws {
        var catalogue = Catalogue()
        let original = link("source")
        let id = try XCTUnwrap(try load([original], into: &catalogue).added.first?.id)
        let b = try catalogue.save(id: id, parent: "@other", title: "B", url: "https://b.example.test")
        XCTAssertEqual(try load([original], into: &catalogue).held, 1)
        try catalogue.remove([id])
        catalogue = try roundTrip(catalogue)
        XCTAssertEqual(catalogue.reviews.map(\.title), ["A"])
        XCTAssertEqual(catalogue.reviews.map(\.action), [.delete])
        XCTAssertEqual(try load([original, b], into: &catalogue).held, 2)
        XCTAssertTrue(catalogue.items.isEmpty)
        try catalogue.restore(XCTUnwrap(catalogue.trash.first?.id))
        XCTAssertEqual(catalogue.items, [b])
        XCTAssertEqual(catalogue.reviews.map(\.title), ["A"])
        XCTAssertEqual(catalogue.reviews.map(\.action), [.edit])
        XCTAssertTrue(catalogue.reviews[0].detail.contains("https://example.test/"))
        XCTAssertEqual(try load([original], into: &catalogue).held, 1)
        XCTAssertEqual(try load([b], into: &catalogue).duplicates, 1)
    }

    func testDifferentBrowsersKeepTheirOwnVersionsAndExportDoesNotConfirmReplacement() throws {
        var catalogue = Catalogue()
        let a = link("source")
        let id = try XCTUnwrap(try load([a], into: &catalogue).added.first?.id)
        let b = try catalogue.save(id: id, parent: "@bar", title: "B", url: a.url)
        catalogue.noteExport([id], target: .chrome)
        try load([b], into: &catalogue, from: .zen)
        try catalogue.save(id: id, parent: "@bar", title: "C", url: a.url)
        XCTAssertEqual(try load([a, b], into: &catalogue).held, 2)
        XCTAssertEqual(try load([b], into: &catalogue, from: .zen).held, 1)
        try catalogue.remove([id])
        try catalogue.restore(XCTUnwrap(catalogue.trash.first?.id))
        XCTAssertEqual(catalogue.reviews.first { $0.target == .chrome }?.title, "A")
        XCTAssertEqual(catalogue.reviews.first { $0.target == .zen }?.title, "B")
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.action == .edit })
    }

    func testUndoBeforeExportCancelsPendingEdit() throws {
        var catalogue = Catalogue()
        let a = link("source")
        let id = try XCTUnwrap(try load([a], into: &catalogue).added.first?.id)
        try catalogue.save(id: id, parent: "@bar", title: "B", url: a.url)
        try catalogue.save(id: id, parent: "@bar", title: "A", url: a.url)
        XCTAssertTrue(catalogue.reviews.isEmpty)
        XCTAssertEqual(try load([a], into: &catalogue).duplicates, 1)
    }

    func testRestoredLocalVersionWasNeverSentToSource() throws {
        var catalogue = Catalogue()
        let a = link("source")
        let id = try XCTUnwrap(try load([a], into: &catalogue).added.first?.id)
        try catalogue.save(id: id, parent: "@bar", title: "B", url: a.url)
        try catalogue.remove([id])
        try catalogue.restore(XCTUnwrap(catalogue.trash.first?.id))
        try catalogue.save(id: id, parent: "@bar", title: a.title, url: a.url)
        XCTAssertTrue(catalogue.reviews.isEmpty)
    }

    func testFallbackWhenOriginalParentWasDeletedRestoresWithLocationReview() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "root", parent: "@bar", title: "Folder"), link("a", in: "root")]
        try load(rows, into: &catalogue)
        let folder = try XCTUnwrap(catalogue.items.first(where: \.folder))
        let child = try XCTUnwrap(catalogue.items.first { !$0.folder })
        try catalogue.remove([child.id])
        let childEntry = try XCTUnwrap(catalogue.trash.first?.id)
        try catalogue.remove([folder.id])
        try catalogue.restore(childEntry)
        XCTAssertEqual(catalogue.items.first?.parent, "@other")
        XCTAssertEqual(catalogue.reviews.first { $0.key == child.id }?.action, .edit)
        XCTAssertEqual(catalogue.reviews.first { $0.key == folder.id }?.action, .delete)
    }

    func testLegacyReviewsDecodeAndPasswordTasksDoNotAcquireBookmarkFields() throws {
        let row = ReviewItem(target: .safari, key: "test", action: .delete,
                             title: "https://example.test", detail: "sample-account")
        let data = try JSONEncoder().encode(row)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["bookmarks"])
        XCTAssertNil(object["removedBookmark"])
        XCTAssertEqual(try JSONDecoder().decode(ReviewItem.self, from: data), row)
    }

    func testLargeParentNameIsNotCopiedIntoEveryReview() throws {
        let folder = Mark(id: "f", parent: "@bar", title: String(repeating: "x", count: 65_536))
        let children = (0..<100).map { link(String($0), "Link \($0)", in: "f") }
        var catalogue = Catalogue()
        try catalogue.integrate(Snapshot(items: [folder] + children), roots: ["@bar"], target: .zen)
        try catalogue.remove(["f"])
        XCTAssertEqual(catalogue.reviews.count, 101)
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.detail.utf8.count < 1024 })
        XCTAssertEqual(try catalogue.preview(Snapshot(items: [folder] + children), source: .zen).held, 101)
    }

    func testClearingBinAloneDoesNotReviveChangesAndAcknowledgingInvalidatesPreview() throws {
        var catalogue = Catalogue()
        let a = link("source")
        let id = try XCTUnwrap(try load([a], into: &catalogue).added.first?.id)
        let b = try catalogue.save(id: id, parent: "@bar", title: "B", url: a.url)
        try catalogue.remove([id])
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        catalogue = try roundTrip(catalogue)
        let preview = try catalogue.preview(Snapshot(items: [a, b]), source: .chrome)
        XCTAssertEqual(preview.held, 2)
        catalogue.acknowledge(Set(catalogue.reviews.map(\.id)))
        XCTAssertThrowsError(try catalogue.merge(preview))
        XCTAssertEqual(try load([a], into: &catalogue).links, 1)
    }

    func testFolderAndChildrenStayHeldForFileAndProjectedFirstConnection() throws {
        var catalogue = Catalogue()
        let folder = Mark(id: "dir", parent: "@bar", title: "Old")
        let rows = [folder, link("x", in: "dir"), link("y", "B", in: "dir")]
        let id = try XCTUnwrap(try load(rows, into: &catalogue).added.first?.id)
        try catalogue.save(id: id, parent: "@bar", title: "New", url: nil)
        XCTAssertEqual(try load(rows, into: &catalogue).held, 3)
        try catalogue.remove([id])
        catalogue.acknowledge(Set(catalogue.reviews.map(\.id)))
        XCTAssertEqual(try load(rows, into: &catalogue).held, 3)
        let plan = try BookmarkMerger.plan(chrome: Snapshot(items: rows), zen: catalogue.scope(["@bar"]))
        XCTAssertEqual(catalogue.heldReimports(in: plan.zen, source: .chrome), 3)
        XCTAssertTrue(catalogue.items.isEmpty)
    }

    func testAcknowledgedParentDoesNotRevivePendingChildAfterBinIsCleared() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "p", parent: "@bar", title: "P"), link("a", in: "p")]
        let imported = try load(rows, into: &catalogue)
        let parent = try XCTUnwrap(imported.added.first(where: \.folder))
        catalogue.noteExport(Set(catalogue.items.map(\.id)), target: .zen)
        try catalogue.remove([parent.id])
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        let parentTask = try XCTUnwrap(catalogue.reviews.first { $0.target == .chrome && $0.key == parent.id })
        catalogue.acknowledge([parentTask.id])
        catalogue = try roundTrip(catalogue)
        XCTAssertTrue(catalogue.trash.isEmpty)
        let plan = try BookmarkMerger.plan(chrome: Snapshot(items: rows), zen: catalogue.scope(["@bar"]))
        XCTAssertEqual(catalogue.heldReimports(in: plan.zen, source: .chrome), 1)
        XCTAssertEqual(catalogue.heldReimports(in: plan.zen, source: .zen), 2)
        XCTAssertEqual(catalogue.heldReimports(in: plan.zen, source: .firefox), 0)
        XCTAssertEqual(try catalogue.preview(Snapshot(items: rows), source: .zen).held, 2)
        XCTAssertEqual(try catalogue.preview(Snapshot(items: rows), source: .firefox).links, 1)
        let preview = try load(rows, into: &catalogue)
        XCTAssertEqual(preview.held, 1)
        XCTAssertEqual(preview.links, 0)
        XCTAssertEqual(preview.added.map(\.title), ["P"])
        XCTAssertNotEqual(preview.added.first?.id, parent.id)
        XCTAssertEqual(try load(rows, into: &catalogue).held, 1)
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.target == .chrome }.map(\.id)))
        XCTAssertEqual(try load(rows, into: &catalogue).links, 1)
    }

    func testHistoricalParentPathChecksRootBoundariesURLAndFolderNesting() throws {
        let old = [Mark(id: "root", parent: "@bar", title: "a / b"),
                   Mark(id: "p", parent: "root", title: "P"), link("a", in: "p")]
        var catalogue = Catalogue()
        let loaded = try load(old, into: &catalogue)
        let child = try XCTUnwrap(loaded.added.first { !$0.folder })
        try catalogue.remove([child.id])
        let folder = try XCTUnwrap(loaded.added.first { $0.parent == "@bar" })
        try catalogue.remove([folder.id])
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key != child.id }.map(\.id)))
        for entry in catalogue.trash { catalogue.forget(entry.id) }
        catalogue = try roundTrip(catalogue)
        let rows = old + [
            Mark(id: "a1", parent: "@bar", title: "a"), Mark(id: "b1", parent: "a1", title: "b"),
            Mark(id: "p1", parent: "b1", title: "P"), link("f1", in: "p1"),
            Mark(id: "o", parent: "@other", title: "a / b"), Mark(id: "p2", parent: "o", title: "P"),
            link("f2", in: "p2"), link("f3", "A", "https://example.test/#different", in: "p"),
            link("f4", "Different", in: "p")
        ]
        let preview = try load(rows, into: &catalogue)
        XCTAssertEqual(preview.held, 1)
        XCTAssertEqual(preview.links, 4)
        let p = try XCTUnwrap(preview.added.first { $0.parent == "@bar" && $0.title == "a / b" })
        let p2 = try XCTUnwrap(preview.added.first { $0.parent == p.id && $0.title == "P" })
        XCTAssertFalse(preview.added.contains { $0.parent == p2.id && $0.title == "A" && $0.url == child.url })
    }

    func testPartialDirectScopePreservesPriorVersionAndPreventsReimport() throws {
        var catalogue = Catalogue()
        let a = try catalogue.save(parent: "@bar", title: "A", url: "https://example.test")
        catalogue.noteExport([a.id], target: .chrome)
        let b = try catalogue.save(id: a.id, parent: "@other", title: "B", url: a.url)
        catalogue.noteExport([b.id], target: .chrome)
        let partial = catalogue.scope(["@other"])
        try catalogue.integrate(partial, roots: ["@other"], target: .chrome)
        let pending = try XCTUnwrap(catalogue.reviews.first { $0.target == .chrome })
        XCTAssertEqual(pending.bookmarkVersions, [a, b])
        XCTAssertEqual(pending.action, .edit)
        XCTAssertEqual(try load([a], into: &catalogue).held, 1)
        XCTAssertEqual(catalogue.items, [b])
        let full = catalogue.scope(["@bar", "@other"])
        try catalogue.integrate(full, roots: ["@bar", "@other"], target: .chrome)
        XCTAssertTrue(catalogue.reviews.isEmpty)
        XCTAssertEqual(try load([a], into: &catalogue).links, 1)
    }

    func testUnselectedOriginalRootSurvivesMovingItsParentAndDirectVerification() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "dir", parent: "@bar", title: "Folder"), link("child", in: "dir")]
        try catalogue.integrate(Snapshot(items: rows), roots: ["@bar"], target: .chrome)
        try catalogue.save(id: "child", parent: "dir", title: "B", url: rows[1].url)
        try catalogue.save(id: "dir", parent: "@other", title: "Folder", url: nil)
        catalogue.noteExport(["child", "dir"], target: .chrome)
        try catalogue.integrate(catalogue.scope(["@other"]), roots: ["@other"], target: .chrome)
        XCTAssertEqual(Set(catalogue.reviews.map(\.key)), ["dir", "child"])
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key == "dir" }.map(\.id)))
        let incoming = rows + [Mark(id: "other", parent: "@other", title: "Folder"), link("new", in: "other")]
        let preview = try load(incoming, into: &catalogue)
        XCTAssertEqual(preview.held, 1)
        XCTAssertEqual(preview.links, 1)
        XCTAssertEqual(preview.added.first { !$0.folder }?.parent, "dir")
    }

    func testLiveSameNamedParentsHaveDifferentDirectIdentities() throws {
        var catalogue = Catalogue()
        let folders = [Mark(id: "one", parent: "@bar", title: "P"), Mark(id: "two", parent: "@bar", title: "P")]
        try catalogue.integrate(Snapshot(items: folders + [link("x", in: "one")]), roots: ["@bar"], target: .chrome)
        try catalogue.remove(["x"])
        let a = Snapshot(items: folders + [link("@new.1", in: "one")])
        let b = Snapshot(items: folders + [link("@new.1", in: "two")])
        XCTAssertEqual(catalogue.heldReimports(in: a, source: .chrome), 1)
        XCTAssertEqual(catalogue.heldReimports(in: b, source: .chrome), 0)
    }

    func testFreshIDsAtTheOriginalPathDoNotVerifyDeletionOfAnOldCopy() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "p", parent: "@bar", title: "P"), link("a", in: "p")]
        try catalogue.integrate(Snapshot(items: rows), roots: ["@bar"], target: .chrome)
        try catalogue.remove(["p"])
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key == "p" }.map(\.id)))
        let replacement = [Mark(id: "new-p", parent: "@bar", title: "P"), link("other-a", in: "new-p")]
        try catalogue.integrate(Snapshot(items: replacement), roots: ["@bar"], target: .chrome,
                                verifiedDeletions: ["a"])
        XCTAssertEqual(catalogue.reviews.map(\.key), ["a"])
        XCTAssertEqual(catalogue.heldReimports(in: Snapshot(items: replacement), source: .chrome), 0)
    }

    func testParentRenamedBeforeChildFirstDeletionAndOnlyParentAcknowledged() throws {
        for exported in [false, true] {
            var catalogue = Catalogue()
            let original = [Mark(id: "p", parent: "@bar", title: "P"), link("a", in: "p")]
            try catalogue.integrate(Snapshot(items: original), roots: ["@bar"], target: .chrome)
            try catalogue.save(id: "p", parent: "@bar", title: "Q", url: nil)
            if exported {
                catalogue.noteExport(["p", "a"], target: .chrome)
                catalogue.noteExport(["p", "a"], target: .chrome)
                try catalogue.save(id: "p", parent: "@bar", title: "R", url: nil)
            }
            try catalogue.remove(["p"])
            catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
            catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key == "p" }.map(\.id)))
            catalogue = try roundTrip(catalogue)
            let row = try XCTUnwrap(catalogue.reviews.first)
            XCTAssertEqual(catalogue.reviews.map(\.key), ["a"])
            XCTAssertEqual(row.action, .delete)
            XCTAssertTrue(row.detail.contains("书签栏 / P"))
            XCTAssertEqual(row.bookmarkVersions.count, exported ? 2 : 1)
            XCTAssertEqual(row.bookmarkDetail(at: 0), "书签栏 / P  ·  https://example.test/")
            XCTAssertEqual(row.bookmarkDetail(at: 1), exported ? "书签栏 / Q  ·  https://example.test/" : nil)
            XCTAssertNil(row.bookmarkDetail(at: -1))
            for name in exported ? ["P", "Q", "R"] : ["P", "Q"] {
                let incoming = [Mark(id: "fresh", parent: "@bar", title: name), link("again", in: "fresh")]
                let snapshot = try BookmarkHTML.parse(BookmarkHTML.export(Snapshot(items: incoming))).snapshot
                let preview = try catalogue.preview(snapshot, source: .chrome)
                XCTAssertEqual(preview.held, 1, name)
                XCTAssertEqual(preview.added.map(\.title), [name], name)
                XCTAssertEqual(catalogue.heldReimports(in: snapshot, source: .chrome), 1, name)
                XCTAssertEqual(try catalogue.preview(snapshot, source: .zen).links, 1)
            }
        }
    }

    func testPathOnlyChangesAreScopedByExportTargetAndCanBeUndone() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "p", parent: "@bar", title: "P"),
                    Mark(id: "q", parent: "p", title: "Q"), link("a", in: "q")]
        try catalogue.integrate(Snapshot(items: rows), roots: ["@bar"], target: .chrome)
        catalogue.noteExport(["p", "q", "a"], target: .zen)
        try catalogue.save(id: "p", parent: "@other", title: "Moved", url: nil)
        try catalogue.save(id: "p", parent: "@bar", title: "P", url: nil)
        XCTAssertTrue(catalogue.reviews.isEmpty)
        try catalogue.save(id: "p", parent: "@other", title: "Moved", url: nil)
        catalogue.noteExport(["p", "q", "a"], target: .chrome)
        try catalogue.save(id: "p", parent: "@bar", title: "P", url: nil)
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.target == .chrome })
        try catalogue.remove(["p"])
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key != "a" }.map(\.id)))
        catalogue = try roundTrip(catalogue)
        let moved = Snapshot(items: [Mark(id: "other", parent: "@other", title: "Moved"),
                                     Mark(id: "sub", parent: "other", title: "Q"), link("new", in: "sub")])
        XCTAssertEqual(try catalogue.preview(moved, source: .chrome).held, 1)
        XCTAssertEqual(try catalogue.preview(moved, source: .zen).held, 0)
        XCTAssertEqual(try catalogue.preview(Snapshot(items: rows), source: .zen).held, 1)
    }

    func testDirectAncestorChangesKeepOnlyOtherBrowsersOldPosition() throws {
        let previous = Snapshot(items: [Mark(id: "p", parent: "@bar", title: "P"),
                                        Mark(id: "q", parent: "p", title: "Sub"), link("a", in: "q")])
        let moved = Snapshot(items: [Mark(id: "p", parent: "@other", title: "Q"),
                                     Mark(id: "q", parent: "p", title: "Sub"), link("a", in: "q")])
        var catalogue = Catalogue()
        let roots: Set<String> = ["@bar", "@other"]
        try catalogue.integrate(previous, roots: roots, target: .chrome)
        try catalogue.integrate(moved, roots: roots, target: .zen)
        XCTAssertEqual(Set(catalogue.reviews.map(\.key)), ["p", "q", "a"])
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.target == .chrome })
        var verified = catalogue
        try verified.integrate(moved, roots: roots, target: .chrome)
        XCTAssertTrue(verified.reviews.isEmpty)
        XCTAssertEqual(try verified.preview(previous, source: .chrome).held, 0)

        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key != "a" }.map(\.id)))
        try catalogue.save(id: "p", parent: "@bar", title: "R", url: nil)
        try catalogue.remove(["p"])
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key != "a" }.map(\.id)))
        catalogue = try roundTrip(catalogue)
        for (source, own, other) in [(VaultBrowser.chrome, previous, moved), (.zen, moved, previous)] {
            XCTAssertEqual(try catalogue.preview(own, source: source).held, 1)
            XCTAssertEqual(catalogue.heldReimports(in: own, source: source), 1)
            XCTAssertEqual(try catalogue.preview(other, source: source).held, 0)
            XCTAssertEqual(catalogue.heldReimports(in: other, source: source), 0)
        }
        XCTAssertEqual(try catalogue.preview(previous, source: .firefox).held, 0)
    }

    func testDirectParentEditAndChildRemovalDoNotReplaceDeletionWithEdit() throws {
        let folder = Mark(id: "p", parent: "@bar", title: "P")
        var catalogue = Catalogue()
        try catalogue.integrate(Snapshot(items: [folder, link("a", in: "p"), link("b", "B", in: "p")]),
                                roots: ["@bar"], target: .chrome)
        catalogue.noteExport(["p", "a", "b"], target: .zen)
        let renamed = Mark(id: "p", parent: "@bar", title: "Q")
        try catalogue.integrate(Snapshot(items: [renamed, link("b", "B", in: "p")]),
                                roots: ["@bar"], target: .zen)
        let records = Dictionary(uniqueKeysWithValues: catalogue.reviews.map { ($0.key, $0.action) })
        XCTAssertEqual(records, ["p": .edit, "a": .delete, "b": .edit])
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.target == .chrome })
    }

    func testLargeTreeRenamesDeduplicateOverlappingSubtreesAndBoundEachSavedLabel() throws {
        let n = 3_000
        let original = String(repeating: "无", count: 8_000)
        let changed = String(repeating: "云", count: 8_000)
        let children = (0..<n).map { link("id-\($0)", "Row \($0)", in: "sub") }
        var catalogue = Catalogue()
        let first = [Mark(id: "p", parent: "@bar", title: original), Mark(id: "sub", parent: "p", title: "First")]
        try catalogue.integrate(Snapshot(items: first + children), roots: ["@bar"], target: .chrome)
        let next = [Mark(id: "p", parent: "@bar", title: changed), Mark(id: "sub", parent: "p", title: "Second")]
        try catalogue.integrate(Snapshot(items: next + children), roots: ["@bar"], target: .zen)
        let ids = Set(catalogue.items.map(\.id))
        catalogue.noteExport(ids, target: .chrome)
        catalogue.noteExport(ids, target: .chrome)
        XCTAssertEqual(catalogue.reviews.count, n + 2)
        XCTAssertEqual(Set(catalogue.reviews.map(\.key)), ids)
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.bookmarkVersions.count == 2 })
        let child = try XCTUnwrap(catalogue.reviews.first { $0.key == "id-1" })
        for i in 0..<2 {
            let detail = try XCTUnwrap(child.bookmarkDetail(at: i))
            XCTAssertLessThan(detail.utf8.count, 1024)
            XCTAssertTrue(detail.contains(i == 0 ? "First" : "Second"))
        }
        XCTAssertLessThan(try JSONEncoder().encode(catalogue).count, n * 3_000)
    }

    func testChildRestoredUnderAMovedParentStillHasItsHistoricalPath() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "p", parent: "@bar", title: "P"), link("a", in: "p")]
        try catalogue.integrate(Snapshot(items: rows), roots: ["@bar"], target: .chrome)
        try catalogue.remove(["a"])
        try catalogue.save(id: "p", parent: "@other", title: "P", url: nil)
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key == "p" }.map(\.id)))
        try catalogue.restore(try XCTUnwrap(catalogue.trash.first?.id))
        XCTAssertEqual(catalogue.reviews.map(\.action), [.edit])
        let old = try XCTUnwrap(catalogue.reviews.first)
        let current = try XCTUnwrap(catalogue.items.first { $0.id == old.key })
        XCTAssertEqual(old.bookmarkVersions.first, current)
        XCTAssertEqual(old.bookmarkDetail(at: 0), "书签栏 / P  ·  https://example.test/")
        XCTAssertEqual(BookIndex(catalogue.items).path(current.parent), "其他书签 / P")
        let result = try load(rows, into: &catalogue)
        XCTAssertEqual(result.held, 1)
        XCTAssertEqual(result.links, 0)
    }

    func testRecoveryAlsoDetectsPendingBrowserCopyNotPresentInSelectedSnapshot() throws {
        var catalogue = Catalogue()
        let removed = link("a")
        try catalogue.integrate(Snapshot(items: [removed]), roots: ["@bar"], target: .chrome)
        try catalogue.remove(["a"])
        let plan = try BookmarkMerger.restore(chrome: Snapshot(items: [removed]), zen: catalogue.scope(["@bar"]),
                                              from: Snapshot(items: [link("old", "Unrelated")]))
        XCTAssertEqual(plan.zen.items.count, 2)
        XCTAssertEqual(catalogue.heldReimports(in: plan.zen, source: .chrome), 1)
    }

    func testLegacyParentCanBeRecoveredBeforeForgettingOldBinAndReview() throws {
        var catalogue = Catalogue()
        let rows = [Mark(id: "p", parent: "@bar", title: "P / Q"), link("child", in: "p")]
        try catalogue.integrate(Snapshot(items: rows), roots: ["@bar"], target: .chrome)
        try catalogue.remove(["p"])
        let encoded = try JSONEncoder().encode(catalogue)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["reviews", "trash"] {
            let values = try XCTUnwrap(legacy[key] as? [[String: Any]])
            legacy[key] = values.map { row in
                row.filter { !["bookmarkPaths", "removedPath", "itemPaths", "previousPaths"].contains($0.key) }
            }
        }
        catalogue = try JSONDecoder().decode(Catalogue.self, from: JSONSerialization.data(withJSONObject: legacy))
        catalogue.forget(try XCTUnwrap(catalogue.trash.first?.id))
        catalogue.acknowledge(Set(catalogue.reviews.filter { $0.key == "p" }.map(\.id)))
        catalogue = try roundTrip(catalogue)
        XCTAssertEqual(try load(rows, into: &catalogue).held, 1)
        XCTAssertEqual(catalogue.items.map(\.title), ["P / Q"])
    }

    func testIntentionalDuplicatesRestoreIndividuallyAndAsABatch() throws {
        let items = [link("1"), link("2")]
        var catalogue = Catalogue()
        try catalogue.integrate(Snapshot(items: items), roots: ["@bar"], target: .chrome)
        for selected: Set<String> in [["1"], ["1", "2"]] {
            try catalogue.remove(selected)
            catalogue = try roundTrip(catalogue)
            try catalogue.restore(XCTUnwrap(catalogue.trash.first?.id))
            XCTAssertEqual(Set(catalogue.items), Set(items))
            XCTAssertTrue(catalogue.reviews.isEmpty)
        }
    }

    func testNewConflictDoesNotOverwriteOnRestore() throws {
        var catalogue = Catalogue()
        let item = try catalogue.save(parent: "@bar", title: "A", url: "https://a.test")
        try catalogue.remove([item.id])
        try catalogue.save(parent: "@bar", title: "A", url: "https://a.test/")
        let original = catalogue
        XCTAssertThrowsError(try catalogue.restore(XCTUnwrap(catalogue.trash.first?.id)))
        XCTAssertEqual(catalogue, original)
    }

    func testScopedIntegrationRejectsUnselectedRootProtectedParentAndIDCollisions() throws {
        var catalogue = Catalogue()
        let folder = try catalogue.save(parent: "@other", title: "Unselected", url: nil)
        let original = catalogue
        for bad in [
            Snapshot(items: [link("a", in: "@other")], excluded: [folder.id]),
            Snapshot(items: [link("a", in: folder.id)], excluded: [folder.id]),
            Snapshot(items: [link(folder.id)], excluded: [folder.id]),
            Snapshot(items: [], excluded: [folder.id, folder.id]),
            Snapshot(items: [])
        ] {
            XCTAssertThrowsError(try catalogue.integrate(bad, roots: ["@bar"], target: .zen))
            XCTAssertEqual(catalogue, original)
        }
    }

    func testDirectRemovalPreservesMovedChildAndOnlyClearsVerifiedTargetReviews() throws {
        var catalogue = Catalogue()
        let folder = Mark(id: "dir", parent: "@bar", title: "Folder")
        let child = link("child", in: "dir")
        try catalogue.integrate(Snapshot(items: [folder, child]), roots: ["@bar"], target: .chrome)
        catalogue.noteExport(["dir", "child"], target: .zen)
        let moved = link("child")
        try catalogue.integrate(Snapshot(items: [moved]), roots: ["@bar"], target: .chrome)
        XCTAssertEqual(catalogue.items, [moved])
        XCTAssertEqual(catalogue.trash.first?.items, [folder])
        XCTAssertEqual(catalogue.reviews.count, 2)
        XCTAssertTrue(catalogue.reviews.allSatisfy { $0.target == .zen })
        try catalogue.remove(["child"])
        let empty = Snapshot(items: [])
        try catalogue.integrate(empty, roots: ["@bar"], target: .chrome)
        XCTAssertTrue(catalogue.reviews.contains { $0.target == .chrome && $0.key == "child" })
        try catalogue.integrate(empty, roots: ["@bar"], target: .chrome, verifiedDeletions: ["child"])
        XCTAssertFalse(catalogue.reviews.contains { $0.target == .chrome })
        XCTAssertEqual(Set(catalogue.reviews.map(\.key)), ["dir", "child"])
    }

    func testOnlySelectedDescendantsAndRequiredParentsAreExported() throws {
        let items = [Mark(id: "root", parent: "@bar", title: "Folder"),
                     Mark(id: "sub", parent: "root", title: "Sub"),
                     link("one", in: "sub"), link("two", in: "root"), link("three", in: "@other")]
        let index = BookIndex(items)
        XCTAssertEqual(try index.selection(["sub"]).items.map(\.id), ["root", "sub", "one"])
        XCTAssertEqual(try index.selection(["one"]).items.map(\.id), ["root", "sub", "one"])
        XCTAssertThrowsError(try index.selection(["missing"]))
        XCTAssertThrowsError(try index.selection([]))
    }
}
