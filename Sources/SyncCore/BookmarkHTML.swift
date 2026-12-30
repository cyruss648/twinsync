import Foundation

/// Netscape bookmark interchange. Input is processed as inert bytes. No web
/// view, XML DTD resolution, favicon loading or script engine is involved.
public enum BookmarkHTML {
    public static let maxBytes = 32 * 1024 * 1024
    public static let maxItems = 100_000
    public static let maxDepth = 128
    static let maxFieldBytes = 65_536

    public struct ImportResult: Equatable, Sendable {
        public let snapshot: Snapshot
        /// Anchors with missing, unsafe or unsupported addresses.
        public let skipped: Int
    }

    struct FormatError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    public static func parse(_ data: Data) throws -> ImportResult {
        guard data.count <= maxBytes else { throw FormatError("书签文件超过 32 MiB，请分批导入。") }
        let encoding: String.Encoding = data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE])
            ? .utf16 : .utf8
        guard !data.isEmpty, let text = String(data: data, encoding: encoding),
              !text.utf8.contains(0), text.utf8.count <= maxBytes else {
            throw FormatError("无法识别书签文件。请选择浏览器导出的 UTF-8 HTML 文件。")
        }
        var reader = BookmarkHTMLReader(bytes: Array(text.utf8))
        return try reader.read()
    }

    /// Keep the full URL, including repeated query keys and fragments. Reject
    /// credentials, ambiguous authorities and other browser-specific schemes.
    public static func isSafeURL(_ value: String) -> Bool {
        guard value.utf8.count <= maxFieldBytes else { return false }
        let prefix = value.prefix(8).lowercased()
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://"),
              !value.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 92 }),
              let parts = URLComponents(string: value), parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty, !host.contains(where: { $0.isWhitespace }),
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              host.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\?#")) == nil,
              parts.url != nil else { return false }
        // URLComponents reports nil both for an omitted port and one too
        // large to fit in Int. Check explicit ports separately from IPv6.
        let authority = value.utf8.dropFirst(prefix.hasPrefix("https://") ? 8 : 7)
            .prefix { $0 != 47 && $0 != 63 && $0 != 35 }
        if authority.contains(37) {
            guard let raw = String(decoding: authority, as: UTF8.self).removingPercentEncoding,
                  !raw.utf8.contains(where: { $0 <= 32 || $0 == 127 }),
                  raw.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\?#")) == nil else { return false }
        }
        if authority.contains(58), authority.last != 93 {
            guard let port = parts.port, (0...65_535).contains(port) else { return false }
        }
        return true
    }

    /// Browser importers differ in where they put a toolbar. Setting this to
    /// false emits its children directly alongside the other top-level items.
    public static func export(_ snapshot: Snapshot, separateToolbar: Bool = true) throws -> Data {
        guard snapshot.items.count <= maxItems else { throw FormatError("一次最多导出 100,000 个书签和文件夹。") }
        var ids: Set<String> = []
        for mark in snapshot.items {
            guard !mark.id.isEmpty, !mark.id.hasPrefix("@"), ids.insert(mark.id).inserted else {
                throw FormatError("书签编号无效或重复，无法导出。")
            }
            guard mark.title.utf8.count <= maxFieldBytes, !mark.title.utf8.contains(0) else {
                throw FormatError("书签标题过长或含有无效字符。")
            }
            if let url = mark.url, !isSafeURL(url) {
                throw FormatError("有书签使用了不支持或含有登录信息的网址，请先修正。")
            }
        }
        let children = Dictionary(grouping: snapshot.items, by: \.parent)
        var writer = BookmarkHTMLWriter(children: children)
        try writer.line("<!DOCTYPE NETSCAPE-Bookmark-file-1>")
        try writer.line(#"<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">"#)
        try writer.line(#"<META HTTP-EQUIV="Content-Security-Policy" CONTENT="default-src 'none'; base-uri 'none'; form-action 'none'">"#)
        try writer.line("<TITLE>Bookmarks</TITLE>")
        try writer.line("<H1>Bookmarks</H1>")
        try writer.line("<DL><p>")
        if separateToolbar, children["@bar"] != nil {
            try writer.line(#"    <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">书签栏</H3>"#)
            try writer.line("    <DL><p>")
            try writer.write(root: "@bar", indent: 2)
            try writer.line("    </DL><p>")
        } else {
            try writer.write(root: "@bar", indent: 1)
        }
        try writer.write(root: "@other", indent: 1)
        guard writer.written == snapshot.items.count else {
            throw FormatError("书签目录存在循环、上级丢失或父级不是文件夹，无法完整导出。")
        }
        try writer.line("</DL><p>")
        return writer.output
    }
}

private struct BookmarkHTMLWriter {
    let children: [String: [Mark]]
    var output = Data()
    var written = 0

    mutating func line(_ string: String) throws {
        guard output.count + string.utf8.count + 2 <= BookmarkHTML.maxBytes else {
            throw BookmarkHTML.FormatError("导出文件会超过 32 MiB，请分批导出。")
        }
        output.append(contentsOf: string.utf8)
        output.append(contentsOf: [13, 10])
    }

    private enum Entry {
        case record(Mark, Int)
        case end(Int)
    }

    mutating func write(root: String, indent: Int) throws {
        var stack = (children[root] ?? []).reversed().map { Entry.record($0, 0) }
        while let task = stack.popLast() {
            switch task {
            case let .end(depth):
                try line(String(repeating: "    ", count: depth + indent) + "</DL><p>")
            case let .record(mark, depth):
                written += 1
                let space = String(repeating: "    ", count: depth + indent)
                let title = Self.escape(mark.title)
                if let url = mark.url {
                    try line(space + #"<DT><A HREF="\#(Self.escape(url))">\#(title)</A>"#)
                } else {
                    guard depth < BookmarkHTML.maxDepth else {
                        throw BookmarkHTML.FormatError("书签目录超过 128 层，请降低层级后导出。")
                    }
                    try line(space + "<DT><H3>\(title)</H3>")
                    try line(space + "<DL><p>")
                    stack.append(.end(depth))
                    for child in (children[mark.id] ?? []).reversed() {
                        stack.append(.record(child, depth + 1))
                    }
                }
            }
        }
    }

    private static func escape(_ string: String) -> String {
        var result = ""
        result.reserveCapacity(string.utf8.count)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            case "\r": result += "&#13;"
            case "\n": result += "&#10;"
            case "\t": result += "&#9;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
