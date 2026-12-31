import CryptoKit
import XCTest
import SyncCore
@testable import TwinSync

/// The application connects the real in-memory LibraryPeer to exactly one
/// synthetic browser. All archives use temporary directories and a test key.
final class FirstTransferTests: XCTestCase {
    @MainActor private final class Browser: BookClient {
        let side: Side
        let instance = UUID().uuidString
        let roots = [RootRef(id: "root", title: "Bar", kind: .bar)]
        var snapshot = Snapshot(items: [
            Mark(id: "shared", parent: "@bar", title: "Shared"),
            Mark(id: "private", parent: "@bar", title: "Browser only"),
            Mark(id: "kept", parent: "private", title: "Keep", url: "https://kept.example/")
        ], excluded: ["excluded"], protectedFolders: ["private"])
        var batches: [[BookmarkOperation]] = []
        var onApply: (() -> Void)?

        init(_ side: Side) { self.side = side }

        func read(_ link: BrowserLink) async throws -> Snapshot { snapshot }

        func apply(_ batch: [BookmarkOperation], link: BrowserLink) async throws -> [String: String] {
            batches.append(batch)
            var ids = [String: String]()
            for op in batch {
                guard op.kind == .create, op.before == nil, let row = op.after, op.side == side else {
                    throw Problem("Unexpected edit, removal or direction")
                }
                ids[row.id] = UUID().uuidString
                snapshot.items.append(row.resolved(ids))
            }
            onApply?()
            return ids
        }
    }

    @MainActor private final class Fixture {
        let browser: Browser
        let link: BrowserLink
        let store: LibraryStore
        let archive: BrowserBackupStore
        var state = LibraryState()
        var allowed = true
        var skipJournal = false

        init(root: URL, side: Side, count: Int) throws {
            browser = Browser(side)
            link = BrowserLink(instance: browser.instance, bar: browser.roots[0], other: nil)
            store = try LibraryStore(directory: root)
            archive = BrowserBackupStore(directory: root, testKey: SymmetricKey(size: .bits256))
            state.links[side] = link
            state.links[side.other] = BrowserLink(instance: UUID().uuidString, bar: browser.roots[0], other: nil)
            let folder = try state.catalogue.save(parent: "@bar", title: "Shared", url: nil)
            let child = try state.catalogue.save(parent: folder.id, title: "Nested", url: nil)
            let links = (0..<count).map { Mark(id: "link-\($0)", parent: child.id, title: "Link \($0)",
                                              url: "https://example.test/\($0)") }
            try state.catalogue.integrate(Snapshot(items: [folder, child] + links), roots: link.signature,
                                          target: side.other.browser)
            try state.catalogue.save(parent: "@other", title: "Outside this scope", url: nil)
            let pairs = state.catalogue.scope(link.signature).items.map { BookmarkPair(chrome: $0, zen: $0) }
            state.baselines[side.other.rawValue] = BookmarkBaseline(pairs: pairs)
            state.lastSync[side.other.rawValue] = Date()
            try store.save(state)
        }

        func preview(restore: Bool = false, recovery: Bool = false) async throws -> DirectPlan {
            let peer = LibraryPeer(remote: browser.side, link: link, catalogue: state.catalogue)
            let clients = try peer.pair(with: browser, boundTo: link)
            let first = try await clients.read()
            let plan = try BookmarkMerger.plan(chrome: first.chrome, zen: first.zen,
                                               baseline: state.baselines[browser.side.rawValue])
            return DirectPlan(side: browser.side, link: link, session: UUID(), revision: state.catalogue.revision,
                              authorization: UUID(), initial: first, backup: restore ? first.zen : nil,
                              clients: clients, plan: plan, recovery: recovery)
        }

        func backup(instance: String? = nil) throws -> BackupTicket {
            try BackupTicket.prepare(archive, target: browser.side.browser, profile: instance ?? browser.instance,
                                     purpose: .direct, bookmarks: .file(try BookmarkHTML.export(browser.snapshot)),
                                     passwords: .file(Data("url,username,password\nhttps://example.test/,demo,test\n".utf8)),
                                     directSnapshot: browser.snapshot)
        }

        func commit(_ plan: DirectPlan, ticket: BackupTicket?, mode: DirectMode = .toBrowser) async throws {
            let next = try await plan.execute(mode: mode, ticket: ticket, current: { self.state }, validate: {
                guard self.allowed else { throw Problem("Authorization revoked") }
            }) {
                if !self.skipJournal {
                    self.state = try self.store.begin(plan.initial, state: self.state, side: plan.side,
                                                      toBrowserOnly: mode == .toBrowser)
                }
            }
            try store.save(next)
            state = try store.load()
            XCTAssertEqual(state, next)
        }

        func expectStop(_ plan: DirectPlan, ticket: BackupTicket?, mode: DirectMode = .toBrowser,
                        file: StaticString = #filePath, line: UInt = #line) async {
            do {
                try await commit(plan, ticket: ticket, mode: mode)
                XCTFail("Transfer should have stopped", file: file, line: line)
            } catch {}
        }
    }

