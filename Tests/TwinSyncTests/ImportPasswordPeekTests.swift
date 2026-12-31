import XCTest
import SyncCore
@testable import TwinSync

final class ImportPasswordPeekTests: XCTestCase {
    private typealias Context = ImportPasswordPeek.Context
    private let first = Context(preview: UUID(), epoch: UUID(), source: .chrome, row: 2)
    private let second = Context(preview: UUID(), epoch: UUID(), source: .chrome, row: 3)
    private enum Refusal: Error { case denied }

    @MainActor
    func testEachRowRequiresAuthorizationAndNeverReusesAnApproval() async {
        let peek = ImportPasswordPeek()
        var authorizations = 0
        for target in [first, second, second] {
            let issue = await peek.show(target, current: { true }, authorize: {
                XCTAssertTrue(peek.pending)
                XCTAssertNil(peek.password(for: self.first))
                XCTAssertNil(peek.password(for: self.second))
                authorizations += 1
            }, read: { "generated-\(target.row)" })
            XCTAssertNil(issue)
            XCTAssertTrue(peek.password(for: target) == "generated-\(target.row)")
            XCTAssertNil(peek.password(for: target == first ? second : first))
        }
        XCTAssertEqual(authorizations, 3)
        XCTAssertNil(peek.password(for: Context(preview: UUID(), epoch: second.epoch, source: .chrome, row: second.row)))
        XCTAssertNil(peek.password(for: Context(preview: second.preview, epoch: UUID(), source: .chrome, row: second.row)))
        XCTAssertNil(peek.password(for: Context(preview: second.preview, epoch: second.epoch, source: .zen, row: second.row)))
        peek.hide()
        XCTAssertNil(peek.row)
    }

    @MainActor
    func testRefusalAndInvalidatedSourceDoNotPublishValues() async {
        let peek = ImportPasswordPeek()
        let refusal = await peek.show(first, current: { true }, authorize: { throw Refusal.denied },
                                      read: { XCTFail("Read after refusal"); return "" })
        XCTAssertEqual(refusal, .authorization)
        XCTAssertNil(peek.row)
        let changed = await peek.show(first, current: { true }, authorize: {}, read: { throw Refusal.denied })
        XCTAssertEqual(changed, .invalidated)
        XCTAssertNil(peek.row)
        var valid = true
        _ = await peek.show(first, current: { valid }, authorize: { valid = false },
                            read: { XCTFail("Read after invalidation"); return "" })
        XCTAssertNil(peek.row)
        valid = true
        _ = await peek.show(first, current: { valid }, authorize: {}, read: { valid = false; return "unused" })
        XCTAssertNil(peek.row)
    }

    @MainActor
    func testStaleResultCannotReopenOrReplaceNewerDisclosure() async {
        let peek = ImportPasswordPeek()
        _ = await peek.show(first, current: { true }, authorize: { peek.hide() },
                            read: { XCTFail("Read after dismissal"); return "" })
        XCTAssertNil(peek.row)
        _ = await peek.show(first, current: { true }, authorize: {}, read: {
            peek.hide()
            _ = await peek.show(self.second, current: { true }, authorize: {}, read: { "new" })
            return "stale"
        })
        XCTAssertNil(peek.password(for: first))
        XCTAssertTrue(peek.password(for: second) == "new")
        peek.hide()
    }

    @MainActor
    func testResigningFocusDuringReadOrDisplayHidesTheValue() async {
        let peek = ImportPasswordPeek()
        _ = await peek.show(first, current: { true }, authorize: {},
                            read: { peek.lostFocus(); return "discarded" })
        XCTAssertNil(peek.row)
        _ = await peek.show(first, current: { true }, authorize: { peek.lostFocus() }, read: { "ephemeral" })
        XCTAssertTrue(peek.password(for: first) == "ephemeral")
        peek.lostFocus()
        XCTAssertNil(peek.row)
        XCTAssertNil(peek.password(for: first))
    }

    @MainActor
    func testDisclosureExpiresWithoutAnotherAction() async {
        let peek = ImportPasswordPeek()
        _ = await peek.show(first, current: { true }, authorize: {}, read: { "ephemeral" })
        peek.expire()
        XCTAssertTrue(peek.password(for: first) == "ephemeral")
        peek.expire(at: .now.advanced(by: .seconds(16)))
        XCTAssertNil(peek.row)
        XCTAssertNil(peek.password(for: first))
    }
}
