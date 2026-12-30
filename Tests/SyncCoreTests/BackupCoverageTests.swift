import XCTest
import Foundation
import SyncCore

final class BackupCoverageTests: XCTestCase {
    private func verify(_ html: String, _ expected: [Mark], file: StaticString = #filePath, line: UInt = #line) throws {
        try BackupCoverage.verify(bookmarks: .file(Data(html.utf8)), covers: Snapshot(items: expected))
    }

    private func verify(_ saved: [Mark], _ expected: [Mark]) throws {
        let file = try BookmarkHTML.export(Snapshot(items: saved))
        try BackupCoverage.verify(bookmarks: .file(file), covers: Snapshot(items: expected))
    }

    private func link(_ id: String, _ parent: String = "@other", _ title: String = "页面",
                      _ address: String = "https://example.test/") -> Mark {
        Mark(id: id, parent: parent, title: title, url: address)
    }

    func testRejectFalseEmptyClaimsUnrecognizedFilesAndIncompleteSnapshots() throws {
        let empty = Snapshot(items: [], excluded: ["mobile-root"])
        XCTAssertNoThrow(try BackupCoverage.verify(bookmarks: .confirmedEmpty, covers: empty))
        XCTAssertNoThrow(try verify([], []))
        XCTAssertNoThrow(try verify([link("extra")], []))
        for data in [Data(), Data("url,username,password".utf8), Data("<DL><DT><A href='https://test/'>X".utf8)] {
            XCTAssertThrowsError(try BackupCoverage.verify(bookmarks: .file(data), covers: empty))
        }
        for item in [link("one"), Mark(id: "folder", parent: "@bar", title: "")] {
            XCTAssertThrowsError(try BackupCoverage.verify(bookmarks: .confirmedEmpty, covers: Snapshot(items: [item])))
            XCTAssertThrowsError(try verify([], [item]))
            XCTAssertThrowsError(try verify("<DL><DT><A href='file:///tmp/unknown'>页面</A></DL>", [item]))
        }
        let saved = try BookmarkHTML.export(Snapshot(items: [link("1"), link("2")]))
        for malformed in [
            Snapshot(items: [link("x"), link("x")]),
            Snapshot(items: [link("x", "missing")]),
            Snapshot(items: [link("x")], excluded: ["x"]),
            Snapshot(items: [Mark(id: "loop", parent: "loop", title: "loop")]),
            Snapshot(items: [link("x", "@other", "页面", "file:///tmp/private")])
        ] {
            XCTAssertThrowsError(try BackupCoverage.verify(bookmarks: .file(saved), covers: malformed))
        }
    }

