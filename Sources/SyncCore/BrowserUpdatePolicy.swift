import Foundation

/// A browser can be paired without reporting a version (versions up to 1.0.2).
/// No value reported by the browser is ever used to select a filesystem path.
public struct BrowserBuild: Equatable, Sendable {
    /// Self-reported install method. It is neither a signature check nor a
    /// pairing grant. Ignore unrecognized values without losing the connection.
    public enum Installation: String, Decodable, Sendable {
        case normal, development, unknown

        public init(from decoder: Decoder) throws {
            let value = try? decoder.singleValueContainer().decode(String.self)
            self = value.flatMap(Self.init(rawValue:)) ?? .unknown
        }
    }

    public let version: String?
    public let managed: Bool
    public let installation: Installation

    public init(version: String?, managed: Bool?, side: Side? = nil, installation: Installation? = nil) {
        self.version = version.flatMap { Self.components($0) == nil ? nil : $0 }
        // Before 1.0.4 Zen only reported its directory marker. Chrome keeps
        // using that protocol, independent of any other fields in the hello.
        if side == .zen, let installation {
            self.managed = self.version != nil && installation == .development && managed == true
            if self.version == nil || (installation == .normal && managed == true) {
                self.installation = .unknown
            } else {
                self.installation = installation
            }
        } else {
            self.managed = self.version != nil && managed == true
            self.installation = .unknown
        }
    }

    static func components(_ value: String) -> [UInt16]? {
        guard value.utf8.count <= 17 else { return nil }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { UInt16($0) }
        guard numbers.count == 3, numbers.contains(where: { $0 != 0 }),
              numbers.map(String.init).joined(separator: ".") == value else { return nil }
        return numbers
    }

    public static func older(_ left: String, than right: String) -> Bool {
        guard let a = components(left), let b = components(right) else { return false }
        return a.lexicographicallyPrecedes(b)
    }
}

public enum BrowserUpdatePolicy {
    public enum Action: Equatable, Sendable { case none, install, reload }

    /// Only files shipped in this app can be automatically installed. A browser
    /// session alone cannot authorize an installation, downgrade or switch of path.
    public static func next(registered: Bool, automatic: Bool, current: String?,
                            bundled: String, peer: BrowserBuild?) -> Action {
        guard registered, automatic, peer?.installation != .normal,
              BrowserBuild.components(bundled) != nil else { return .none }
        guard let current else { return .install }
        if BrowserBuild.older(current, than: bundled) { return .install }
        guard current == bundled, let peer, peer.managed, let running = peer.version,
              BrowserBuild.older(running, than: current) else { return .none }
        return .reload
    }
}

/// At most one automatic reload for a given profile and target until the
/// browser confirms a new connection. An acknowledgement only means "accepted".
public struct BrowserReload: Equatable, Sendable {
    public struct Request: Equatable, Sendable {
        public let id: String
        public let session: UUID
        public let instance: String
        public let from: String
        public let target: String
        fileprivate let started: TimeInterval
    }
    public enum Failure: Equatable, Sendable { case refused, timedOut, notConfirmed }
    public private(set) var waiting: Request?
    public private(set) var failure: Failure?
    private var last: Request?
    public static let timeout: TimeInterval = 35

    public init() {}

    public mutating func begin(session: UUID, instance: String, peer: BrowserBuild, target: String,
                               manual: Bool, idle: Bool, now: TimeInterval) -> Request? {
        guard idle, now.isFinite, waiting == nil, !instance.isEmpty, peer.managed,
              let running = peer.version, running != target,
              BrowserBuild.components(target) != nil else { return nil }
        if !manual {
            guard BrowserBuild.older(running, than: target) else { return nil }
            if let last, last.instance == instance, last.target == target { return nil }
        }
        let item = Request(id: UUID().uuidString, session: session, instance: instance,
                           from: running, target: target, started: now)
        failure = nil
        last = item
        waiting = item
        return item
    }

    public mutating func reply(session: UUID, request: String, accepted: Bool) {
        guard let waiting, waiting.session == session, waiting.id == request, !accepted else { return }
        self.waiting = nil
        failure = .refused
    }

    /// A different profile or a repeated hello on the old channel proves nothing.
    @discardableResult
    public mutating func connected(session: UUID, instance: String, peer: BrowserBuild) -> Bool {
        guard let last, last.instance == instance, last.session != session else { return false }
        if peer.managed && peer.version == last.target {
            self = BrowserReload()
            return true
        }
        if waiting != nil {
            waiting = nil
            failure = .notConfirmed
        }
        return false
    }

    public mutating func expire(now: TimeInterval) {
        guard let waiting, now - waiting.started >= Self.timeout else { return }
        self.waiting = nil
        failure = .timedOut
    }
}
