import Foundation
import CryptoKit
import XCTest
@testable import SyncCore

final class ExtensionFilesTests: XCTestCase {
    private let files = FileManager.default
    private let shared = [
        "background.js", "bridge.js", "bookmarks.js", "fill.js", "popup.html", "popup.css", "popup.js",
        "icon16.png", "icon32.png", "icon48.png", "icon128.png"
    ]
    private let extensions = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Extensions", isDirectory: true)

    private struct Fixture {
        let root: URL
        let side: Side
        let version: String
        var resources: URL { root.appendingPathComponent("测试应用.app/Contents/Resources") }
        var support: URL { root.appendingPathComponent("应用支持 Application Support") }
        var source: URL { resources.appendingPathComponent("Extensions/\(side.rawValue)") }
        var catalog: URL { resources.appendingPathComponent("Extensions/versions.json") }
        var copies: URL { support.appendingPathComponent("TwinSync Extensions") }
        var release: URL { copies.appendingPathComponent("current") }
        var directory: URL { release.appendingPathComponent(side.rawValue) }
        var backups: URL { copies.appendingPathComponent("backups") }
        var manager: ExtensionFiles { ExtensionFiles(resources: resources, support: support) }
        var target: URL { side == .chrome ? directory : directory.appendingPathComponent("manifest.json") }
        func prepare() throws -> URL { try manager.install(side).target }
        func backup(_ version: String) -> URL { backups.appendingPathComponent("\(version)/\(side.rawValue)") }
        func legacy(_ version: String) -> URL { copies.appendingPathComponent("\(version)/\(side.rawValue)") }
    }

