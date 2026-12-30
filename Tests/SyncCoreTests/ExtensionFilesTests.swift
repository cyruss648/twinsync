import Foundation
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
        var copies: URL { support.appendingPathComponent("TwinSync Extensions") }
        var release: URL { copies.appendingPathComponent(version) }
        var directory: URL { release.appendingPathComponent(side.rawValue) }
        var target: URL { side == .chrome ? directory : directory.appendingPathComponent("manifest.json") }
        func prepare() throws -> URL {
            try ExtensionFiles.prepare(side, resources: resources, support: support)
        }
    }

    private func makeDirectory(_ url: URL) throws {
        try files.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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
        try makeDirectory(sample.support)
        for browser in Side.allCases {
            let source = sample.resources.appendingPathComponent("Extensions/\(browser.rawValue)")
            try makeDirectory(source)
            for name in shared + ["manifest.json"] {
                let folder = name == "manifest.json" ? browser.rawValue : "shared"
                let data = try Data(contentsOf: extensions.appendingPathComponent("\(folder)/\(name)"))
                try data.write(to: source.appendingPathComponent(name))
            }
        }
        return sample
    }

    func testOnlyRequestedBrowserIsPreparedAndMatchesPackagedResources() throws {
        for side in Side.allCases {
            let sample = try fixture(side)
            XCTAssertEqual(try sample.prepare().path, sample.target.path)
            XCTAssertEqual(try files.contentsOfDirectory(atPath: sample.release.path), [side.rawValue])
            let names = try files.contentsOfDirectory(atPath: sample.directory.path)
            XCTAssertEqual(Set(names), Set(shared + ["manifest.json"]))
            for name in names {
                let actual = sample.directory.appendingPathComponent(name)
                let folder = name == "manifest.json" ? side.rawValue : "shared"
                let original = extensions.appendingPathComponent("\(folder)/\(name)")
                XCTAssertEqual(try files.attributesOfItem(atPath: actual.path)[.type] as? FileAttributeType, .typeRegular)
                XCTAssertEqual(try Data(contentsOf: actual), try Data(contentsOf: original), name)
            }
            let other = try ExtensionFiles.prepare(side.other, resources: sample.resources, support: sample.support)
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
        XCTAssertThrowsError(try ExtensionFiles.prepare(.chrome, resources: nil, support: sample.support))
        let absent = sample.root.appendingPathComponent("absent")
        XCTAssertThrowsError(try ExtensionFiles.prepare(.chrome, resources: absent, support: sample.support))
        try files.removeItem(at: sample.source.appendingPathComponent("background.js"))
        XCTAssertThrowsError(try sample.prepare())
        XCTAssertFalse(files.fileExists(atPath: sample.directory.path))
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
}