    @MainActor private func fixture(_ side: Side = .zen, count: Int = 3) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return try Fixture(root: root, side: side, count: count)
    }

    @MainActor func testEitherTargetReceivesOnlyMissingRowsAndRepeatIsReadOnly() async throws {
        for side in Side.allCases {
            let test = try fixture(side)
            let library = test.state, original = test.browser.snapshot
            let preview = try await test.preview()
            let summary = try XCTUnwrap(FirstTransfer(preview))
            XCTAssertEqual(summary.additions.count, 4)
            XCTAssertEqual(summary.browserOnly, 2)
            XCTAssertTrue(summary.additions.allSatisfy { $0.side == side && $0.kind == .create })
            let ticket = try test.backup()
            try await test.commit(preview, ticket: ticket)
            XCTAssertFalse(ticket.available)
            XCTAssertEqual(try test.archive.read(ticket.backup.id).metadata.passwordCount, 1)
            XCTAssertEqual(try test.store.readBackup(XCTUnwrap(test.state.backups.first)), preview.initial)
            XCTAssertEqual(test.state.backups.first?.isFirstTransfer, true)
            XCTAssertNil(test.state.interruptedFirstTransfer)
            XCTAssertEqual(test.state.catalogue, library.catalogue)
            XCTAssertEqual(test.state.links, library.links)
            XCTAssertEqual(test.state.lastSync, library.lastSync)
            XCTAssertEqual(test.state.baselines, library.baselines)
            XCTAssertNil(test.state.interrupted)
            XCTAssertEqual(test.browser.snapshot.items.count, original.items.count + summary.additions.count)
            XCTAssertTrue(Set(original.items).isSubset(of: Set(test.browser.snapshot.items)))
            XCTAssertEqual(test.browser.snapshot.protectedFolders, original.protectedFolders)
            XCTAssertFalse(test.browser.snapshot.items.contains { $0.title == "Outside this scope" })
            let check = try await test.preview()
            let remaining = try XCTUnwrap(FirstTransfer(check))
            XCTAssertTrue(remaining.additions.isEmpty)
            XCTAssertEqual(remaining.browserOnly, 2)
            let saved = test.state
            await test.expectStop(check, ticket: nil)
            XCTAssertEqual(try test.store.load(), saved)
            XCTAssertEqual(test.browser.batches.count, 1)
        }
    }

    @MainActor func testMergeStillSavesBothDirectionsAndBlocksFutureFirstTransfer() async throws {
        let test = try fixture()
        let preview = try await test.preview()
        let count = test.state.catalogue.items.count
        try await test.commit(preview, ticket: test.backup(), mode: .merge)
        XCTAssertEqual(test.state.catalogue.items.count, count + 2)
        XCTAssertNotNil(test.state.baselines["zen"])
        XCTAssertNotNil(test.state.lastSync["zen"])
        let second = try await test.preview()
        XCTAssertTrue(second.plan.operations.isEmpty)
        XCTAssertNil(FirstTransfer(second))
    }

    @MainActor func testRestoreRecoveryBaselineAndInterruptedStatesStayIneligible() async throws {
        let test = try fixture()
        let restore = try await test.preview(restore: true)
        let recovery = try await test.preview(recovery: true)
        XCTAssertNil(FirstTransfer(restore))
        XCTAssertNil(FirstTransfer(recovery))
        let current = try await test.preview()
        let ticket = try test.backup()
        await test.expectStop(restore, ticket: ticket)
        await test.expectStop(recovery, ticket: ticket)
        test.state.interrupted = UUID()
        await test.expectStop(current, ticket: ticket)
        test.state.interrupted = nil
        test.state.baselines["zen"] = BookmarkBaseline()
        await test.expectStop(current, ticket: ticket)
        XCTAssertTrue(ticket.available)
        XCTAssertTrue(test.browser.batches.isEmpty)
        XCTAssertTrue(test.state.backups.isEmpty)
    }

    @MainActor func testRequiresMatchingTicketCurrentSnapshotAndLiveJournal() async throws {
        let test = try fixture()
        let preview = try await test.preview()
        await test.expectStop(preview, ticket: nil)
        await test.expectStop(preview, ticket: try test.backup(instance: UUID().uuidString))
        let ticket = try test.backup()
        let original = test.browser.snapshot
        test.browser.snapshot.items[0].title = "Changed during backup"
        await test.expectStop(preview, ticket: ticket)
        XCTAssertFalse(ticket.available)
        test.browser.snapshot = original
        await test.expectStop(preview, ticket: ticket)
        test.skipJournal = true
        await test.expectStop(preview, ticket: try test.backup())
        XCTAssertTrue(test.browser.batches.isEmpty)
        XCTAssertTrue(test.state.backups.isEmpty)
    }

    @MainActor func testFailedReadbackLeavesRecoveryAndNoLibraryChanges() async throws {
        let test = try fixture(count: 215)
        let state = test.state, preview = try await test.preview()
        test.browser.onApply = { [weak test] in test?.browser.snapshot.items[0].title = "Concurrent edit" }
        await test.expectStop(preview, ticket: try test.backup())
        XCTAssertEqual(test.browser.batches.map(\.count), [180])
        let disk = try test.store.load()
        XCTAssertEqual(disk.interrupted, try XCTUnwrap(disk.backups.first?.id))
        XCTAssertEqual(disk.catalogue, state.catalogue)
        XCTAssertEqual(disk.baselines, state.baselines)
    }

    @MainActor func testRevokedAuthorizationStopsBeforeNextBatch() async throws {
        let test = try fixture(count: 215)
        let preview = try await test.preview()
        test.browser.onApply = { [weak test] in test?.allowed = false }
        await test.expectStop(preview, ticket: try test.backup())
        XCTAssertEqual(test.browser.batches.map(\.count), [180])
        XCTAssertNotNil(try test.store.load().interrupted)
    }

    @MainActor func testInterruptedDirectionSurvivesReloadAndCannotBecomeTwoWay() async throws {
        let test = try fixture(count: 215)
        let original = test.state
        let preview = try await test.preview()
        test.browser.onApply = { [weak test] in test?.allowed = false }
        await test.expectStop(preview, ticket: try test.backup())
        test.browser.onApply = nil
        test.allowed = true
        test.state = try test.store.load()
        let pending = try XCTUnwrap(test.state.interruptedFirstTransfer)
        XCTAssertEqual(pending.side, .zen)
        let guide = try XCTUnwrap(FirstTransfer.interruptionGuide(test.state))
        XCTAssertTrue(guide.contains("重置同步记录"))
        XCTAssertTrue(guide.contains("仅向 Zen 补齐"))
        let retry = try await test.preview(recovery: true)
        let approval = try test.backup()
        await test.expectStop(retry, ticket: approval, mode: .merge)
        await test.expectStop(preview, ticket: approval)
        XCTAssertTrue(approval.available)
        XCTAssertThrowsError(try test.store.begin(retry.initial, state: test.state, side: .zen))
        XCTAssertEqual(test.browser.batches.count, 1)
        XCTAssertEqual(test.state, try test.store.load())
        let history = test.state.backups
        try test.state.endRecovery(pending)
        XCTAssertThrowsError(try test.state.endRecovery(pending))
        XCTAssertEqual(test.state.backups, history)
        XCTAssertEqual(test.state.catalogue, original.catalogue)
        XCTAssertEqual(test.state.links, original.links)
        XCTAssertEqual(test.state.baselines, original.baselines)
        XCTAssertNil(test.state.interrupted)
        let remaining = try await test.preview()
        XCTAssertEqual(FirstTransfer(remaining)?.additions.count, 36)
        try await test.commit(remaining, ticket: test.backup())
        XCTAssertEqual(test.browser.batches.map(\.count), [180, 36])
        XCTAssertEqual(test.state.catalogue, original.catalogue)
        XCTAssertEqual(test.state.baselines, original.baselines)
        XCTAssertNil(test.state.interruptedFirstTransfer)
    }

    @MainActor func testLegacySnapshotsWithoutDirectionStillSupportNormalRecovery() async throws {
        let test = try fixture()
        let preview = try await test.preview()
        let legacy = try test.store.begin(preview.initial, state: test.state, side: .zen)
        let text = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        XCTAssertFalse(text.contains("toBrowserOnly"))
        test.state = try test.store.load()
        let record = try XCTUnwrap(test.state.backups.first)
        XCTAssertFalse(record.isFirstTransfer)
        XCTAssertNil(FirstTransfer.interruptionGuide(test.state))
        XCTAssertEqual(try test.store.readBackup(record), preview.initial)
        let recover = try await test.preview(recovery: true)
        try await test.commit(recover, ticket: test.backup(), mode: .merge)
        XCTAssertNil(test.state.interrupted)
        XCTAssertNotNil(test.state.baselines["zen"])
    }

    @MainActor func testIdenticalSiblingFoldersStopBeforeBackupButDifferentParentsAreFine() async throws {
        for side in Side.allCases {
            let test = try fixture(side)
            var source = test.state.catalogue.scope(test.link.signature)
            source.items += [Mark(id: "a", parent: "@bar", title: "Same"),
                             Mark(id: "b", parent: "@bar", title: "Same")]
            try test.state.catalogue.integrate(source, roots: test.link.signature, target: side.other.browser)
            let ambiguous = try await test.preview()
            let first = try XCTUnwrap(FirstTransfer(ambiguous))
            XCTAssertFalse(first.canWrite)
            XCTAssertTrue(try XCTUnwrap(first.problem).contains("同名文件夹"))
            let approval = try test.backup()
            await test.expectStop(ambiguous, ticket: approval)
            XCTAssertTrue(approval.available)
            XCTAssertTrue(test.browser.batches.isEmpty)
            XCTAssertTrue(test.state.backups.isEmpty)
            source.items[source.items.count - 1].parent = "a"
            try test.state.catalogue.integrate(source, roots: test.link.signature, target: side.other.browser)
            let distinct = try await test.preview()
            XCTAssertEqual(FirstTransfer(distinct)?.canWrite, true)
            try await test.commit(distinct, ticket: test.backup())
            let repeated = try await test.preview()
            XCTAssertEqual(FirstTransfer(repeated)?.additions.count, 0)
        }
    }
}
