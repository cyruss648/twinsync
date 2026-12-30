import XCTest
import SyncCore

final class BookmarkHTMLTests: XCTestCase {
    private func parse(_ html: String) throws -> BookmarkHTML.ImportResult {
        try BookmarkHTML.parse(Data(html.utf8))
    }

    private func checkRoundTrip(_ snapshot: Snapshot, file: StaticString = #filePath, line: UInt = #line) throws {
        let encoded = try BookmarkHTML.export(snapshot)
        let copy = try BookmarkHTML.parse(encoded)
        XCTAssertEqual(copy.skipped, 0, file: file, line: line)
        XCTAssertEqual(copy.snapshot.items.count, snapshot.items.count, file: file, line: line)
        XCTAssertEqual(try BookmarkHTML.export(copy.snapshot), encoded, file: file, line: line)
    }

    func testChromiumFamilyToolbarOtherEmptyFoldersDuplicatesAndNestedNames() throws {
        let value = try parse("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <!-- This comment contains a fake <A HREF="https://ignore.test/">link</A> -->
            <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
            <TITLE>Bookmarks</TITLE>
            <H1>Bookmarks</H1>
            <DL><p>
                <DT><H3 ADD_DATE="1" PERSONAL_TOOLBAR_FOLDER="true">收藏夹栏</H3>
                <DL><p>
                    <DT><A HREF="https://example.test/search?q=1&amp;page=2#chapter" ICON="data:image/png;base64,==">搜索</A>
                    <DT><A HREF="https://example.test/search?q=1&page=2#chapter">搜索</A>
                    <DT><H3>空目录</H3><DL><p></DL><p>
                    <DT><H3>项目/A</H3>
                    <DL><DT><A HREF="https://example.test/🌏">🌏</A></DL>
                </DL><p>
                <DT><A HREF="http://localhost:8080/">本地站点</A>
            </DL><p>
            """)
        XCTAssertEqual(value.skipped, 0)
        let items = value.snapshot.items
        XCTAssertEqual(items.count, 6)
        XCTAssertEqual(items.filter { $0.parent == "@bar" }.count, 4)
        XCTAssertEqual(items.filter { $0.url == "https://example.test/search?q=1&page=2#chapter" }.count, 2)
        let nested = try XCTUnwrap(items.first { $0.title == "项目/A" })
        XCTAssertEqual(items.first { $0.title == "🌏" }?.parent, nested.id)
        XCTAssertEqual(items.last?.parent, "@other")
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
        XCTAssertTrue(items.allSatisfy { UUID(uuidString: $0.id) != nil })
        try checkRoundTrip(value.snapshot)
    }

    func testZenFirefoxPreservesMenuAndOptionalMobileFolder() throws {
        let value = try parse("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <H1>书签菜单</H1>
            <DL><p>
              <DT><A HREF="https://menu.test/">菜单书签</A><HR>
              <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">工具栏</H3>
              <DL><p><DT><A HREF="https://toolbar.test/">工具栏书签</A></DL><p>
              <DT><H3 UNFILED_BOOKMARKS_FOLDER="true">其他书签</H3>
              <DL><p><DT><A HREF="https://other.test/">其他</A></DL><p>
              <DT><H3 MOBILE_BOOKMARKS_FOLDER="true">移动书签</H3>
              <DL><p><DT><A HREF="https://mobile.test/">手机</A></DL><p>
            </DL>
            """)
        let items = value.snapshot.items
        let menu = try XCTUnwrap(items.first { $0.title == "书签菜单" })
        let mobile = try XCTUnwrap(items.first { $0.title == "移动书签" })
        XCTAssertEqual(menu.parent, "@other")
        XCTAssertEqual(mobile.parent, "@other")
        XCTAssertEqual(items.first { $0.title == "菜单书签" }?.parent, menu.id)
        XCTAssertEqual(items.first { $0.title == "手机" }?.parent, mobile.id)
        XCTAssertEqual(items.first { $0.title == "工具栏书签" }?.parent, "@bar")
        XCTAssertEqual(items.first { $0.title == "其他" }?.parent, "@other")
        try checkRoundTrip(value.snapshot)
    }

    func testSafariReadingListAndFoldedFoldersAndMixedCaseAttributes() throws {
        let value = try parse("""
            <!doctype netscape-bookmark-file-1>
            <html><head><title>Bookmarks</title></head><body>
            <dl><p>
             <dt><h3 folded id="BookmarksBar">Favorites</h3></dt>
             <dl><p><dt><a href = 'https://apple.test/'>Apple</a></dt></dl>
             <dt><h3 FOLDED id='com.apple.ReadingList'>Reading List</h3>
             <dL><p><dt><a
                 data-note='unrelated > attribute'
                 HrEf = https://news.test/path?q=z>News <b>&amp;</b> Notes</a>
                 <DD>Description <A href="https://in-description.test/">not a bookmark</A>
              </dL>
            </dl></body></html>
            """)
        XCTAssertEqual(value.snapshot.items.count, 3)
        let list = try XCTUnwrap(value.snapshot.items.first { $0.title == "Reading List" })
        XCTAssertEqual(list.parent, "@other")
        XCTAssertEqual(value.snapshot.items.first { $0.title == "Apple" }?.parent, "@bar")
        XCTAssertEqual(value.snapshot.items.first { $0.title == "News & Notes" }?.parent, list.id)
        try checkRoundTrip(value.snapshot)
    }

