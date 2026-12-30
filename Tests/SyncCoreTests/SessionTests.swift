import Foundation
import XCTest
import CryptoKit
@testable import SyncCore

@MainActor
private final class FakePeer: BookClient {
    let side: Side
    let instance = UUID().uuidString
    let roots = [RootRef(id: "1", title: "Bar", kind: .bar), RootRef(id: "2", title: "Other", kind: .other)]
    var link: BrowserLink { BrowserLink(instance: instance, bar: roots[0], other: roots[1]) }
    var snapshot: Snapshot
    var writes = 0
    var failReply = false
    var afterChange = false
    var reads = 0
    init(_ side: Side, _ items: [Mark]) { self.side = side; self.snapshot = Snapshot(items: items) }
    func read(_ link: BrowserLink) async throws -> Snapshot { reads += 1; return snapshot }
    func apply(_ batch: [BookmarkOperation], link: BrowserLink) async throws -> [String: String] {
        writes += 1
        var ids = [String: String]()
        for op in batch {
            let before = op.before?.resolved(ids)
            if let before {
                guard let index = snapshot.items.firstIndex(of: before) else { throw Problem("stale") }
                snapshot.items.remove(at: index)
            }
            if op.kind == .create, let after = op.after { ids[after.id] = UUID().uuidString }
            if let after = op.after { snapshot.items.append(after.resolved(ids)) }
        }
        if afterChange { snapshot.items.append(Mark(id: "external", parent: "@other", title: "changed")) }
        if failReply { throw Problem("test timeout") }
        return ids
    }
}