    private func makeDirectory(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private typealias Catalog = [String: [String: [String: String]]]

    private func contents(_ directory: URL) throws -> [String: Data] {
        var result = [String: Data]()
        for name in try files.contentsOfDirectory(atPath: directory.path) {
            result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
        }
        return result
    }

    private func catalog(_ sample: Fixture) throws -> Catalog {
        try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: sample.catalog))
    }

    private func record(_ sample: Fixture, version: String, at folder: URL, side: Side) throws {
        var index = try catalog(sample)
        index[side.rawValue, default: [:]][version] = try contents(folder).mapValues { data in
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        try JSONEncoder().encode(index).write(to: sample.catalog)
    }

    private func bundle(_ sample: Fixture, _ version: String) throws {
        let file = sample.source.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        manifest["version"] = version
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: file)
        try Data("// Synthetic release \(version)".utf8).write(to: sample.source.appendingPathComponent("bridge.js"))
        try record(sample, version: version, at: sample.source, side: sample.side)
    }

    private func fixture(_ side: Side) throws -> Fixture {
        let root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("TwinSync 扩展 \(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let manifest = try Data(contentsOf: extensions.appendingPathComponent("\(side.rawValue)/manifest.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
        let version = try XCTUnwrap(json["version"] as? String)
        let sample = Fixture(root: root, side: side, version: version)
        try makeDirectory(sample.resources.appendingPathComponent("Extensions"))
        try JSONEncoder().encode(Catalog()).write(to: sample.catalog)
        for browser in Side.allCases {
            let source = sample.resources.appendingPathComponent("Extensions/\(browser.rawValue)")
            try makeDirectory(source)
            for name in shared + ["manifest.json"] {
                let folder = name == "manifest.json" ? browser.rawValue : "shared"
                let data = try Data(contentsOf: extensions.appendingPathComponent("\(folder)/\(name)"))
                try data.write(to: source.appendingPathComponent(name))
            }
            let browserManifest = try Data(contentsOf: source.appendingPathComponent("manifest.json"))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: browserManifest) as? [String: Any])
            try record(sample, version: XCTUnwrap(object["version"] as? String), at: source, side: browser)
        }
        return sample
    }

    func testOnlyRequestedBrowserIsPreparedAndMatchesPackagedResources() throws {
        for side in Side.allCases {
            let sample = try fixture(side)
            // The actual release catalog must authorize the same files used by Extensions/build.sh.
            try Data(contentsOf: extensions.appendingPathComponent("versions.json")).write(to: sample.catalog)
            XCTAssertEqual(try sample.prepare().path, sample.target.path)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: sample.release.path), [side.rawValue])
            let names = try files.contentsOfDirectory(atPath: sample.directory.path)
            XCTAssertEqual(Set(names), Set(shared + ["manifest.json", "twinsync-managed.json"]))
            XCTAssertEqual(try Data(contentsOf: sample.directory.appendingPathComponent("twinsync-managed.json")),
                           Data(#"{"managed":true}"#.utf8))
            for name in shared + ["manifest.json"] {
                let actual = sample.directory.appendingPathComponent(name)
                let folder = name == "manifest.json" ? side.rawValue : "shared"
                let original = extensions.appendingPathComponent("\(folder)/\(name)")
                XCTAssertEqual(try files.attributesOfItem(atPath: actual.path)[.type] as? FileAttributeType, .typeRegular)
                XCTAssertEqual(try Data(contentsOf: actual), try Data(contentsOf: original), name)
            }
            let other = try sample.manager.install(side.other).target
            XCTAssertTrue(files.fileExists(atPath: other.path))
            XCTAssertEqual(try sample.prepare().path, sample.target.path)
        }
    }

    func testPreviousVersionAndFinderMetadataSurviveReuse() throws {
        let sample = try fixture(.chrome)
        let older = sample.copies.appendingPathComponent("0.0.1/chrome")
        try makeDirectory(older)
        let sentinel = older.appendingPathComponent("old.txt")
        let bytes = Data("keep this version".utf8)
        try bytes.write(to: sentinel)
        XCTAssertEqual(try sample.prepare().path, sample.target.path)
        let finder = sample.directory.appendingPathComponent(".DS_Store")
        try bytes.write(to: finder)
        XCTAssertEqual(try sample.prepare().path, sample.target.path)
        XCTAssertEqual(try Data(contentsOf: finder), bytes)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    }

    func testUnavailableOrIncompleteResourcesAreNotPublished() throws {
        let sample = try fixture(.chrome)
        XCTAssertThrowsError(try ExtensionFiles(resources: nil, support: sample.support).install(.chrome))
        let absent = sample.root.appendingPathComponent("absent")
        XCTAssertThrowsError(try ExtensionFiles(resources: absent, support: sample.support).install(.chrome))
        try files.removeItem(at: sample.source.appendingPathComponent("background.js"))
        XCTAssertThrowsError(try sample.prepare())
        XCTAssertFalse(files.fileExists(atPath: sample.directory.path))
    }

    func testZenInstallerIsBoundToAppResourcesAndIndependentOfUnpackedCopies() throws {
        let sample = try fixture(.zen)
        let file = sample.resources.appendingPathComponent("TwinSync-Zen.xpi")
        let data = Data([0x50, 0x4b, 0x03, 0x04] + Array(repeating: 0, count: 48))
        XCTAssertNil(try sample.manager.zenInstaller())
        try data.write(to: file)
        let package = try XCTUnwrap(sample.manager.zenInstaller())
        XCTAssertEqual(package.url, file)
        XCTAssertEqual(package.version, sample.version)
        XCTAssertFalse(files.fileExists(atPath: sample.support.path))
        try makeDirectory(sample.directory)
        try Data("unrelated".utf8).write(to: sample.directory.appendingPathComponent("unexpected"))
        XCTAssertThrowsError(try sample.manager.inspect(.zen))
        XCTAssertEqual(try sample.manager.zenInstaller(), package)
        try (data + Data([1])).write(to: file)
        XCTAssertNotEqual(try sample.manager.zenInstaller(), package)
        try Data("damaged".utf8).write(to: file)
        XCTAssertThrowsError(try sample.manager.zenInstaller())
        try files.removeItem(at: file)
        let other = sample.root.appendingPathComponent("other.xpi")
        try data.write(to: other)
        try files.createSymbolicLink(at: file, withDestinationURL: other)
        XCTAssertThrowsError(try sample.manager.zenInstaller())
        XCTAssertEqual(try Data(contentsOf: other), data)
        try files.removeItem(at: file)
        try data.write(to: file)
        try files.removeItem(at: sample.catalog)
        XCTAssertThrowsError(try sample.manager.zenInstaller())
    }

    func testInvalidManifestCannotChangeTheDestinationOrSwitchBrowsers() throws {
        for side in Side.allCases {
            let sample = try fixture(side)
            let manifest = sample.source.appendingPathComponent("manifest.json")
            let original = try Data(contentsOf: manifest)
            var wrongVersion = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            wrongVersion["version"] = "../../旁路"
            let other = try Data(contentsOf: sample.resources.appendingPathComponent("Extensions/\(side.other.rawValue)/manifest.json"))
            for content in [Data("{".utf8), try JSONSerialization.data(withJSONObject: wrongVersion), other] {
                try content.write(to: manifest)
                XCTAssertThrowsError(try sample.prepare())
                XCTAssertFalse(files.fileExists(atPath: sample.directory.path))
                XCTAssertFalse(files.fileExists(atPath: sample.root.appendingPathComponent("旁路").path))
            }
            try files.removeItem(at: manifest)
            XCTAssertThrowsError(try sample.prepare())
        }
    }

    func testPreservesAlteredAndUnexpectedFilesInsteadOfOverwriting() throws {
        for name in ["bridge.js", "extra.js"] {
            let sample = try fixture(.zen)
            _ = try sample.prepare()
            let changed = sample.directory.appendingPathComponent(name)
            let bytes = Data("modified locally".utf8)
            try bytes.write(to: changed)
            XCTAssertThrowsError(try sample.prepare())
            XCTAssertEqual(try Data(contentsOf: changed), bytes)
        }
    }

    func testRevalidatesResourcesBeforeReusingAnExistingCopy() throws {
        let sample = try fixture(.chrome)
        let copy = try sample.prepare().appendingPathComponent("popup.js")
        let before = try Data(contentsOf: copy)
        try Data("unexpected".utf8).write(to: sample.source.appendingPathComponent("extra.js"))
        XCTAssertThrowsError(try sample.prepare())
        XCTAssertEqual(try Data(contentsOf: copy), before)
    }

    func testDoesNotFollowDirectoryLinksAtAnyDestinationLevel() throws {
        let levels: [KeyPath<Fixture, URL>] = [\.copies, \.release, \.directory]
        for level in levels {
            let sample = try fixture(.chrome)
            let link = sample[keyPath: level]
            // The stand-in for a location outside the destination also stays inside this test's root.
            let outside = sample.root.appendingPathComponent("不要写入")
            try makeDirectory(outside)
            try makeDirectory(link.deletingLastPathComponent())
            try files.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try sample.prepare())
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), outside.path)
            XCTAssertTrue(try files.contentsOfDirectory(atPath: outside.path).isEmpty)
        }
    }

    func testRejectsSourceAndDestinationFileLinksEvenWithIdenticalBytes() throws {
        for isSource in [true, false] {
            let sample = try fixture(.zen)
            if !isSource { _ = try sample.prepare() }
            let link = (isSource ? sample.source : sample.directory).appendingPathComponent("manifest.json")
            let outside = sample.root.appendingPathComponent("保留原件.json")
            let original = try Data(contentsOf: link)
            try files.moveItem(at: link, to: outside)
            try files.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try sample.prepare())
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), outside.path)
            XCTAssertEqual(try Data(contentsOf: outside), original)
            if isSource { XCTAssertFalse(files.fileExists(atPath: sample.directory.path)) }
        }
    }

    func testInspectionAndMissingCurrentNeverCreateDirectories() throws {
        for side in Side.allCases {
            let sample = try fixture(side)
            let initial = try sample.manager.inspect(side)
            XCTAssertEqual(initial.bundled, sample.version)
            XCTAssertNil(initial.current)
            XCTAssertFalse(initial.updateAvailable)
            XCTAssertFalse(initial.currentBackedUp)
            XCTAssertTrue(initial.backups.isEmpty)
            XCTAssertEqual(initial.target.path, sample.target.path)
            XCTAssertThrowsError(try sample.manager.backup(side, expecting: initial))
            XCTAssertThrowsError(try sample.manager.rollback(side, to: sample.version, expecting: initial))
            XCTAssertFalse(files.fileExists(atPath: sample.support.path))
            let installed = try sample.manager.install(side, expecting: initial)
            XCTAssertEqual(installed.current, sample.version)
            XCTAssertFalse(installed.currentBackedUp)
            XCTAssertEqual(try sample.manager.inspect(side), installed)
            XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
        }
    }

    func testManualBackupIsVerifiedAndReusedAndDoesNotTouchTheLiveCopy() throws {
        let sample = try fixture(.zen)
        let manager = sample.manager
        let active = try manager.install(.zen)
        let finder = sample.directory.appendingPathComponent(".DS_Store")
        try Data("Finder".utf8).write(to: finder)
        let live = try contents(sample.directory)
        let backedUp = try manager.backup(.zen, expecting: active)
        XCTAssertTrue(backedUp.currentBackedUp)
        XCTAssertTrue(backedUp.backups.isEmpty)
        let copy = sample.backup(sample.version)
        XCTAssertEqual(try contents(copy), try contents(sample.source))
        let before = try files.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(before)
        XCTAssertEqual(try manager.backup(.zen, expecting: backedUp), backedUp)
        XCTAssertEqual(try files.attributesOfItem(atPath: copy.path)[.systemFileNumber] as? NSNumber, before)
        XCTAssertEqual(try contents(sample.directory), live)
        XCTAssertThrowsError(try manager.backup(.zen, expecting: active))
        XCTAssertThrowsError(try manager.rollback(.zen, to: sample.version))
        XCTAssertThrowsError(try manager.rollback(.zen, to: "../current"))
        XCTAssertEqual(try contents(sample.directory), live)
    }

    func testNumericUpgradeRollbackAndRestoringLaterBackupAllReuseOnePath() throws {
        for side in Side.allCases {
            let sample = try fixture(side)
            let manager = sample.manager
            try bundle(sample, "1.9.9")
            let first = try manager.install(side)
            let old = try contents(sample.source)
            let finder = sample.directory.appendingPathComponent(".DS_Store")
            try Data("finder".utf8).write(to: finder)
            try bundle(sample, "1.10.0")
            let update = try manager.inspect(side)
            XCTAssertTrue(update.updateAvailable)
            XCTAssertThrowsError(try manager.install(side, expecting: first))
            XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
            let next = try manager.install(side, expecting: update)
            XCTAssertEqual(next.current, "1.10.0")
            XCTAssertEqual(next.target, first.target)
            XCTAssertFalse(next.currentBackedUp)
            XCTAssertFalse(next.updateAvailable)
            XCTAssertEqual(next.backups, ["1.9.9"])
            XCTAssertEqual(try contents(sample.backup("1.9.9")), old)
            XCTAssertEqual(try Data(contentsOf: finder), Data("finder".utf8))
            XCTAssertEqual(try manager.install(side, expecting: next), next)
            let rolled = try manager.rollback(side, to: "1.9.9", expecting: next)
            XCTAssertTrue(rolled.updateAvailable)
            XCTAssertTrue(rolled.currentBackedUp)
            XCTAssertEqual(rolled.current, "1.9.9")
            XCTAssertEqual(rolled.backups, ["1.10.0"])
            XCTAssertEqual(rolled.target, first.target)
            XCTAssertEqual(try contents(sample.backup("1.10.0")), try contents(sample.source))
            XCTAssertThrowsError(try manager.rollback(side, to: "1.10.0", expecting: next))
            let restored = try manager.rollback(side, to: "1.10.0", expecting: rolled)
            XCTAssertEqual(restored.current, next.current)
            XCTAssertEqual(restored.target, first.target)
            XCTAssertTrue(restored.currentBackedUp)
            try bundle(sample, "2.0.0")
            let third = try manager.install(side)
            XCTAssertEqual(third.backups, ["1.10.0", "1.9.9"])
            XCTAssertEqual(try files.contentsOfDirectory(atPath: sample.release.path), [side.rawValue])
        }
    }

    func testLegacyMigrationOnlyCopiesVerifiedOriginalsAndNeverMovesOlderFolders() throws {
        let sample = try fixture(.chrome)
        for version in ["1.0.1", "1.0.2"] {
            try bundle(sample, version)
            let legacy = sample.legacy(version)
            try makeDirectory(legacy.deletingLastPathComponent())
            try files.copyItem(at: sample.source, to: legacy)
        }
        try bundle(sample, "1.0.3")
        let original = try contents(sample.legacy("1.0.1"))
        let damaged = sample.legacy("1.0.2").appendingPathComponent("background.js")
        try Data("changed".utf8).write(to: damaged)
        let altered = try contents(sample.legacy("1.0.2"))
        let before = try sample.manager.inspect(.chrome)
        XCTAssertTrue(before.backups.isEmpty)
        XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
        let installed = try sample.manager.install(.chrome, expecting: before)
        XCTAssertEqual(installed.backups, ["1.0.1"])
        XCTAssertEqual(try contents(sample.backup("1.0.1")), original)
        XCTAssertFalse(files.fileExists(atPath: sample.backup("1.0.2").path))
        XCTAssertEqual(try contents(sample.legacy("1.0.1")), original)
        XCTAssertEqual(try contents(sample.legacy("1.0.2")), altered)
        XCTAssertThrowsError(try sample.manager.rollback(.chrome, to: "1.0.2"))
        let restored = try sample.manager.rollback(.chrome, to: "1.0.1")
        XCTAssertEqual(restored.current, "1.0.1")
        XCTAssertEqual(restored.backups, ["1.0.3"])
    }

    func testInvalidLegacyFilesAndLinksCannotBecomeTrustedBackups() throws {
        for link in [false, true] {
            let sample = try fixture(.zen)
            let legacy = sample.legacy("1.0.2")
            try makeDirectory(legacy.deletingLastPathComponent())
            try bundle(sample, "1.0.2")
            if link {
                let external = sample.root.appendingPathComponent("outside")
                try files.copyItem(at: sample.source, to: external)
                try files.createSymbolicLink(at: legacy, withDestinationURL: external)
            } else {
                try files.copyItem(at: sample.source, to: legacy)
                try Data("extra".utf8).write(to: legacy.appendingPathComponent("extra.js"))
            }
            try bundle(sample, "1.0.3")
            let active = try sample.manager.install(.zen)
            XCTAssertEqual(active.current, "1.0.3")
            XCTAssertTrue(active.backups.isEmpty)
            XCTAssertTrue(files.fileExists(atPath: legacy.path))
            XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
        }
    }

    func testNeverDowngradesOrReplacesCodeUnderTheSameVersion() throws {
        let sample = try fixture(.chrome)
        try bundle(sample, "1.10.0")
        _ = try sample.prepare()
        let before = try contents(sample.directory)
        try bundle(sample, "1.9.0")
        XCTAssertFalse(try sample.manager.inspect(.chrome).updateAvailable)
        XCTAssertThrowsError(try sample.prepare())
        try bundle(sample, "1.10.0")
        try Data("different".utf8).write(to: sample.source.appendingPathComponent("popup.js"))
        try record(sample, version: "1.10.0", at: sample.source, side: .chrome)
        XCTAssertThrowsError(try sample.prepare())
        XCTAssertThrowsError(try sample.manager.backup(.chrome))
        XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
        XCTAssertEqual(try contents(sample.directory), before)
    }

    func testDamagedBackupBlocksOneBrowserOnlyAndLeavesBothCurrentCopiesAlone() throws {
        let sample = try fixture(.chrome)
        let manager = sample.manager
        let chrome = try manager.install(.chrome)
        let zen = try manager.install(.zen)
        _ = try manager.backup(.chrome, expecting: chrome)
        let zenBackup = try manager.backup(.zen, expecting: zen)
        let damaged = sample.backup(sample.version).appendingPathComponent("fill.js")
        let altered = Data("altered".utf8)
        try altered.write(to: damaged)
        let old = try contents(sample.directory)
        XCTAssertThrowsError(try manager.inspect(.chrome))
        XCTAssertThrowsError(try manager.backup(.chrome))
        try bundle(sample, "8.0.0")
        XCTAssertThrowsError(try manager.install(.chrome))
        XCTAssertEqual(try manager.inspect(.zen), zenBackup)
        XCTAssertEqual(try manager.backup(.zen), zenBackup)
        XCTAssertEqual(try manager.install(.zen), zenBackup)
        XCTAssertEqual(try contents(sample.directory), old)
        XCTAssertEqual(try Data(contentsOf: damaged), altered)
    }

    func testChangedOrMovedBackupsCannotBeRestored() throws {
        for reason in ["extra", "removed", "wrong version", "hard link"] {
            let sample = try fixture(.zen)
            let manager = sample.manager
            try bundle(sample, "1.0.2")
            _ = try manager.install(.zen)
            try bundle(sample, "1.0.3")
            let inventory = try manager.install(.zen)
            let active = try contents(sample.directory)
            let copy = sample.backup("1.0.2")
            switch reason {
            case "extra": try Data("extra".utf8).write(to: copy.appendingPathComponent("helper.js"))
            case "removed": try files.removeItem(at: copy)
            case "wrong version":
                try makeDirectory(sample.backup("1.0.3").deletingLastPathComponent())
                try files.moveItem(at: copy, to: sample.backup("1.0.3"))
            default:
                try files.linkItem(at: copy.appendingPathComponent("manifest.json"),
                                   to: sample.root.appendingPathComponent("manifest-link"))
            }
            XCTAssertThrowsError(try manager.rollback(.zen, to: "1.0.2", expecting: inventory), reason)
            XCTAssertEqual(try contents(sample.directory), active)
        }
    }

    func testCorruptMarkerAndAddedFilesCannotBeBackedUpOrReplaced() throws {
        for name in ["twinsync-managed.json", "extra.js", "bridge.js"] {
            let sample = try fixture(.chrome)
            let manager = sample.manager
            _ = try manager.install(.chrome)
            try Data(#"{"managed":true} "#.utf8).write(to: sample.directory.appendingPathComponent(name))
            let old = try contents(sample.directory)
            try bundle(sample, "3.0.0")
            XCTAssertThrowsError(try manager.inspect(.chrome))
            XCTAssertThrowsError(try manager.install(.chrome))
            XCTAssertThrowsError(try manager.backup(.chrome))
            XCTAssertEqual(try contents(sample.directory), old)
            XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
        }
    }

    func testVersionGrammarAndCatalogScopeAreStrict() throws {
        let sample = try fixture(.chrome)
        let original = try catalog(sample)
        let record = try XCTUnwrap(original["chrome"]?[sample.version])
        for version in ["0.0.0", "01.0.0", "1.02.0", "1.0.03", "1.0", "1.0.0.1", "1.0.65536",
                        "65536.0.0", "1.-1.3", "1.0.0\n", "1.0.1/replaced", "10.2.٣", "+1.2.3"] {
            var broken = original
            broken["chrome"]?[version] = record
            try JSONEncoder().encode(broken).write(to: sample.catalog)
            XCTAssertThrowsError(try sample.prepare(), version)
        }
        for hash in ["", String(repeating: "F", count: 64), String(repeating: "f", count: 63),
                     String(repeating: "g", count: 64), String(repeating: "0", count: 64)] {
            var broken = original
            broken["chrome"]?[sample.version]?["background.js"] = hash
            try JSONEncoder().encode(broken).write(to: sample.catalog)
            XCTAssertThrowsError(try sample.prepare(), hash)
            XCTAssertNil(try sample.manager.inspect(.zen).current)
        }
        for key in ["background.js", "extra.js"] {
            var broken = original
            broken["chrome"]?[sample.version]?[key] = key == "extra.js" ? record["bridge.js"] : nil
            try JSONEncoder().encode(broken).write(to: sample.catalog)
            XCTAssertThrowsError(try sample.prepare())
        }
        XCTAssertFalse(files.fileExists(atPath: sample.support.path))
        try JSONEncoder().encode(original).write(to: sample.catalog)
        try bundle(sample, "65535.65535.65535")
        XCTAssertEqual(try sample.manager.install(.chrome).current, "65535.65535.65535")
    }

    func testCatalogSourceAndBackupLinksNeverAuthorizeAnExternalCopy() throws {
        for path in ["resources", "catalog", "backup root", "backup version", "backup side", "backup member"] {
            let sample = try fixture(.chrome)
            let manager = sample.manager
            _ = try manager.install(.chrome)
            _ = try manager.backup(.chrome)
            let current = try contents(sample.directory)
            let link: URL
            switch path {
            case "resources": link = sample.resources
            case "catalog": link = sample.catalog
            case "backup root": link = sample.backups
            case "backup version": link = sample.backup(sample.version).deletingLastPathComponent()
            case "backup side": link = sample.backup(sample.version)
            default: link = sample.backup(sample.version).appendingPathComponent("icon48.png")
            }
            let outside = sample.root.appendingPathComponent("external")
            try files.moveItem(at: link, to: outside)
            try files.createSymbolicLink(at: link, withDestinationURL: outside)
            XCTAssertThrowsError(try manager.inspect(.chrome), path)
            XCTAssertThrowsError(try manager.install(.chrome), path)
            XCTAssertThrowsError(try manager.backup(.chrome), path)
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), outside.path)
            XCTAssertEqual(try contents(sample.directory), current)
        }
    }

    func testLateFailureAndLiveChangesPreserveCurrentAndCleanOnlyOwnedStaging() throws {
        for scenario in ["throw", "live change", "live replacement", "staging replacement"] {
            let sample = try fixture(.zen)
            _ = try sample.prepare()
            let parent = try XCTUnwrap(ExtensionDirectory.open(sample.release, support: sample.support))
            let live = try XCTUnwrap(ExtensionDirectory.open(sample.directory, support: sample.support))
            var expected = try contents(sample.directory)
            let old = try live.image(names: Set(expected.keys))
            var next = expected
            next["background.js"] = Data("synthetic next version".utf8)
            let file = sample.directory.appendingPathComponent("background.js")
            let foreign = Data("independent change".utf8)
            var injected = false
            XCTAssertThrowsError(try parent.publish(next, as: .zen, replacing: old) {
                injected = true
                switch scenario {
                case "throw":
                    throw Problem("synthetic failure")
                case "live change":
                    try foreign.write(to: file)
                    expected["background.js"] = foreign
                case "live replacement":
                    try files.moveItem(at: sample.directory, to: sample.root.appendingPathComponent("retained"))
                    try makeDirectory(sample.directory)
                    try foreign.write(to: file)
                    expected = ["background.js": foreign]
                default:
                    let hidden = try XCTUnwrap(parent.names().first { $0.hasPrefix(".TwinSync-") })
                    let staged = sample.release.appendingPathComponent(hidden).appendingPathComponent("background.js")
                    try foreign.write(to: staged, options: .atomic)
                }
            }, scenario)
            XCTAssertTrue(injected)
            XCTAssertEqual(try contents(sample.directory), expected)
            let hidden = try parent.names().filter { $0.hasPrefix(".TwinSync-") }
            if scenario == "staging replacement" {
                let preserved = sample.release.appendingPathComponent(try XCTUnwrap(hidden.first))
                XCTAssertEqual(try contents(preserved), ["background.js": foreign])
            } else {
                XCTAssertTrue(hidden.isEmpty)
            }
        }
    }

    func testExclusiveCreationLosesToAnExistingDestinationWithoutOverwritingIt() throws {
        let sample = try fixture(.chrome)
        try makeDirectory(sample.release)
        let parent = try XCTUnwrap(ExtensionDirectory.open(sample.release, support: sample.support))
        let foreign = Data("independent change".utf8)
        XCTAssertThrowsError(try parent.publish(try contents(sample.source), as: .chrome) {
            try makeDirectory(sample.directory)
            try foreign.write(to: sample.directory.appendingPathComponent("keep.txt"))
        })
        XCTAssertEqual(try contents(sample.directory), ["keep.txt": foreign])
        XCTAssertEqual(try parent.names(), ["chrome"])
    }

    func testMissingCatalogAndUnlistedCurrentVersionAreNeverTrusted() throws {
        let sample = try fixture(.zen)
        let original = try catalog(sample)
        try files.removeItem(at: sample.catalog)
        XCTAssertThrowsError(try sample.manager.inspect(.zen))
        XCTAssertThrowsError(try sample.prepare())
        XCTAssertFalse(files.fileExists(atPath: sample.support.path))
        try JSONEncoder().encode(original).write(to: sample.catalog)
        _ = try sample.prepare()
        let live = try contents(sample.directory)
        try bundle(sample, "10.4.2")
        var current = try catalog(sample)
        current["zen"]?[sample.version] = nil
        try JSONEncoder().encode(current).write(to: sample.catalog)
        XCTAssertThrowsError(try sample.manager.inspect(.zen))
        XCTAssertThrowsError(try sample.manager.install(.zen))
        XCTAssertThrowsError(try sample.manager.backup(.zen))
        XCTAssertEqual(try contents(sample.directory), live)
        XCTAssertFalse(files.fileExists(atPath: sample.backups.path))
    }

    func testVersionedBackupAndCurrentRejectExecutableAndGroupWritableEntries() throws {
        for mode in [0o700, 0o620] {
            let sample = try fixture(.chrome)
            _ = try sample.prepare()
            let member = sample.directory.appendingPathComponent("popup.js")
            let original = try Data(contentsOf: member)
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: member.path)
            XCTAssertThrowsError(try sample.prepare())
            XCTAssertThrowsError(try sample.manager.backup(.chrome))
            XCTAssertEqual(try Data(contentsOf: member), original)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: member.path)
            _ = try sample.manager.backup(.chrome)
            let saved = sample.backup(sample.version).appendingPathComponent("popup.js")
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: saved.path)
            XCTAssertThrowsError(try sample.manager.inspect(.chrome))
            XCTAssertEqual(try Data(contentsOf: saved), original)
        }
    }

    func testMigrationIgnoresLaterVersionsAndNeverRescansAfterFirstInstall() throws {
        let sample = try fixture(.zen)
        for version in ["1.0.2", "4.0.0", "5.0.0"] {
            try bundle(sample, version)
            let legacy = sample.legacy(version)
            try makeDirectory(legacy.deletingLastPathComponent())
            try files.copyItem(at: sample.source, to: legacy)
        }
        try bundle(sample, "3.0.0")
        var index = try catalog(sample)
        index["zen"]?["5.0.0"] = nil
        try JSONEncoder().encode(index).write(to: sample.catalog)
        let known = try contents(sample.legacy("4.0.0"))
        let unknown = try contents(sample.legacy("5.0.0"))
        let first = try sample.manager.install(.zen)
        XCTAssertEqual(first.current, "3.0.0")
        XCTAssertEqual(first.backups, ["1.0.2"])
        try bundle(sample, "6.0.0")
        let second = try sample.manager.install(.zen)
        XCTAssertEqual(second.backups, ["3.0.0", "1.0.2"])
        XCTAssertEqual(try contents(sample.legacy("4.0.0")), known)
        XCTAssertEqual(try contents(sample.legacy("5.0.0")), unknown)
    }
}
