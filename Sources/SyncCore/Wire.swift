import Foundation

public enum Side: String, Codable, CaseIterable, Identifiable, Sendable {
    case chrome, zen
    public var id: String { rawValue }
    public var title: String { self == .chrome ? "Chrome" : "Zen" }
    public var other: Self { self == .chrome ? .zen : .chrome }
}

public struct Mark: Hashable, Codable, Sendable, Identifiable {
    public var id: String
    public var parent: String
    public var title: String
    public var url: String?
    public var folder: Bool { url == nil }
    public init(id: String, parent: String, title: String, url: String? = nil) {
        self.id = id
        self.parent = parent
        self.title = title
        self.url = url
    }
}

public struct Snapshot: Codable, Equatable, Sendable {
    public var items: [Mark]
    public var excluded: [String]
    public var protectedFolders: [String]?
    public init(items: [Mark], excluded: [String] = [], protectedFolders: [String]? = nil) {
        self.protectedFolders = protectedFolders
        self.items = items
        self.excluded = excluded
    }
}
