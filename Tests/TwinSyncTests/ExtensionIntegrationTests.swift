import CryptoKit
import Darwin
import XCTest
import SyncCore
@testable import TwinSync

/// Run the app coordinator, on-disk installer and native framing together. No
/// browser, registered host, network, user bookmarks or password store is used.
final class ExtensionIntegrationTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let base: URL
        let defaults: UserDefaults
        let suite = "app.twinsync.tests.\(UUID().uuidString)"
        let model: AppModel
        let files: ExtensionFiles
        let resources: URL
        let support: URL
        var manager: BrowserExtensions { model.extensions }
        var library: URL { base.appendingPathComponent("library") }

        init() throws {
            // Keep sockaddr_un below the Darwin path limit on hosted runners.
            base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("twinsync-\(UUID().uuidString)", isDirectory: true)
            resources = base.appendingPathComponent("Resources")
            support = base.appendingPathComponent("Support")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            files = ExtensionFiles(resources: resources, support: support)
            let manager = BrowserExtensions(files: files, defaults: defaults)
            model = AppModel(directory: base.appendingPathComponent("library"), listen: false, extensions: manager)
            XCTAssertNil(model.fatal)
            try bundle("1.0.3")
        }

        func finish() {
            for session in model.sessions { session.close() }
            model.server = nil
            defaults.removePersistentDomain(forName: suite)
            XCTAssertNoThrow(try FileManager.default.removeItem(at: base))
        }

        func bundle(_ version: String, side: Side = .chrome) throws {
            typealias Catalog = [String: [String: [String: String]]]
            let directory = resources.appendingPathComponent("Extensions")
            let target = directory.appendingPathComponent(side.rawValue)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let index = directory.appendingPathComponent("versions.json")
            var catalog: Catalog = ["chrome": [:], "zen": [:]]
            if FileManager.default.fileExists(atPath: index.path) {
                catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: index))
            }
            let gecko = "\"browser_specific_settings\":{\"gecko\":{\"id\":\"twinsync@local.invalid\"}},\"background\":{\"scripts\":[\"background.js\"]}"
            let chrome = "\"key\":\"test\",\"background\":{\"service_worker\":\"background.js\"}"
            let manifest = "{\"manifest_version\":3,\"version\":\"\(version)\",\(side == .chrome ? chrome : gecko)}"
            var hashes = [String: String]()
            for name in ["manifest.json", "background.js", "bridge.js", "bookmarks.js", "fill.js", "popup.html",
                         "popup.css", "popup.js", "icon16.png", "icon32.png", "icon48.png", "icon128.png"] {
                let bytes = Data((name == "manifest.json" ? manifest : "sample \(version) \(name)").utf8)
                try bytes.write(to: target.appendingPathComponent(name))
                hashes[name] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            catalog[side.rawValue]?[version] = hashes
            try JSONEncoder().encode(catalog).write(to: index)
        }

        func register(_ sides: Set<Side>) {
            let previous = model.installed
            model.installed = sides
            manager.registrationChanged(from: previous, to: sides)
        }

        func wait(_ condition: () -> Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            while !condition() {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw Problem("等待测试状态超时。\(manager[.chrome].problem ?? "")")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func settle() async throws {
            manager.tick()
            try await wait { manager.working == nil && !model.busy }
        }

        func startServer() throws {
            let peer = try XCTUnwrap(Bundle.main.executableURL)
            model.server = try BridgeServer(directory: library, bridge: peer) { [weak model] in model?.accept($0) }
        }

        let profile = UUID().uuidString
        let bar = RootRef(id: "1", title: "Test", kind: .bar)

        func connect(_ version: String?, managed: Bool = true) async throws -> Int32 {
            let fd = try LocalSocket.connect(to: Identity.socket(at: library))
            do {
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                var hello: [String: Any] = ["type": "hello", "side": "chrome", "instance": profile,
                    "roots": [["id": bar.id, "title": bar.title, "kind": "bar", "syncing": false]]]
                if let version { hello["extensionVersion"] = version; hello["managed"] = managed }
                try Frame.write(Data("chrome".utf8), to: fd)
                try Frame.write(JSONSerialization.data(withJSONObject: hello), to: fd)
                try await wait { self.model.sessions.count == 1 }
                let first = try read(fd)
                XCTAssertEqual(first["type"] as? String, "status")
                return fd
            } catch { close(fd); throw error }
        }

        func read(_ fd: Int32) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Frame.read(fd)) as? [String: Any])
        }

        func pair() throws {
            let session = try XCTUnwrap(model.sessions.first)
            try model.bind(session, link: BrowserLink(instance: profile, bar: bar, other: nil))
        }
    }

    @MainActor func testRegistrationGatesAutomaticPreparationAndDoesNotBlockOtherActionsWhileChecking() async throws {
        let test = try Fixture()
        defer { test.finish() }
        let manager = test.manager
        try test.bundle("2.0.4", side: .zen)
        XCTAssertTrue(manager[.chrome].automatic)
        XCTAssertTrue(manager[.zen].automatic)
        manager.request([.chrome, .zen])
        try await test.settle()
        try await test.wait { manager[.zen].lastCheck != nil }
        XCTAssertNil(try test.files.inspect(.chrome).current)
        XCTAssertNil(try test.files.inspect(.zen).current)
        test.register([.chrome])
        try await test.settle()
        XCTAssertEqual(manager[.chrome].inventory?.current, "1.0.3")
        XCTAssertNil(try test.files.inspect(.zen).current)
        manager.perform(.automatic, side: .chrome)
        XCTAssertFalse(test.model.busy)
        test.model.busy = true
        try await test.wait { manager.working == nil }
        XCTAssertTrue(test.model.busy, "The background check must not release another action's busy flag.")
        test.model.busy = false
        test.register([.chrome, .zen])
        try await test.settle()
        try await test.wait { manager[.zen].inventory?.current == "2.0.4" }
        XCTAssertEqual(manager[.zen].inventory?.current, "2.0.4")
        XCTAssertEqual(manager[.zen].inventory?.target.lastPathComponent, "manifest.json")
        XCTAssertEqual(manager[.chrome].inventory?.target.lastPathComponent, "chrome")
    }

    @MainActor func testRollbackPersistsPauseAndLocatePreservesRestoredVersion() async throws {
        let test = try Fixture()
        defer { test.finish() }
        let manager = test.manager
        test.register([.chrome])
        try await test.settle()
        let path = try XCTUnwrap(manager[.chrome].inventory?.target)
        try test.bundle("1.0.4")
        manager.request([.chrome])
        try await test.settle()
        XCTAssertEqual(manager[.chrome].inventory?.backups, ["1.0.3"])
        manager.confirmRollback(.chrome, to: "1.0.3")
        let confirmation = try XCTUnwrap(test.model.confirmation)
        XCTAssertTrue(manager[.chrome].automatic)
        test.model.confirmation = nil
        confirmation.perform()
        try await test.wait { manager[.chrome].inventory?.current == "1.0.3" && !test.model.busy }
        XCTAssertFalse(manager[.chrome].automatic)
        XCTAssertEqual(manager[.chrome].inventory?.backups, ["1.0.4"])
        let restored = BrowserExtensions(files: test.files, defaults: test.defaults)
        XCTAssertFalse(restored[.chrome].automatic)
        XCTAssertTrue(restored[.zen].automatic)
        var located: URL?
        manager.perform(.locate, side: .chrome) { located = $0 }
        try await test.settle()
        XCTAssertEqual(located, path)
        manager.request([.chrome])
        try await test.settle()
        XCTAssertEqual(try test.files.inspect(.chrome).current, "1.0.3")
        manager.setAutomatic(true, for: .chrome)
        try await test.settle()
        XCTAssertEqual(try test.files.inspect(.chrome).current, "1.0.4")
    }

    @MainActor func testNativeReloadRequiresPairedFreshConnectionWithExpectedVersion() async throws {
        let test = try Fixture()
        defer { test.finish() }
        let manager = test.manager
        test.register([.chrome])
        try await test.settle()
        try test.startServer()
        let first = try await test.connect("1.0.3")
        defer { close(first) }
        try test.pair()
        try await test.settle()
        XCTAssertEqual(try test.read(first)["paired"] as? Bool, true)
        XCTAssertFalse(manager.waiting)
        let before = try XCTUnwrap(test.model.pairedSession(.chrome))
        try test.bundle("1.0.4")
        manager.request([.chrome])
        try await test.settle()
        let request = try XCTUnwrap(manager[.chrome].reload.waiting)
        let command = try test.read(first)
        XCTAssertEqual(command["type"] as? String, "reloadExtension")
        XCTAssertEqual(command["request"] as? String, request.id)
        XCTAssertEqual(command["fromVersion"] as? String, "1.0.3")
        XCTAssertEqual(command["targetVersion"] as? String, "1.0.4")
        let result: [String: Any] = ["type": "reloadResult", "request": request.id, "ok": true]
        try Frame.write(JSONSerialization.data(withJSONObject: result), to: first)
        shutdown(first, SHUT_RDWR)
        try await test.wait { test.model.sessions.isEmpty }
        XCTAssertTrue(manager.waiting)
        let second = try await test.connect("1.0.4")
        defer { close(second) }
        try await test.settle()
        XCTAssertFalse(manager.waiting)
        XCTAssertNil(manager[.chrome].reload.failure)
        XCTAssertNotEqual(test.model.pairedSession(.chrome)?.id, before.id)
        XCTAssertEqual(test.model.pairedSession(.chrome)?.build.version, "1.0.4")
        XCTAssertEqual(test.model.toast, "Chrome 已确认加载扩展 1.0.4。")
    }

    @MainActor func testLegacyPeerStaysPairedAndNeverReceivesReload() async throws {
        let test = try Fixture()
        defer { test.finish() }
        test.register([.chrome])
        try await test.settle()
        try test.startServer()
        let fd = try await test.connect(nil)
        defer { close(fd) }
        try test.pair()
        try await test.settle()
        let original = try XCTUnwrap(test.model.pairedSession(.chrome))
        XCTAssertNil(original.build.version)
        XCTAssertFalse(original.canReload)
        XCTAssertEqual(try test.read(fd)["paired"] as? Bool, true)
        try test.bundle("1.0.4")
        test.manager.request([.chrome])
        try await test.settle()
        XCTAssertTrue(original === test.model.pairedSession(.chrome))
        XCTAssertTrue(original.paired)
        XCTAssertEqual(test.manager[.chrome].inventory?.current, "1.0.4")
        XCTAssertEqual(test.manager[.chrome].inventory?.backups, ["1.0.3"])
        XCTAssertFalse(test.manager.waiting)
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
        let reason = errno
        XCTAssertEqual(count, -1)
        XCTAssertEqual(reason, EAGAIN)
    }

    @MainActor func testBusyWorkDefersUpdateAndRefusalNeedsManualRetry() async throws {
        let test = try Fixture()
        defer { test.finish() }
        let manager = test.manager
        test.register([.chrome])
        try await test.settle()
        try test.startServer()
        let fd = try await test.connect("1.0.3")
        defer { close(fd) }
        try test.pair()
        try await test.settle()
        XCTAssertEqual(try test.read(fd)["paired"] as? Bool, true)
        try test.bundle("1.0.4")
        test.model.panel = .guide
        manager.request([.chrome])
        manager.tick()
        XCTAssertNil(manager.working)
        XCTAssertEqual(try test.files.inspect(.chrome).current, "1.0.3")
        test.model.panel = nil
        try await test.settle()
        let request = try XCTUnwrap(manager[.chrome].reload.waiting)
        XCTAssertEqual(try test.read(fd)["request"] as? String, request.id)
        let refusal: [String: Any] = ["type": "reloadResult", "request": request.id, "ok": false]
        try Frame.write(JSONSerialization.data(withJSONObject: refusal), to: fd)
        try await test.wait { manager[.chrome].reload.failure == .refused }
        manager.request([.chrome])
        try await test.settle()
        XCTAssertFalse(manager.waiting)
        manager.perform(.reload, side: .chrome)
        try await test.settle()
        let retry = try XCTUnwrap(manager[.chrome].reload.waiting)
        XCTAssertNotEqual(retry.id, request.id)
        XCTAssertEqual(try test.read(fd)["request"] as? String, retry.id)
        try test.model.unpair(.chrome)
        XCTAssertFalse(manager.waiting)
        XCTAssertNil(test.model.state.links[.chrome])
    }

    @MainActor func testInvalidatedRollbackCannotOverwriteNewerFiles() async throws {
        let test = try Fixture()
        defer { test.finish() }
        let manager = test.manager
        test.register([.chrome])
        try await test.settle()
        try test.bundle("1.0.4")
        manager.request([.chrome])
        try await test.settle()
        manager.confirmRollback(.chrome, to: "1.0.3")
        let confirmation = try XCTUnwrap(test.model.confirmation)
        try test.bundle("1.0.5")
        _ = try test.files.install(.chrome)
        test.model.confirmation = nil
        confirmation.perform()
        try await test.wait { manager[.chrome].problem != nil && !test.model.busy }
        XCTAssertFalse(manager[.chrome].automatic)
        XCTAssertEqual(manager[.chrome].inventory?.current, "1.0.5")
        XCTAssertEqual(try test.files.inspect(.chrome).current, "1.0.5")
        XCTAssertNotNil(test.model.error)
    }
}
