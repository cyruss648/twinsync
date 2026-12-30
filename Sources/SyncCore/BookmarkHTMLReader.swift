import Foundation

/// The Netscape format uses optional </DT> and </p> tags. A folder is an H3
/// followed by a list, so a general XML parser would reject ordinary exports.
struct BookmarkHTMLReader {
    private struct Folder {
        let id: String
        let depth: Int
    }

    private var scanner: BookmarkScanner
    private var lists: [(name: String, folder: Folder)] = []
    private var pendingFolder: Folder?
    private var capture: BookmarkTag?
    private var text: [UInt8] = []
    private var items: [Mark] = []
    private var skipped = 0
    private var heading = ""
    private var menuFlag = false
    private var hasUnfiled = false
    private var hasHeader = false
    private var hasList = false
    private var hasDT = false
    private var inDescription = false
    private var deepest = 0

    private var current: Folder { lists.last?.folder ?? Folder(id: "@top", depth: 0) }

    init(bytes: [UInt8]) { scanner = BookmarkScanner(bytes: bytes) }

    mutating func read() throws -> BookmarkHTML.ImportResult {
        while let token = try scanner.next() {
            switch token {
            case .header:
                hasHeader = true
            case .text(let bytes):
                if capture != nil {
                    guard text.count + bytes.count <= BookmarkHTML.maxFieldBytes * 8 else {
                        throw BookmarkHTML.FormatError("书签标题过长，无法读取。")
                    }
                    text.append(contentsOf: bytes)
                }
            case .tag(let tag):
                try consume(tag)
            }
        }
        guard capture == nil, lists.isEmpty else {
            throw BookmarkHTML.FormatError("书签文件不完整，请重新导出后再导入。")
        }
        // Some Safari-style exports omit the outer list around flat records.
        let flatFile = hasHeader && hasDT && (!items.isEmpty || skipped > 0)
        guard hasList && (hasHeader || hasDT) || flatFile else {
            throw BookmarkHTML.FormatError("未找到书签列表。请选择浏览器导出的 Netscape HTML 书签文件。")
        }
        try assignTopLevel()
        return BookmarkHTML.ImportResult(snapshot: Snapshot(items: items), skipped: skipped)
    }

    private mutating func consume(_ tag: BookmarkTag) throws {
        switch tag.name {
        case "dl", "ul", "menu":
            try finishCapture()
            inDescription = false
            if tag.closing {
                guard lists.popLast()?.name == tag.name else {
                    throw BookmarkHTML.FormatError("文件夹的起止标记不匹配，请重新导出书签。")
                }
            } else {
                guard lists.count < BookmarkHTML.maxDepth + 2 else {
                    throw BookmarkHTML.FormatError("书签目录超过 128 层，请降低层级后导入。")
                }
                let container = pendingFolder ?? current
                lists.append((tag.name, container))
                hasList = hasList || tag.name == "dl" || hasHeader
            }
            pendingFolder = nil
        case "dt", "dd", "hr":
            try finishCapture()
            if tag.name == "dt", !tag.closing {
                inDescription = false
                hasDT = true
                pendingFolder = nil
            } else if tag.name == "dd" {
                inDescription = !tag.closing
            }
        case "a", "h3", "h1":
            if tag.closing {
                if capture?.name == tag.name { try finishCapture() }
            } else if tag.name == "h1" || (!inDescription && (!lists.isEmpty || hasDT)) {
                try finishCapture()
                capture = tag
                pendingFolder = nil
            }
        default:
            break
        }
    }

