import XCTest
@testable import TwinSync

final class PasswordAccessTests: XCTestCase {
    private enum Failure: Error { case denied, unavailable }

    @MainActor
    func testViewCopyAndExportShareOnlyTheFirst600SecondsAfterVerification() async throws {
        let start = ContinuousClock.now
        var now = start
        let access = PasswordAccess(now: { now })
        var prompts = 0
        var preparations: [ContinuousClock.Instant] = []
        XCTAssertNil(access.deadline)
        XCTAssertFalse(access.isActive)
        XCTAssertFalse(access.pending)

        func use() async throws -> ContinuousClock.Instant {
            try await access.require(authenticate: {
                XCTAssertTrue(access.pending)
                XCTAssertFalse(access.isActive)
                prompts += 1
                now += .seconds(7)
            }, prepare: { limit in
                XCTAssertTrue(access.pending)
                preparations.append(limit)
                if preparations.count == 1 {
                    XCTAssertNil(access.deadline)
                    XCTAssertFalse(access.isActive)
                    now += .seconds(8)
                }
            })
        }

        let view = try await use()
        XCTAssertEqual(view, start + .seconds(607))
        XCTAssertTrue(access.isActive)
        XCTAssertFalse(access.pending)
        let copy = try await use()
        now = view - .seconds(1)
        access.expire()
        XCTAssertTrue(access.isActive)
        let export = try await use()
        XCTAssertEqual(copy, view)
        XCTAssertEqual(export, view)
        XCTAssertEqual(preparations, [view, view, view])
        XCTAssertEqual(prompts, 1)

        now = view
        XCTAssertFalse(access.isActive)
        // No scheduled expiry callback has run yet.
        let next = try await use()
        XCTAssertEqual(next, view + .seconds(607))
        XCTAssertEqual(prompts, 2)
        now = next
        access.expire()
        XCTAssertNil(access.deadline)
        XCTAssertFalse(access.isActive)
    }

    @MainActor
    func testRefusalAndFailedPreparationLeaveNoGrant() async throws {
        let access = PasswordAccess()
        do {
            _ = try await access.require(authenticate: { throw Failure.denied },
                                         prepare: { _ in XCTFail("Prepared after refusal") })
            XCTFail("Accepted a denied verification")
        } catch Failure.denied {}
        XCTAssertFalse(access.pending)
        XCTAssertNil(access.deadline)

        for cached in [false, true] {
            if cached { _ = try await access.require(authenticate: {}, prepare: { _ in }) }
            var verified = false
            do {
                _ = try await access.require(authenticate: { verified = true },
                                             prepare: { _ in throw Failure.unavailable })
                XCTFail("Accepted failed preparation")
            } catch Failure.unavailable {}
            XCTAssertEqual(verified, !cached)
            XCTAssertFalse(access.pending)
            XCTAssertNil(access.deadline)
        }
        var verified = false
        _ = try await access.require(authenticate: { verified = true }, prepare: { _ in })
        XCTAssertTrue(verified)
        access.revoke()
        XCTAssertFalse(access.isActive)
        XCTAssertNil(access.deadline)
    }

    @MainActor
    func testOverlappingRequestsCannotPromptTwiceOrReuseUnfinishedPreparation() async throws {
        let access = PasswordAccess()
        func overlap() async {
            let denied = try? await access.require(authenticate: { XCTFail("Duplicate verification") },
                                                   prepare: { _ in XCTFail("Concurrent preparation") })
            XCTAssertNil(denied)
            XCTAssertTrue(access.pending)
        }
        let first = try await access.require(authenticate: { await overlap() },
                                             prepare: { _ in await overlap() })
        let reused = try await access.require(authenticate: { XCTFail("Lost original grant") },
                                              prepare: { _ in await overlap() })
        XCTAssertEqual(reused, first)
        XCTAssertFalse(access.pending)
    }

    @MainActor
    func testLateAuthenticationCannotPrepareOrClearNewerPendingRequest() async throws {
        let access = PasswordAccess()
        let (waiting, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let old = Task {
            try? await access.require(authenticate: {
                await withCheckedContinuation { continuation in signal.yield(continuation) }
            }, prepare: { _ in XCTFail("Prepared after manual lock") })
        }
        var iterator = waiting.makeAsyncIterator()
        let paused = await iterator.next()
        XCTAssertTrue(access.pending)
        access.revoke()
        XCTAssertFalse(access.pending)
        let fresh = try await access.require(authenticate: {
            paused?.resume()
            let stale = await old.value
            XCTAssertNil(stale)
            XCTAssertTrue(access.pending)
        }, prepare: { _ in })
        XCTAssertEqual(access.deadline, fresh)
        XCTAssertFalse(access.pending)
    }

    @MainActor
    func testLatePreparationCannotRestoreRevokedGrantOrReplaceNewerGrant() async throws {
        var now = ContinuousClock.now
        let access = PasswordAccess(now: { now })
        let first = try await access.require(authenticate: {}, prepare: { _ in })
        now += .seconds(20)
        let stale = try? await access.require(authenticate: { XCTFail("Grant still valid") }, prepare: { _ in
            access.revoke()
            _ = try await access.require(authenticate: {}, prepare: { _ in })
        })
        XCTAssertNil(stale)
        XCTAssertEqual(access.deadline, first + .seconds(20))
        XCTAssertTrue(access.isActive)
    }

    @MainActor
    func testPreparationCrossingDeadlineFailsEvenWithoutTimer() async throws {
        for cached in [false, true] {
            var now = ContinuousClock.now
            let access = PasswordAccess(now: { now })
            if cached { _ = try await access.require(authenticate: {}, prepare: { _ in }) }
            let expired = try? await access.require(authenticate: {}, prepare: { limit in now = limit })
            XCTAssertNil(expired)
            XCTAssertNil(access.deadline)
            XCTAssertFalse(access.pending)
        }
    }

    @MainActor
    func testExpiryWhilePreparingAllowsNewRequestAndIgnoresLateFailure() async {
        var now = ContinuousClock.now
        let access = PasswordAccess(now: { now })
        let stale = try? await access.require(authenticate: {}, prepare: { limit in
            now = limit
            access.expire()
            XCTAssertFalse(access.pending)
            _ = try await access.require(authenticate: {}, prepare: { _ in })
            throw Failure.unavailable
        })
        XCTAssertNil(stale)
        XCTAssertEqual(access.deadline, now + .seconds(600))
    }

    @MainActor
    func testTaskCancellationDuringPreparationCannotPublishGrant() async {
        let access = PasswordAccess()
        let task = Task {
            try? await access.require(authenticate: {}, prepare: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertNil(access.deadline)
        XCTAssertFalse(access.pending)
    }
}