    func testEntityDecodingIsSinglePassAndPreservesUnknownNames() throws {
        let value = try parse("""
            <DL><DT><A HREF='https://a.test/?one=1&amp;two=2&#38;three=3&raw=4#frag'>
            &lt;&gt;&quot;&apos;&#39;&amp; &copy;&nbsp;&euro;&hellip;&eacute; &#x1F680; &#20013; &amp;lt; &missing;</A></DL>
            """)
        let mark = try XCTUnwrap(value.snapshot.items.first)
        XCTAssertEqual(mark.url, "https://a.test/?one=1&two=2&three=3&raw=4#frag")
        XCTAssertEqual(mark.title, "\n<>\"''& ©\u{a0}€…é 🚀 中 &lt; &missing;")
        try checkRoundTrip(value.snapshot)
    }

    func testFlatNetscapeExportWithoutAnOuterList() throws {
        let result = try parse("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <HTML><H1>Bookmarks</H1>
            <DT><A HREF="https://example.test/">独立链接</A>
            </HTML>
            """)
        XCTAssertEqual(result.snapshot.items.map(\.parent), ["@other"])
        try checkRoundTrip(result.snapshot)
    }

    func testUnsafeAndUnsupportedURLsAreSkippedWithoutLoadingHTML() throws {
        let value = try parse("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1><DL>
              <script>const bogus = '<DT><A HREF="https://fake.test/">fake</A>';</script>
              <STYLE><A HREF="https://fake.test/">fake</A></STYLE>
              <!-- <DT><A HREF="https://fake.test/">fake</A> -->
              <DT><A HREF="javascript:alert(1)">script</A>
              <DT><A HREF="java&#x73;cript&colon;void(0)">encoded script</A>
              <DT><A HREF="data:text/html,whatever">data</A>
              <DT><A HREF="file:///tmp/abc">file</A>
              <DT><A HREF="about:preferences">browser</A>
              <DT><A HREF="https://person:example@site.test/">credentials</A>
              <DT><A HREF="https://name&commat;host.test/">encoded user</A>
              <DT><A HREF="https://host.test/&#10;bad">newline</A>
              <DT><A HREF="https://">missing host</A>
              <DT><A HREF="https://example.test/" href="https://other.test/">two hrefs</A>
              <DT><A NAME="no link">no href</A>
              <DT><A HREF="//relative.test/">relative</A>
              <DT><A HREF="https://safe.test/p#fragment" ONCLICK="never()">safe</A>
            </DL>
            """)
        XCTAssertEqual(value.skipped, 12)
        XCTAssertEqual(value.snapshot.items.map(\.title), ["safe"])
        let html = String(decoding: try BookmarkHTML.export(value.snapshot), as: UTF8.self)
        XCTAssertFalse(html.contains("ONCLICK"))
        XCTAssertFalse(html.contains("fake.test"))
        XCTAssertFalse(html.contains("credentials"))
    }

    func testURLSafetyMatchesExportRulesForLocalhostIPv6UnicodeAndUserInfo() throws {
        for url in ["HTTPS://EXAMPLE.TEST/", "https://例子.测试/路径?值=一", "http://[::1]:8080/",
                    "http://localhost:1122/a", "https://example.test/user@site?e=me@example.test"] {
            XCTAssertTrue(BookmarkHTML.isSafeURL(url), url)
        }
        for url in ["ftp://site.test", "https://name@site.test/", "https://site.test:70000/",
                    "https://host:99999999999999999999999999999999999999/", "https://bad%00.test/",
                    "http:///missing", "https://name%40site.test/path", "https://site.test\\@other.test/",
                    " https://site.test", "https://one two.test/", "https://site.test/\u{0}"] {
            XCTAssertFalse(BookmarkHTML.isSafeURL(url), url)
            XCTAssertThrowsError(try BookmarkHTML.export(Snapshot(items: [Mark(id: "a", parent: "@bar", title: "test", url: url)])))
        }
    }