    private mutating func finishCapture() throws {
        guard let tag = capture else { return }
        capture = nil
        let title = BookmarkEntities.decode(text[...])
        text.removeAll(keepingCapacity: true)
        guard title.utf8.count <= BookmarkHTML.maxFieldBytes, !title.utf8.contains(0) else {
            throw BookmarkHTML.FormatError("书签标题过长或含有无效字符。")
        }
        if tag.name == "h1" {
            if lists.isEmpty {
                heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
                menuFlag = tag.enabled("bookmarks_menu")
            }
            return
        }
        guard items.count + skipped < BookmarkHTML.maxItems else {
            throw BookmarkHTML.FormatError("一次最多导入 100,000 个书签和文件夹。")
        }
        if tag.name == "a" {
            guard let address = tag.attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  BookmarkHTML.isSafeURL(address) else {
                skipped += 1
                return
            }
            items.append(Mark(id: UUID().uuidString, parent: current.id, title: title, url: address))
            return
        }
        // Special root attributes are only meaningful at the document root.
        let root = current.id == "@top"
        if root && (tag.enabled("personal_toolbar_folder") || tag.attributes["id"]?.lowercased() == "bookmarksbar") {
            pendingFolder = Folder(id: "@bar", depth: 0)
        } else if root && tag.enabled("unfiled_bookmarks_folder") {
            hasUnfiled = true
            pendingFolder = Folder(id: "@other", depth: 0)
        } else {
            guard current.depth < BookmarkHTML.maxDepth else {
                throw BookmarkHTML.FormatError("书签目录超过 128 层，请降低层级后导入。")
            }
            let separate = tag.enabled("bookmarks_menu") || tag.enabled("mobile_bookmarks_folder")
            let parent = root && separate ? "@other" : current.id
            let folder = Folder(id: UUID().uuidString, depth: current.depth + 1)
            items.append(Mark(id: folder.id, parent: parent, title: title))
            deepest = max(deepest, folder.depth)
            pendingFolder = folder
        }
    }

    /// Firefox writes its menu as the H1 root and adds special toolbar and
    /// unfiled subtrees. Chromium writes other bookmarks directly at the top.
    private mutating func assignTopLevel() throws {
        let knownMenu = ["bookmarks menu", "书签菜单", "書籤選單", "書籤功能表"].contains(heading.lowercased())
        let localizedMenu = hasUnfiled && !heading.isEmpty && heading.lowercased() != "bookmarks"
        let wrap = (menuFlag || knownMenu || localizedMenu) && items.contains { $0.parent == "@top" }
        let parent = wrap ? UUID().uuidString : "@other"
        if wrap {
            guard items.count < BookmarkHTML.maxItems, deepest < BookmarkHTML.maxDepth else {
                throw BookmarkHTML.FormatError("菜单书签超过最大数量或目录深度，请分批导入。")
            }
            items.insert(Mark(id: parent, parent: "@other", title: heading.isEmpty ? "书签菜单" : heading), at: 0)
        }
        for i in items.indices where items[i].parent == "@top" { items[i].parent = parent }
    }
}

private struct BookmarkTag {
    let name: String
    let closing: Bool
    var attributes: [String: String] = [:]

    func enabled(_ key: String) -> Bool {
        guard let value = attributes[key] else { return false }
        return !["false", "no", "0"].contains(value.lowercased())
    }
}

/// A bounded, forward-only scanner. Only useful attributes are materialized.
/// Even a large base64 favicon is passed over without decoding it.
private struct BookmarkScanner {
    enum Token {
        case header
        case text(ArraySlice<UInt8>)
        case tag(BookmarkTag)
    }

    let bytes: [UInt8]
    var position = 0
    var tags = 0
    private static let ignored: Set<String> = [
        "script", "style", "title", "textarea", "iframe", "object", "noscript", "template", "svg", "math"
    ]
    private static let attributes: Set<String> = [
        "href", "personal_toolbar_folder", "bookmarks_menu", "unfiled_bookmarks_folder",
        "mobile_bookmarks_folder", "id"
    ]
    private static let unfinished = BookmarkHTML.FormatError("书签文件中有未结束的标记，请重新导出。")

