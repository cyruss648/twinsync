import Foundation
import SyncCore
import XCTest
@testable import TwinSync

final class PasswordVisibilityTests: XCTestCase {
    @MainActor
    func testReadInProgressCannotReturnAfterFocusLeavesAndComesBack() async {
        let peek = SavedPasswordPeek()
        let key = SavedPasswordContext(accountID: "example", epoch: UUID(), inspection: UUID())
        var active = true
        _ = await peek.show(key, current: { active }, authorize: {
            peek.lostFocus() // System authentication may briefly own focus.
        }, read: {
            active = false
            peek.lostFocus()
            active = true
            return "stale example"
        })
        XCTAssertNil(peek.password(for: key))
        XCTAssertNil(peek.focus)
        _ = await peek.show(key, current: { active }, authorize: {}, read: { "test only" })
        XCTAssertEqual(peek.password(for: key), "test only")
        XCTAssertNil(peek.password(for: .init(accountID: "other", epoch: key.epoch, inspection: key.inspection)))
        peek.lostFocus()
        XCTAssertNil(peek.password(for: key))
    }

    func testRevealExpiresAtExactDeadlineAndRequiresAnotherRequest() {
        let now = ContinuousClock.now
        var view = PasswordPresentation()
        let one = view.start()
        XCTAssertNil(view.visible(at: now))
        view.present("one\nexample", ticket: one, authorized: true, now: now)
        XCTAssertEqual(view.visible(at: now.advanced(by: .seconds(14))), "one\nexample")
        XCTAssertNil(view.visible(at: now.advanced(by: .seconds(15))))
        view.present("again", ticket: one, authorized: true, now: now.advanced(by: .seconds(16)))
        XCTAssertNil(view.visible(at: now.advanced(by: .seconds(17))))
        view.hide(ticket: one)
        XCTAssertNil(view.request)
        XCTAssertNil(view.deadline)
    }

    func testHideOrReplacementWhileAwaitingVerificationDoesNotResurrectValue() {
        var view = PasswordPresentation()
        let old = view.start()
        view.hide()
        view.present("previous", ticket: old, authorized: true)
        XCTAssertNil(view.visible())
        let current = view.start()
        view.present("late", ticket: old, authorized: true)
        XCTAssertNil(view.visible())
        view.present("current", ticket: current, authorized: true)
        view.hide(ticket: old)
        XCTAssertEqual(view.visible(), "current")
        view.hide()
        XCTAssertNil(view.visible())
    }

    func testInactiveWindowOrFailedReviewConsumesRequest() {
        var view = PasswordPresentation()
        let ticket = view.start()
        view.present("example", ticket: ticket, authorized: false)
        view.present("example", ticket: ticket, authorized: true)
        XCTAssertNil(view.visible())
        XCTAssertNil(view.request)
        let empty = view.start()
        view.present("", ticket: empty, authorized: true)
        XCTAssertNil(view.request)
    }

    @MainActor
    func testInspectionIsReadOnlyBoundToTheVisibleRevisionAndUnlock() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel(directory: base, listen: false)
        XCTAssertNil(model.fatal)
        // Only the in-memory vault supplies metadata. No OS verification or Keychain call.
        let sample = Vault.inMemory()
        let item = try sample.add(origin: "https://example.org", username: "one", password: "example")
        let other = try sample.add(origin: "https://example.org", username: "two", password: "other")
        let session = UUID(), epoch = model.lockEpoch
        model.credentials = [item, other]
        model.page = .vault
        model.panel = .inspectPassword(item, session)
        XCTAssertEqual(model.panel?.sensitive, true)
        XCTAssertNoThrow(try model.requireViewer(item, epoch: epoch, inspection: session))
        XCTAssertThrowsError(try model.requireViewer(other, epoch: epoch, inspection: session))
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: nil))
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: UUID()))
        XCTAssertThrowsError(try model.requireViewer(item, epoch: UUID(), inspection: session))
        model.search = "two"
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: session))
        model.search = ""
        model.credentials = [other]
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: session))
        model.credentials = [item, other]
        model.panel = .password(item, origin: item.origin)
        XCTAssertNoThrow(try model.requireViewer(item, epoch: epoch, inspection: nil))
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: session))
        model.panel = .inspectPassword(item, session)
        model.lock()
        XCTAssertNil(model.panel)
        XCTAssertThrowsError(try model.requireViewer(item, epoch: epoch, inspection: session))
    }
}
