import XCTest
@testable import SyncCore

final class BrowserUpdatePolicyTests: XCTestCase {
    private let first = UUID()
    private let profile = UUID().uuidString
    private let old = BrowserBuild(version: "1.0.3", managed: true)
    private let new = BrowserBuild(version: "1.0.10", managed: true)
    private let legacy = BrowserBuild(version: nil, managed: nil)
    private let unmanaged = BrowserBuild(version: "1.0.3", managed: false)

    private func next(_ current: String?, _ peer: BrowserBuild?, registered: Bool = true, automatic: Bool = true,
                      bundled: String = "1.0.10") -> BrowserUpdatePolicy.Action {
        BrowserUpdatePolicy.next(registered: registered, automatic: automatic, current: current, bundled: bundled, peer: peer)
    }

    private func start(_ state: inout BrowserReload, from: BrowserBuild? = nil, target: String = "1.0.10",
                       manual: Bool = false, idle: Bool = true, now: TimeInterval = 9) -> BrowserReload.Request? {
        state.begin(session: first, instance: profile, peer: from ?? old, target: target, manual: manual, idle: idle, now: now)
    }

    func testOnlyCanonicalVersionsCanReportManagement() {
        for invalid in ["", "1.2", "1.2.3.4", ".1.2", "1..3", "1.2.", "001.2.3", "0.0.0",
                        "1.-1.0", "1.0.+1", "1.0.65536", "1.0.９", " 1.0.3", "1.0.3\n", "../1.0.3"] {
            XCTAssertEqual(BrowserBuild(version: invalid, managed: true), legacy, invalid)
            XCTAssertEqual(next(nil, old, bundled: invalid), .none)
            XCTAssertEqual(next(invalid, old), .none)
        }
        XCTAssertEqual(BrowserBuild(version: nil, managed: true), legacy)
        XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: nil), unmanaged)
        XCTAssertTrue(BrowserBuild(version: "65535.65535.65535", managed: true).managed)
        XCTAssertTrue(BrowserBuild.older("0.0.9", than: "0.0.10"))
        XCTAssertTrue(BrowserBuild.older("9.65535.65535", than: "10.0.0"))
        XCTAssertFalse(BrowserBuild.older("1.0.3", than: "1.0.3"))
        XCTAssertFalse(BrowserBuild.older("1.0.3", than: "1.0.2"))
    }

    func testDisabledAndUnregisteredSidesNeverMutate() {
        for current: String? in [nil, "1.0.3", "1.0.10", "1.1.0"] {
            XCTAssertEqual(next(current, old, registered: false), .none)
            XCTAssertEqual(next(current, old, automatic: false), .none)
        }
    }

    func testBrowserInstallationIsReportedOnlyForConsistentZenHello() {
        for managed: Bool? in [false, nil] {
            let normal = BrowserBuild(version: "1.0.4", managed: managed, side: .zen, installation: .normal)
            XCTAssertEqual(normal.installation, .normal)
            XCTAssertFalse(normal.managed)
            for current: String? in [nil, "1.0.3", "1.0.10"] {
                XCTAssertEqual(next(current, normal), .none)
            }
            var reload = BrowserReload()
            XCTAssertNil(start(&reload, from: normal, manual: true))
        }
        for report in [BrowserBuild.Installation.normal, .unknown, .development] {
            XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: true, side: .chrome, installation: report), old)
            XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: false, side: .chrome, installation: report), unmanaged)
            XCTAssertEqual(BrowserBuild(version: "bad", managed: true, side: .zen, installation: report), legacy)
        }
        XCTAssertEqual(BrowserBuild(version: nil, managed: false, side: .zen, installation: .normal), legacy)
        XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: true, side: .zen, installation: .normal), unmanaged)
        XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: true, side: .zen, installation: .unknown), unmanaged)
        XCTAssertEqual(BrowserBuild(version: "1.0.3", managed: true, side: .zen), old)
        let temporary = BrowserBuild(version: "1.0.3", managed: true, side: .zen, installation: .development)
        XCTAssertEqual(temporary.installation, .development)
        XCTAssertEqual(next("1.0.10", temporary), .reload)
    }

    func testAutomaticFilesUseBundleOnlyAndNeverDowngrade() {
        for peer: BrowserBuild? in [nil, old, legacy, unmanaged, new] {
            XCTAssertEqual(next(nil, peer), .install)
            XCTAssertEqual(next("1.0.3", peer), .install)
            XCTAssertEqual(next("2.0.0", peer), .none)
        }
        XCTAssertEqual(next("1.0.10", old), .reload)
        XCTAssertEqual(next("1.0.10", new), .none)
        XCTAssertEqual(next("1.0.10", nil), .none)
        XCTAssertEqual(next("1.0.10", legacy), .none)
        XCTAssertEqual(next("1.0.10", unmanaged), .none)
        XCTAssertEqual(next("1.0.3", new, bundled: "1.0.3"), .none)
    }

    func testNeverReloadAnUnmanagedBusyOrMatchingPeer() {
        var state = BrowserReload()
        for manual in [true, false] {
            XCTAssertNil(start(&state, from: unmanaged, manual: manual))
            XCTAssertNil(start(&state, from: legacy, manual: manual))
            XCTAssertNil(start(&state, from: new, manual: manual))
            XCTAssertNil(start(&state, target: "1.0.*", manual: manual))
            XCTAssertNil(start(&state, manual: manual, idle: false))
            XCTAssertNil(start(&state, manual: manual, now: .nan))
            XCTAssertNil(state.begin(session: first, instance: "", peer: old, target: "1.0.10",
                                     manual: manual, idle: true, now: 0))
        }
        XCTAssertEqual(state, BrowserReload())
    }

    func testExplicitRollbackCanRequestLowerVersion() throws {
        var state = BrowserReload()
        XCTAssertNil(start(&state, from: new, target: "1.0.3"))
        let request = try XCTUnwrap(start(&state, from: new, target: "1.0.3", manual: true))
        XCTAssertEqual(request.from, "1.0.10")
        XCTAssertEqual(request.target, "1.0.3")
        XCTAssertTrue(state.connected(session: UUID(), instance: profile, peer: old))
    }

    func testOnlySameProfileNewConnectionAndTargetConfirm() throws {
        var state = BrowserReload()
        let request = try XCTUnwrap(start(&state))
        XCTAssertNotNil(UUID(uuidString: request.id))
        XCTAssertNil(start(&state, manual: true))
        state.reply(session: first, request: request.id, accepted: true)
        XCTAssertFalse(state.connected(session: first, instance: profile, peer: new))
        XCTAssertFalse(state.connected(session: UUID(), instance: "other", peer: new))
        XCTAssertEqual(state.waiting, request)
        XCTAssertTrue(state.connected(session: UUID(), instance: profile, peer: new))
        XCTAssertEqual(state, BrowserReload())
    }

    func testNegativeReplyRequiresMatchingChannelAndIDThenAllowsManualRetry() throws {
        var state = BrowserReload()
        let request = try XCTUnwrap(start(&state))
        state.reply(session: first, request: "another", accepted: false)
        state.reply(session: UUID(), request: request.id, accepted: false)
        XCTAssertEqual(state.waiting, request)
        state.reply(session: first, request: request.id, accepted: false)
        XCTAssertEqual(state.failure, .refused)
        XCTAssertNil(start(&state))
        let retry = try XCTUnwrap(start(&state, manual: true))
        XCTAssertNotEqual(retry.id, request.id)
        state.reply(session: first, request: request.id, accepted: false)
        XCTAssertEqual(state.waiting, retry)
        XCTAssertNil(state.failure)
    }

    func testTimeoutDoesNotCauseReloadLoopAndLateHelloCanConfirm() throws {
        var state = BrowserReload()
        let request = try XCTUnwrap(start(&state, now: 100))
        state.expire(now: 100 + BrowserReload.timeout - 0.01)
        XCTAssertEqual(state.waiting, request)
        state.expire(now: 100 + BrowserReload.timeout)
        XCTAssertEqual(state.failure, .timedOut)
        XCTAssertNil(state.waiting)
        XCTAssertNil(start(&state, now: 1000))
        XCTAssertTrue(state.connected(session: UUID(), instance: profile, peer: new))
        XCTAssertEqual(state, BrowserReload())
    }

    func testUnexpectedHelloDoesNotCreateLoopOrConfirmUnmanagedCopy() throws {
        for build in [old, legacy, BrowserBuild(version: "1.0.10", managed: false)] {
            var state = BrowserReload()
            _ = try XCTUnwrap(start(&state))
            let connection = UUID()
            XCTAssertFalse(state.connected(session: connection, instance: profile, peer: build))
            XCTAssertEqual(state.failure, .notConfirmed)
            XCTAssertNil(state.begin(session: connection, instance: profile, peer: old, target: "1.0.10",
                                     manual: false, idle: true, now: 30))
            XCTAssertNotNil(start(&state, target: "1.0.11"))
        }
    }
}