    mutating func next() throws -> Token? {
        while position < bytes.count {
            let start = position
            if bytes[position] != 60 {
                while position < bytes.count && bytes[position] != 60 { position += 1 }
                return .text(bytes[start..<position])
            }
            position += 1
            if bytes[position...].starts(with: [33, 45, 45]) { // <!--
                position += 3
                while position + 2 < bytes.count {
                    if bytes[position] == 45, bytes[position + 1] == 45, bytes[position + 2] == 62 { break }
                    position += 1
                }
                guard position + 2 < bytes.count else { throw Self.unfinished }
                position += 3
                continue
            }
            if consume(33) || consume(63) { // A doctype is just a marker. Never resolve a DTD.
                let first = position
                try skipToEnd()
                let declaration = String(decoding: bytes[first..<(position - 1)].prefix(128), as: UTF8.self)
                if declaration.lowercased().hasPrefix("doctype netscape-bookmark-file-1") { return .header }
                continue
            }
            let closing = consume(47)
            guard position < bytes.count && isLetter(bytes[position]) else {
                return .text(bytes[start..<position])
            }
            tags += 1
            guard tags <= 1_200_000 else { throw BookmarkHTML.FormatError("文件包含过多 HTML 标记，无法导入。") }
            let first = position
            while position < bytes.count && isNameByte(bytes[position]) { position += 1 }
            let name = String(decoding: bytes[first..<position].prefix(64), as: UTF8.self).lowercased()
            var tag = BookmarkTag(name: name, closing: closing)
            let selfClosing = try readAttributes(into: &tag)
            if !closing && !selfClosing && Self.ignored.contains(name) {
                try skipRaw(name)
                continue
            }
            return .tag(tag)
        }
        return nil
    }

    private mutating func readAttributes(into tag: inout BookmarkTag) throws -> Bool {
        while position < bytes.count {
            skipWhitespace()
            if consume(62) { return false }
            if consume(47) {
                if consume(62) { return true }
                continue
            }
            let start = position
            while position < bytes.count && isNameByte(bytes[position]) { position += 1 }
            if start == position {
                if position < bytes.count { position += 1 }
                continue
            }
            let key = String(decoding: bytes[start..<position].prefix(64), as: UTF8.self).lowercased()
            skipWhitespace()
            var value = bytes[position..<position]
            if consume(61) {
                skipWhitespace()
                if position < bytes.count, bytes[position] == 34 || bytes[position] == 39 {
                    let quote = bytes[position]
                    position += 1
                    let begin = position
                    while position < bytes.count && bytes[position] != quote { position += 1 }
                    value = bytes[begin..<position]
                    guard consume(quote) else { throw Self.unfinished }
                } else {
                    let begin = position
                    while position < bytes.count && !isSpace(bytes[position]) && bytes[position] != 62 { position += 1 }
                    value = bytes[begin..<position]
                }
            }
            if Self.attributes.contains(key) {
                if tag.attributes[key] != nil || value.count > BookmarkHTML.maxFieldBytes * 8 {
                    tag.attributes[key] = key == "href" ? "" : "false"
                } else {
                    tag.attributes[key] = BookmarkEntities.decode(value)
                }
            }
        }
        throw Self.unfinished
    }

    private mutating func skipRaw(_ name: String) throws {
        let end = Array(("</" + name).utf8)
        while position + end.count < bytes.count {
            if bytes[position] == 60 {
                let following = bytes[position + end.count]
                if following == 62 || isSpace(following) {
                    let candidate = bytes[position..<(position + end.count)]
                    if candidate.elementsEqual(end, by: { left, right in
                        let lower = left >= 65 && left <= 90 ? left + 32 : left
                        return lower == right
                    }) {
                        position += end.count
                        try skipToEnd()
                        return
                    }
                }
            }
            position += 1
        }
        throw Self.unfinished
    }

    private mutating func skipToEnd() throws {
        while position < bytes.count {
            if consume(62) { return }
            let byte = bytes[position]
            position += 1
            if byte == 34 || byte == 39 {
                while position < bytes.count && bytes[position] != byte { position += 1 }
                guard consume(byte) else { throw Self.unfinished }
            }
        }
        throw Self.unfinished
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard position < bytes.count, bytes[position] == byte else { return false }
        position += 1
        return true
    }

    private mutating func skipWhitespace() {
        while position < bytes.count && isSpace(bytes[position]) { position += 1 }
    }

    private func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
    private func isSpace(_ byte: UInt8) -> Bool { (9...13).contains(byte) || byte == 32 }
    private func isNameByte(_ byte: UInt8) -> Bool {
        isLetter(byte) || (48...57).contains(byte) || byte == 45 || byte == 95 || byte == 58 || byte == 46
    }
}
