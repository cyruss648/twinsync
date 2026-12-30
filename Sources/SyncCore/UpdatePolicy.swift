import Foundation

/// Sparkle owns the check/download preferences. Keeping the idle preference
/// independent lets a user suspend either prerequisite without losing it.
public struct UpdatePolicy: Equatable, Sendable {
    public static let intervals = [5, 10, 30, 60, 360, 1440]
    public static let project = URL(string: "https://github.com/cyruss648/twinsync")!
    public static let feed = project.appendingPathComponent("releases/latest/download/appcast.xml")

    public let checks: Bool
    public let downloads: Bool
    public let idleRestart: Bool
    public let minutes: Int

    public init(checks: Bool = true, downloads: Bool = false, idleRestart: Bool = false,
                seconds: TimeInterval = 1800) {
        self.checks = checks
        self.downloads = downloads
        self.idleRestart = idleRestart
        minutes = Self.intervals.first { Double($0 * 60) == seconds } ?? 30
    }

    public var automaticInstall: Bool { checks && downloads && idleRestart }
    public var canChangeIdle: Bool { idleRestart || (checks && downloads) }

    public func allowsRestart(automatic: Bool, activity: Activity) -> Bool {
        automatic ? (automaticInstall && activity.idle) : activity.mayRestart
    }

    /// Sparkle 2.11 schedules releases no sooner than one hour. Supply only the
    /// missing earlier wakeup. Its own timer owns all longer intervals.
    public func earlierCheck(sparkleDelay: TimeInterval, last: Date?, now: Date) -> TimeInterval? {
        guard checks, minutes < 60, sparkleDelay.isFinite, sparkleDelay > 1 else { return nil }
        let interval = Double(minutes * 60)
        let elapsed = last.map { now.timeIntervalSince($0) } ?? interval
        let remaining = elapsed.isFinite && elapsed >= 0 ? max(1, interval - elapsed) : interval
        return remaining < sparkleDelay ? remaining : nil
    }

    /// A disabled scheduler discards a pending background request. A manual
    /// check satisfies it too. Busy events coalesce into at most one request.
    public struct Checks: Sendable {
        public private(set) var pending = false
        public init() {}
        public mutating func deferCheck(enabled: Bool) { pending = enabled }
        public mutating func clear() { pending = false }
        public mutating func take(enabled: Bool, ready: Bool) -> Bool {
            if !enabled { clear() }
            guard pending, ready else { return false }
            clear()
            return true
        }
    }

    public struct Activity: Sendable, Equatable {
        public let occupied: Bool
        public let screenUnlocked: Bool
        public let vaultLocked: Bool
        public let inBackground: Bool

        public init(occupied: Bool, screenUnlocked: Bool, vaultLocked: Bool, inBackground: Bool) {
            self.occupied = occupied
            self.screenUnlocked = screenUnlocked
            self.vaultLocked = vaultLocked
            self.inBackground = inBackground
        }

        public var mayCheck: Bool { screenUnlocked && !occupied }
        public var mayRestart: Bool { mayCheck && vaultLocked }
        public var idle: Bool { mayRestart && inBackground }
    }

    /// Use monotonic time. A lost safety condition restarts the quiet period.
    /// After a denied quit, the same update can only be retried explicitly.
    public struct Installation: Sendable {
        public enum Phase: Sendable { case none, prepared, requested, paused }
        public private(set) var phase = Phase.none
        private var quietSince: TimeInterval?
        public static let quietSeconds: TimeInterval = 30
        public init() {}

        public mutating func prepare() {
            phase = .prepared
            quietSince = nil
        }
        public mutating func interruptQuietPeriod() { quietSince = nil }
        public mutating func pause() {
            if phase == .requested { phase = .paused }
            quietSince = nil
        }
        public mutating func requestManually(activity: Activity) -> Bool {
            guard activity.mayRestart, phase == .prepared || phase == .paused else { return false }
            phase = .requested
            return true
        }
        public mutating func requestIfIdle(policy: UpdatePolicy, activity: Activity, uptime: TimeInterval) -> Bool {
            guard phase == .prepared, policy.automaticInstall, activity.idle, uptime.isFinite, uptime >= 0 else {
                quietSince = nil
                return false
            }
            guard let start = quietSince, uptime >= start else {
                quietSince = uptime
                return false
            }
            guard uptime - start >= Self.quietSeconds else { return false }
            phase = .requested
            return true
        }
    }
}