final class SessionTests: XCTestCase {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TwinSync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }
    func testRegistrationIsScopedAndRefusesForeignOwners() throws {
        let base = try folder()
        let host = base.appendingPathComponent("QA.app/Contents/MacOS/TwinBridge")
        try FileManager.default.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: host.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        let service = Registration(executable: host, support: base)
        for side in Side.allCases {
            try service.install(side)
            try service.install(side)
            XCTAssertTrue(service.installed(side))
            let file = service.url(side)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            XCTAssertEqual(json["path"] as? String, host.path)
            XCTAssertEqual(json[side == .zen ? "allowed_extensions" : "allowed_origins"] as? [String], [side == .zen ? Identity.zenID : Identity.chromeOrigin])
            try service.uninstall(side)
            let other = Data("{}".utf8)
            try other.write(to: file)
            XCTAssertThrowsError(try service.install(side))
            XCTAssertThrowsError(try service.uninstall(side))
            XCTAssertEqual(try Data(contentsOf: file), other)
        }
    }

    func testCallerAndFrameRestrictions() throws {
        XCTAssertEqual(Identity.side(arguments: ["QA", Identity.chromeOrigin]), .chrome)
        XCTAssertEqual(Identity.side(arguments: ["QA", "/native/app.twinsync.local.json", Identity.zenID]), .zen)
        XCTAssertNil(Identity.side(arguments: ["QA", "chrome-extension://unexpected/"]))
        XCTAssertNil(Identity.side(arguments: ["QA", "/elsewhere.json", Identity.zenID]))
        XCTAssertFalse(Identity.isBrowser(.zen, pid: getpid()))
        XCTAssertFalse(Identity.isBrowser(.chrome, pid: getpid()))
        let pipe = Pipe()
        let input = pipe.fileHandleForReading.fileDescriptor
        let output = pipe.fileHandleForWriting.fileDescriptor
        let data = Data("双栖📚".utf8)
        try Frame.write(data, to: output)
        XCTAssertEqual(try Frame.read(input), data)
        XCTAssertThrowsError(try Frame.write(data, to: output, limit: data.count - 1))
        try Frame.write(data, to: output)
        XCTAssertThrowsError(try Frame.read(input, limit: data.count - 1))
    }

    func testStoreExclusivityAndFirstInterruptedBackupSurvives() throws {
        let root = try folder()
        let store = try LibraryStore(directory: root)
        XCTAssertThrowsError(try LibraryStore(directory: root))
        var state = try store.load()
        try state.catalogue.save(parent: "@bar", title: "本地", url: "https://local.test")
        let input = Snapshots(chrome: Snapshot(items: []), zen: Snapshot(items: state.catalogue.items))
        state = try store.begin(input, state: state, side: .chrome)
        let first = try XCTUnwrap(state.backups.first)
        for _ in 0..<10 { state = try store.begin(input, state: state, side: .chrome) }
        XCTAssertEqual(try store.load(), state)
        XCTAssertEqual(state.interrupted, first.id)
        XCTAssertEqual(try store.readBackup(first), input)
        XCTAssertThrowsError(try store.removeHistory(from: state))
        state.interrupted = nil
        state = try store.removeHistory(from: state)
        XCTAssertTrue(state.backups.isEmpty)
        XCTAssertEqual(try store.load().catalogue.items.count, 1)
        XCTAssertThrowsError(try store.readBackup(first))
        try Data("broken".utf8).write(to: root.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try store.load())
    }
    @MainActor
    func testBrowserLibraryToSecondBrowserThenDeletion() async throws {
        let chrome = FakePeer(.chrome, [Mark(id: "a", parent: "@bar", title: "Catalog", url: "https://a.test/")])
        let zen = FakePeer(.zen, [Mark(id: "b", parent: "@other", title: "Zen", url: "https://b.test/")])
        var catalog = Catalogue()
        var baselines: [Side: BookmarkBaseline] = [:]
        var checkpoints = 0
        @MainActor func step(_ peer: FakePeer) async throws -> Int {
            let local = LibraryPeer(remote: peer.side, link: peer.link, catalogue: catalog)
            let pair = try local.pair(with: peer, boundTo: peer.link)
            let original = try await pair.read()
            let plan = try BookmarkMerger.plan(chrome: original.chrome, zen: original.zen, baseline: baselines[peer.side])
            let result = try await pair.execute(plan: plan, expected: original) { checkpoints += 1 }
            baselines[peer.side] = result.baseline
            try catalog.integrate(result.snapshots[peer.side.other], roots: peer.link.signature, target: peer.side.browser)
            return plan.operations.count
        }
        var count = try await step(chrome)
        XCTAssertEqual(count, 1)
        count = try await step(zen)
        XCTAssertEqual(count, 2)
        count = try await step(chrome)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(chrome.snapshot.items.count, 2)
        XCTAssertEqual(zen.snapshot.items.count, 2)
        let stable = try await step(zen)
        XCTAssertEqual(stable, 0)
        XCTAssertEqual(checkpoints, 3)
        zen.snapshot.items.removeAll { $0.id == "b" }
        _ = try await step(zen)
        _ = try await step(chrome)
        XCTAssertEqual(catalog.items.count, 1)
        XCTAssertEqual(chrome.snapshot.items.map(\.id), ["a"])
        XCTAssertEqual(catalog.trash.count, 1)
        try catalog.remove(Set(catalog.items.map(\.id)))
        _ = try await step(chrome)
        _ = try await step(zen)
        XCTAssertTrue(chrome.snapshot.items.isEmpty)
        XCTAssertTrue(zen.snapshot.items.isEmpty)
    }
    @MainActor
    func testBatchedParentMappingsAreReplaced() async throws {
        let a = FakePeer(.chrome, [Mark(id: "folder", parent: "@bar", title: "F")] + (0..<370).map {
            Mark(id: "c\($0)", parent: "folder", title: "Page \($0)", url: "https://test.local/\($0)")
        })
        let b = FakePeer(.zen, [])
        let pair = try Clients(chrome: a, zen: b, links: LinkPair(chrome: a.link, zen: b.link))
        let snapshots = try await pair.read()
        let plan = try BookmarkMerger.plan(chrome: snapshots.chrome, zen: snapshots.zen)
        let checked = try await pair.execute(plan: plan, expected: snapshots) {}
        XCTAssertEqual(b.writes, 3)
        XCTAssertEqual(checked.baseline.pairs.count, 371)
        XCTAssertTrue(b.snapshot.items.allSatisfy { !$0.id.hasPrefix("@") })
        XCTAssertTrue(b.snapshot.items.dropFirst().allSatisfy { $0.parent == b.snapshot.items.first?.id })
    }
    @MainActor
    func testStalePreviewNoBackupNoWriteAndFailedAckNotRetried() async throws {
        let a = FakePeer(.chrome, [Mark(id: "A", parent: "@other", title: "A")])
        let b = FakePeer(.zen, [])
        let pair = try Clients(chrome: a, zen: b, links: LinkPair(chrome: a.link, zen: b.link))
        let original = try await pair.read()
        let plan = try BookmarkMerger.plan(chrome: original.chrome, zen: original.zen)
        a.snapshot.items[0].title = "newer"
        do {
            _ = try await pair.execute(plan: plan, expected: original) { XCTFail() }
            XCTFail("stale acknowledged")
        } catch {}
        a.snapshot = original.chrome
        do {
            _ = try await pair.execute(plan: plan, expected: original) { throw Problem("disk full") }
            XCTFail("write despite backup failure")
        } catch {}
        XCTAssertEqual(b.writes, 0)
        b.failReply = true
        do { _ = try await pair.execute(plan: plan, expected: original) {}; XCTFail("missing ack") } catch {}
        XCTAssertEqual(b.writes, 1)
        let fresh = try await pair.read()
        XCTAssertTrue(try BookmarkMerger.plan(chrome: fresh.chrome, zen: fresh.zen).operations.isEmpty)
        let changed = FakePeer(.zen, [])
        changed.afterChange = true
        let changedPair = try Clients(chrome: a, zen: changed, links: LinkPair(chrome: a.link, zen: changed.link))
        do { _ = try await changedPair.execute(plan: plan, expected: original) {}; XCTFail("not verified") } catch {}
        XCTAssertEqual(changed.writes, 1)
    }
    func testHistoryCannotFollowLinksOrRecursivelyDeleteReplacedSnapshot() throws {
        let root = try folder()
        let store = try LibraryStore(directory: root)
        let input = Snapshots(chrome: Snapshot(items: []), zen: Snapshot(items: []))
        var state = try store.begin(input, state: LibraryState(), side: .chrome)
        state.interrupted = nil
        let ref = try XCTUnwrap(state.backups.first)
        let original = root.appendingPathComponent("before-\(ref.id.uuidString).json")
        let moved = root.appendingPathComponent("real.json")
        let fm = FileManager.default
        try fm.moveItem(at: original, to: moved)
        try fm.createSymbolicLink(at: original, withDestinationURL: moved)
        XCTAssertThrowsError(try store.readBackup(ref))
        XCTAssertThrowsError(try store.removeHistory(from: state))
        try fm.removeItem(at: original)
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        let sentinel = original.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: sentinel)
        XCTAssertThrowsError(try store.removeHistory(from: state))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertEqual(try JSONDecoder().decode(Snapshots.self, from: Data(contentsOf: moved)), input)
        let file = root.appendingPathComponent("state.json")
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing"))
        XCTAssertThrowsError(try store.load(), "A dangling link must not initialize an empty library")
    }

    @MainActor
    func testAuthorizationRevokedDuringRereadOrBatchStopsFurtherWrites() async throws {
        for step in [0, 1, 2] {
            let a = FakePeer(.chrome, (0..<365).map {
                Mark(id: "c\($0)", parent: "@bar", title: "Page \($0)", url: "https://example.test/\($0)")
            })
            let b = FakePeer(.zen, [])
            let pair = try Clients(chrome: a, zen: b, links: LinkPair(chrome: a.link, zen: b.link))
            let initial = try await pair.read()
            let plan = try BookmarkMerger.plan(chrome: initial.chrome, zen: initial.zen)
            var journal = 0
            do {
                _ = try await pair.execute(plan: plan, expected: initial, validate: {
                    if (step == 0 && b.reads == 2) || (step == 1 && b.writes == 1) ||
                        (step == 2 && b.reads == 3) { throw Problem("revoked") }
                }) { journal += 1 }
                XCTFail("Applied a batch under a revoked authorization")
            } catch { XCTAssertEqual(error.localizedDescription, "revoked") }
            XCTAssertEqual(journal, step == 0 ? 0 : 1)
            XCTAssertEqual(b.writes, step == 0 ? 0 : 1)
            XCTAssertEqual(b.snapshot.items.count, step == 0 ? 0 : 180)
        }
    }
    func testFilteredExportRetainsParentPathsWithoutHiddenSiblings() throws {
        let parent = Mark(id: "p", parent: "@bar", title: "Archive")
        let shared = Mark(id: "s", parent: "p", title: "Shared")
        let chrome = Mark(id: "c", parent: "s", title: "Chrome", url: "https://chrome.example.test")
        let zen = Mark(id: "z", parent: "s", title: "Zen", url: "https://zen.example.test")
        let index = BookIndex([parent, shared, chrome, zen])
        let filtered = try index.selection(["s", "c"], includeDescendants: false)
        XCTAssertEqual(filtered.items, [parent, shared, chrome])
        XCTAssertEqual(try index.selection(["s"], includeDescendants: false).items, [parent, shared])
        XCTAssertEqual(try index.selection(["s"]).items, [parent, shared, chrome, zen])
        XCTAssertEqual(try index.selection(nil, includeDescendants: false).items, index.order)
    }
    func testMoveAndDeleteWithHiddenContentBlockedBeforeWrites() throws {
        let folder = Mark(id: "c", parent: "@bar", title: "protected")
        let mirror = Mark(id: "z", parent: "@bar", title: "protected")
        let base = BookmarkBaseline(pairs: [.init(chrome: folder, zen: mirror)])
        let initial = Snapshot(items: [folder], excluded: ["hidden"], protectedFolders: ["c"])
        XCTAssertThrowsError(try BookmarkMerger.plan(chrome: initial, zen: Snapshot(items: []), baseline: base))
        var moved = mirror
        moved.parent = "@other"
        XCTAssertThrowsError(try BookmarkMerger.plan(chrome: initial, zen: Snapshot(items: [moved]), baseline: base))
    }
}
