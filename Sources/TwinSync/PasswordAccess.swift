import SyncCore

/// One fixed verification window for viewing, copying and exporting passwords.
/// The owner schedules expiry and revokes any corresponding storage access.
@MainActor
final class PasswordAccess {
    typealias Instant = ContinuousClock.Instant
    static let lifetime: Duration = .seconds(600)

    private final class Request {
        var limit: Instant?
    }

    private let now: () -> Instant
    private var request: Request?
    private(set) var deadline: Instant?
    var pending: Bool { request != nil }
    var isActive: Bool { deadline.map { now() < $0 } ?? false }

    init(now: @escaping () -> Instant = { .now }) {
        self.now = now
    }

    func revoke() {
        request = nil
        deadline = nil
    }

    func expire() {
        if let limit = deadline ?? request?.limit, now() >= limit { revoke() }
    }

    /// Prepare on every use, publishing a new grant only after preparation
    /// succeeds. A failed preparation also invalidates a reused grant.
    func require(authenticate: @MainActor () async throws -> Void,
                 prepare: @MainActor (Instant) async throws -> Void) async throws -> Instant {
        try Task.checkCancellation()
        expire()
        guard !pending else { throw Problem("请等待当前密码操作完成。") }
        let attempt = Request()
        request = attempt
        do {
            let limit: Instant
            if let deadline {
                limit = deadline
            } else {
                try await authenticate()
                try validate(attempt)
                limit = now().advanced(by: Self.lifetime)
            }
            attempt.limit = limit
            try await prepare(limit)
            try validate(attempt)
            deadline = limit
            request = nil
            return limit
        } catch {
            // A late callback must leave a newer request or grant untouched.
            if request === attempt { revoke() }
            throw error
        }
    }

    private func validate(_ attempt: Request) throws {
        try Task.checkCancellation()
        guard request === attempt, attempt.limit.map({ now() < $0 }) ?? true else {
            throw Problem("密码访问已锁定或验证已过期，请重新操作。")
        }
    }
}