    func testExportEscapesTextAndPreservesOrderDuplicatesAndEmptyFolderNames() throws {
        let title = " 中文 & <script>\"' 🦊\t\r\n末尾  "
        let snapshot = Snapshot(items: [
            Mark(id: "1", parent: "@bar", title: ""),
            Mark(id: "2", parent: "1", title: title, url: "https://site.test/a?x=1&y=2#f"),
            Mark(id: "3", parent: "1", title: title, url: "https://site.test/a?x=1&y=2#f"),
            Mark(id: "4", parent: "@other", title: "空目录")
        ])
        let html = String(decoding: try BookmarkHTML.export(snapshot), as: UTF8.self)
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE NETSCAPE-Bookmark-file-1>\r\n"))
        XCTAssertTrue(html.contains(#"<DT><H3 PERSONAL_TOOLBAR_FOLDER="true">"#))
        XCTAssertTrue(html.contains(#"<DT><A HREF="https://site.test/a?x=1&amp;y=2#f">"#))
        XCTAssertTrue(html.contains("&lt;script&gt;&quot;&#39;"))
        XCTAssertFalse(html.contains("<script>"))
        let parsed = try parse(html)
        XCTAssertEqual(parsed.snapshot.items.map(\.title), ["", title, title, "空目录"])
        try checkRoundTrip(snapshot)
        let flattened = try BookmarkHTML.parse(BookmarkHTML.export(snapshot, separateToolbar: false))
        XCTAssertEqual(flattened.snapshot.items.first?.parent, "@other")
        XCTAssertFalse(flattened.snapshot.items.contains { $0.parent == "@bar" })
    }

    func testLargeFaviconIgnoredAndNestedToolbarAttributeCannotEscapeParent() throws {
        let image = String(repeating: "a", count: 700_000)
        let result = try parse("""
            <DL><DT><H3>项目</H3><DL>
                <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">名字相同</H3>
                <DL><p><DT><A ICON="data:image/png;base64,\(image)" HREF='https://example.test/'>链接</A></DL>
            </DL></DL>
            """)
        XCTAssertEqual(result.snapshot.items.map(\.title), ["项目", "名字相同", "链接"])
        XCTAssertFalse(result.snapshot.items.contains { $0.parent == "@bar" })
        XCTAssertLessThan(try BookmarkHTML.export(result.snapshot).count, 1_000)
    }

    func testEmptyExportAndBOMEncodings() throws {
        try checkRoundTrip(Snapshot(items: []))
        let html = "<DL><DT><A HREF='https://site.test/'>中文</A></DL>"
        for data in [Data([0xef, 0xbb, 0xbf]) + Data(html.utf8), try XCTUnwrap(html.data(using: .utf16))] {
            XCTAssertEqual(try BookmarkHTML.parse(data).snapshot.items.first?.title, "中文")
        }
    }

    func testInvalidNonBookmarkAndTruncatedFilesRefusePartialResults() throws {
        for html in ["", "<html><body><a href='https://site.test/'>网页</a></body></html>",
                     "<DL><DT><H3>打开</H3><DL></DL>", "<DL><DT><A HREF='missing end></DL>",
                     "<DL><DT><A HREF='https://valid.test/'>valid</A><!-- open</DL>",
                     "<DL><DT><A HREF='https://valid.test/'>valid</A><script>unfinished</DL>"] {
            XCTAssertThrowsError(try parse(html))
        }
        XCTAssertThrowsError(try BookmarkHTML.parse(Data([0xff, 0x80, 0x81])))
        XCTAssertThrowsError(try BookmarkHTML.parse(Data(repeating: 32, count: BookmarkHTML.maxBytes + 1)))
    }

    func testDepthLimitIsSymmetricAndInvalidParentReferencesDoNotDisappear() throws {
        let nodes = (0..<BookmarkHTML.maxDepth).map { index in
            Mark(id: "f\(index)", parent: index == 0 ? "@bar" : "f\(index - 1)", title: "\(index)")
        }
        try checkRoundTrip(Snapshot(items: nodes))
        let tooDeep = nodes + [Mark(id: "extra", parent: "f127", title: "extra")]
        XCTAssertThrowsError(try BookmarkHTML.export(Snapshot(items: tooDeep)))
        let excessive = "<DL>" + String(repeating: "<DT><H3>X</H3><DL>", count: 129) + String(repeating: "</DL>", count: 130)
        XCTAssertThrowsError(try parse(excessive))
        for invalid in [
            [Mark(id: "x", parent: "y", title: "孤立")],
            [Mark(id: "a", parent: "b", title: "A"), Mark(id: "b", parent: "a", title: "B")],
            [Mark(id: "x", parent: "@bar", title: "A"), Mark(id: "x", parent: "@bar", title: "B")],
            [Mark(id: "link", parent: "@other", title: "X", url: "https://site.test/"),
             Mark(id: "child", parent: "link", title: "链接不能当作文件夹")]
        ] {
            XCTAssertThrowsError(try BookmarkHTML.export(Snapshot(items: invalid)))
        }
    }
}
