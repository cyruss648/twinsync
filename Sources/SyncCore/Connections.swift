import Foundation

public struct RootRef: Codable, Equatable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case bar, other }
    public let id: String
    public let title: String
    public let kind: Kind
    public let syncing: Bool
    public init(id: String, title: String, kind: Kind, syncing: Bool = false) {
        self.id = id
        self.title = title
        self.kind = kind
        self.syncing = syncing
    }
    public var display: String {
        title.isEmpty ? (kind == .bar ? "书签栏" : "其他书签") : title
    }
}

public struct BrowserLink: Codable, Equatable, Sendable {
    public let instance: String
    public var bar: RootRef?
    public var other: RootRef?
    public init(instance: String, bar: RootRef?, other: RootRef?) {
        self.instance = instance
        self.bar = bar
        self.other = other
    }
    public var signature: Set<String> {
        var keys: Set<String> = []
        if bar != nil { keys.insert("@bar") }
        if other != nil { keys.insert("@other") }
        return keys
    }
    public func accepts(instance: String, roots: [RootRef]) -> Bool {
        guard self.instance == instance, !signature.isEmpty, !instance.isEmpty,
              Set(roots.map(\.id)).count == roots.count else { return false }
        for (selected, kind) in [(bar, RootRef.Kind.bar), (other, .other)] {
            if let selected {
                guard !selected.id.isEmpty, selected.kind == kind, roots.contains(where: {
                    $0.id == selected.id && $0.kind == selected.kind && $0.syncing == selected.syncing
                }) else { return false }
            }
        }
        return true
    }
}

public struct LinkPair: Codable, Equatable, Sendable {
    public var chrome: BrowserLink?
    public var zen: BrowserLink?
    public init(chrome: BrowserLink? = nil, zen: BrowserLink? = nil) {
        self.chrome = chrome
        self.zen = zen
    }
    public subscript(_ side: Side) -> BrowserLink? {
        get { side == .chrome ? chrome : zen }
        set {
            switch side {
            case .chrome: chrome = newValue
            case .zen: zen = newValue
            }
        }
    }
    public var ready: Bool {
        guard let chrome, let zen else { return false }
        return !chrome.signature.isEmpty && chrome.signature == zen.signature
    }
}

public struct Registration {
    public let support: URL
    public let executable: URL
    public init(executable: URL, support: URL = Identity.support) {
        self.executable = executable.standardizedFileURL
        self.support = support
    }
    public func url(_ side: Side) -> URL {
        Identity.registration(side, support: support)
    }
    public func manifest(_ side: Side) -> [String: Any] {
        var result: [String: Any] = [
            "name": Identity.name, "path": executable.path, "type": "stdio",
            "description": "TwinSync macOS • 双栖"
        ]
        if side == .chrome { result["allowed_origins"] = [Identity.chromeOrigin] }
        else { result["allowed_extensions"] = [Identity.zenID] }
        return result
    }
    public func installed(_ side: Side) -> Bool {
        guard let existing = try? existingManifest(side) else { return false }
        return NSDictionary(dictionary: existing).isEqual(to: manifest(side))
    }
    private func existingManifest(_ side: Side) throws -> [String: Any]? {
        let path = url(side)
        var value = stat()
        if lstat(path.path, &value) == -1 {
            if errno == ENOENT { return nil }
            throw Problem("无法检查 \(side.title) 的本机连接。")
        }
        guard value.st_uid == getuid(), value.st_mode & S_IFMT == S_IFREG, value.st_size < 65536,
              let data = try? Data(contentsOf: path),
              let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oldPath = existing["path"] as? String, oldPath.hasSuffix("/Contents/MacOS/TwinBridge"),
              NSDictionary(dictionary: existing).isEqual(to: Registration(executable: URL(fileURLWithPath: oldPath), support: support).manifest(side)) else {
            throw Problem("\(side.title) 的注册文件已被其他程序占用，未覆盖。")
        }
        return existing
    }
    public func install(_ side: Side) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw Problem("找不到连接组件。请从完整的双栖应用包启动。")
        }
        let url = url(side)
        let existing = try existingManifest(side)
        if existing != nil && installed(side) { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: manifest(side), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        if existing == nil { try data.write(to: url, options: .withoutOverwriting) }
        else { try data.write(to: url, options: .atomic) }
        guard chmod(url.path, 0o600) == 0, installed(side) else {
            throw Problem("写入后未能验证 \(side.title) 的注册文件。")
        }
    }
    public func uninstall(_ side: Side) throws {
        guard try existingManifest(side) != nil else { return }
        guard installed(side) else { throw Problem("注册指向另一份双栖，已保留。") }
        try FileManager.default.removeItem(at: url(side))
    }
}