    func testChromiumDirectOtherRootAndToolbarAreIndependentAndExtraItemsAreAllowed() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <H1>Bookmarks</H1><DL>
          <DT><H3 add_date="0" PERSONAL_TOOLBAR_FOLDER="true">任意语言的工具栏</H3>
          <DL><DT><H3>项目/A</H3><DL>
            <DT><A HREF="https://example.test/?x=1&amp;y=2#frag">一 &amp; 二</A>
            <DT><A HREF="about:blank">本机内容</A>
          </DL></DL>
          <DT><A href="https://example.test/">页面</A>
          <DT><H3>移动设备</H3><DL><DT><A HREF="https://extra.test/">额外内容</A></DL>
        </DL>
        """
        let bar = Mark(id: "bar-folder", parent: "@bar", title: "项目/A")
        let child = link("child", bar.id, "一 & 二", "https://example.test/?x=1&y=2#frag")
        let full = Snapshot(items: [child, link("other"), bar], excluded: ["outside"], protectedFolders: [bar.id])
        try BackupCoverage.verify(bookmarks: .file(Data(html.utf8)), covers: full)
        try verify(html, [bar, child])
        try verify(html, [link("only-other")])
        XCTAssertThrowsError(try verify(html, [link("wrong", "@bar")]))
        XCTAssertThrowsError(try verify(html, [Mark(id: "folder", parent: "@other", title: "项目/A")]))
    }

    func testZenUnfiledMarkerWinsOverTitleAndDoesNotMergeMenuOrMobileContents() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <H1 BOOKMARKS_MENU="true">Lesezeichen-Menü</H1><DL><p>
          <DT><A href="https://menu.test/">必须在菜单</A>
          <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Lesezeichen-Symbolleiste</H3><DL>
              <DT><A href="https://toolbar.test/">常用</A>
          </DL>
          <DT><H3 unfiled_bookmarks_folder="true">完全自定义的标题</H3><DL>
              <DT><A href="https://example.test/">页面</A>
              <DT><H3>Other Bookmarks</H3><DL><DT><A href="https://nested.test/">子项</A></DL>
          </DL>
          <DT><H3 MOBILE_BOOKMARKS_FOLDER="true">手机</H3><DL>
              <DT><A href="https://mobile.test/">移动端</A>
          </DL>
        </DL>
        """
        try verify(html, [link("toolbar", "@bar", "常用", "https://toolbar.test/"), link("other")])
        for record in [
            link("menu", "@other", "必须在菜单", "https://menu.test/"),
            link("mobile", "@other", "移动端", "https://mobile.test/"),
            link("nested", "@other", "子项", "https://nested.test/"),
            link("moved", "@bar")
        ] { XCTAssertThrowsError(try verify(html, [record])) }
    }

    func testOnlyOneRecognizedUnmarkedRootCanStandForOtherBookmarks() throws {
        let anchor = "<DT><A href='https://example.test/'>页面</A>"
        for name in ["其他书签", "其他書籤", "Other Bookmarks", "Unfiled Bookmarks", "その他のブックマーク",
                     "Autres marque-pages", "Andere Lesezeichen", "Otros marcadores"] {
            let html = "<DL><DT><H3>\(name)</H3><DL>\(anchor)</DL></DL>"
            try verify(html, [link("a")])
            let utf16 = try XCTUnwrap(html.data(using: .utf16))
            try BackupCoverage.verify(bookmarks: .file(utf16), covers: Snapshot(items: [link("a")]))
            XCTAssertThrowsError(try verify(html, [link("a", "@bar")]))
        }
        for html in [
            "<DL><DT><H3>My other bookmarks</H3><DL>\(anchor)</DL></DL>",
            "<DL><DT><H3>文件夹</H3><DL><DT><H3>其他书签</H3><DL>\(anchor)</DL></DL></DL>",
            "<DL><DT><H3>其他书签</H3><DL>\(anchor)</DL><DT><H3>Other Bookmarks</H3><DL></DL></DL>"
        ] { XCTAssertThrowsError(try verify(html, [link("a")])) }
        let split = "<DL>\(anchor)<DT><H3>其他书签</H3><DL>\(anchor)</DL></DL>"
        XCTAssertThrowsError(try verify(split, [link("a"), link("b")]))
    }

    func testComparableWebAddressesNormalizeHostIDNAPathDefaultPortAndEmptySlash() throws {
        for (saved, expected) in [
            ("HTTPS://EXAMPLE.Test:443", "https://example.test/"),
            ("http://EXAMPLE.Test:80?x=2#位置", "http://example.test/?x=2#%E4%BD%8D%E7%BD%AE"),
            ("https://例子.测试/路径", "https://xn--fsqu00a.xn--0zwm56d/%E8%B7%AF%E5%BE%84"),
            ("https://example.test/a/../b", "https://example.test/b"),
            ("https://[::1]:443/index", "https://[::1]/index")
        ] {
            try verify([link("1", "@bar", "网站", saved)], [link("real", "@bar", "网站", expected)])
        }
    }

    func testQueryOrderRepeatsEscapedDelimitersSchemePortAndFragmentCannotBeDropped() throws {
        let address = "https://example.test/A%2FB?x=1&x=2&lang=zh#one"
        for changed in [
            "https://example.test/A%2FB?x=1&x=2&lang=zh#two",
            "https://example.test/A%2FB?x=1&x=2&lang=zh",
            "https://example.test/A%2FB?x=2&x=1&lang=zh#one",
            "https://example.test/A%2FB?x=2&lang=zh#one",
            "https://example.test/A%2FB?x=1&x=3&lang=zh#one",
            "https://example.test/A/B?x=1&x=2&lang=zh#one",
            "https://example.test/a%2FB?x=1&x=2&lang=zh#one",
            "http://example.test/A%2FB?x=1&x=2&lang=zh#one",
            "https://example.test:8443/A%2FB?x=1&x=2&lang=zh#one"
        ] {
            XCTAssertThrowsError(try verify([link("a", "@other", "私密项目", changed)],
                                            [link("b", "@other", "私密项目", address)])) {
                XCTAssertFalse($0.localizedDescription.contains("example.test"))
                XCTAssertFalse($0.localizedDescription.contains("私密项目"))
            }
        }
        for delimiter in ["?", "#", "?#"] {
            XCTAssertThrowsError(try verify([link("a")], [link("b", "@other", "页面", "https://example.test/" + delimiter)]))
        }
    }

    func testFolderNamesAreLiteralComponentsAndOrderAndBrowserIDsAreIgnored() throws {
        let parent = Mark(id: "project", parent: "@other", title: "A/B")
        let saved = [parent, link("x", "project"), link("y", "project", "二")]
        try verify(saved, [link("z", "other-id"), Mark(id: "other-id", parent: "@other", title: "A/B")])
        for wrong in [
            [parent, link("x", "project", "页面 ")],
            [parent, link("x", "@other")],
            [Mark(id: "A", parent: "@other", title: "A"), Mark(id: "B", parent: "A", title: "B"), link("x", "B")],
            [Mark(id: "folder", parent: "@other", title: "a/b")]
        ] { XCTAssertThrowsError(try verify(saved, wrong)) }
    }

    private func branches(_ groups: [[String]]) -> [Mark] {
        groups.enumerated().flatMap { i, names in
            let id = "folder-\(i)"
            return [Mark(id: id, parent: "@other", title: "同名")] + names.enumerated().map {
                link("link-\(i)-\($0.offset)", id, $0.element)
            }
        }
    }

    func testDuplicatesAndEmptyFoldersRequireSeparateCopiesWithinTheCorrectBranch() throws {
        try verify(branches([["A","A","A"], ["B"], []]), branches([[], ["A","A"]]))
        XCTAssertThrowsError(try verify(branches([["A","B"]]), branches([["A","A"]])))
        XCTAssertThrowsError(try verify(branches([["A"],["B"]]), branches([["A","B"]])))
        XCTAssertThrowsError(try verify(branches([["A","B"],[]]), branches([["A"],["B"]])))
        XCTAssertThrowsError(try verify(branches([["A","B"]]), branches([[],[]])))
        XCTAssertThrowsError(try verify(branches([["A","A"],["B","B"]]), branches([["A"],["A"]])))
    }

    func testAmbiguousBranchesCanReassignMatchesButCannotReuseOneCandidate() throws {
        let needed = branches([["A"], ["A","B"], ["A","B","C"], []])
        try verify(branches([["A","B","C","D"],["A","B","X"],["A","Y"],["Q"]]), needed)
        try verify(branches([["A","Y"],["Q"],["A","B","C","D"],["A","B","X"]]), needed)
        XCTAssertThrowsError(try verify(branches([["A","B","C","D"],["A","Y"],["A","Z"],["Q","R"]]), needed))
        let double = branches([["A"],["A"],["B"],["B"]])
        try verify(branches([["A","Z"], ["B","A"], ["A","B"], ["B","Z"]]), double)
        XCTAssertThrowsError(try verify(branches([["A","B"], ["A","A"], ["A","X"], ["Y","Z"]]), double))
    }

    func testDeepIdenticalFolderChainsAndManyDuplicateLeaves() throws {
        let chain = (0..<BookmarkHTML.maxDepth).map { i in
            Mark(id: "d\(i)", parent: i == 0 ? "@bar" : "d\(i - 1)", title: "")
        }
        let links = (0..<500).map { link("link-\($0)", "d\(BookmarkHTML.maxDepth - 1)") }
        let complete = chain + links
        try verify(complete, Array(complete.reversed()))
        var partial = complete
        partial[partial.count - 1].title = "不同"
        XCTAssertThrowsError(try verify(partial, complete))
    }
}
