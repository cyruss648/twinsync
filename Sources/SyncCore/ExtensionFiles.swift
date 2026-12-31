import CryptoKit
import Foundation

/// The release pipeline matches the packaged XPI to the bundled manifest
/// before signing the app. Zen checks the add-on signature at installation.
public struct ZenInstaller: Equatable, Sendable {
    static let filename = "TwinSync-Zen.xpi"
    public let url: URL
    public let version: String
    fileprivate let digest: SHA256.Digest
}

public struct ExtensionInventory: Equatable, Sendable {
    public let bundled: String
    public let current: String?
    public let currentBackedUp: Bool
    public let backups: [String]
    public let target: URL

    public var updateAvailable: Bool {
        guard let current else { return false }
        return BrowserBuild.older(current, than: bundled)
    }
}

/// Manage only the requested unpacked extension. Browser profiles and native
/// messaging host registrations are never modified by these operations.
public struct ExtensionFiles: Sendable {
    private let resources: URL?
    private let support: URL

    public init(resources: URL?, support: URL = Identity.support) {
        self.resources = resources
        self.support = support
    }

    /// Resolve only the app resource. A damaged or missing unpacked directory
    /// in Application Support must not affect a browser-managed installation.
    public func zenInstaller() throws -> ZenInstaller? {
        let problem = Problem("无法读取随应用提供的 TwinSync-Zen.xpi。请重新安装完整的双栖应用。")
        do {
            guard let resources, let root = try ExtensionDirectory.open(resources),
                  let data = try root.zenPackage() else { return nil }
            guard data.count > 30, data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else { throw problem }
            let version = try Catalog(side: .zen, resources: resources).bundled.version
            return ZenInstaller(url: resources.appendingPathComponent(ZenInstaller.filename, isDirectory: false),
                                version: version, digest: SHA256.hash(data: data))
        } catch { throw problem }
    }

    public func inspect(_ side: Side) throws -> ExtensionInventory {
        try perform(.inspect, side: side, expecting: nil)
    }

    public func install(_ side: Side, expecting: ExtensionInventory? = nil) throws -> ExtensionInventory {
        try perform(.install, side: side, expecting: expecting)
    }

    public func backup(_ side: Side, expecting: ExtensionInventory? = nil) throws -> ExtensionInventory {
        try perform(.backup, side: side, expecting: expecting)
    }

    public func rollback(_ side: Side, to version: String, expecting: ExtensionInventory? = nil) throws -> ExtensionInventory {
        try perform(.rollback(version), side: side, expecting: expecting)
    }

    private enum Action: Equatable {
        case inspect, install, backup, rollback(String)
    }

    private func perform(_ action: Action, side: Side, expecting: ExtensionInventory?) throws -> ExtensionInventory {
        let source = try Catalog(side: side, resources: resources)
        let store = Store(support: support, source: source)
        guard let root = try ExtensionDirectory.open(store.root, support: support, create: action == .install) else {
            if action == .inspect { return store.inventory(current: nil, backups: []) }
            throw Store.missing
        }
        return try root.locked(writing: action != .inspect) {
            let (inventory, current) = try store.inspect()
            guard expecting == nil || expecting == inventory else {
                throw Problem("扩展或备份版本已变化。请刷新状态并重新核对。")
            }
            switch action {
            case .inspect:
                return inventory
            case .backup:
                guard let current else { throw Store.missing }
                try store.backup(current)
            case .install:
                if let current {
                    if current.version == source.bundled.version {
                        guard current.files == source.bundled.files else { throw ExtensionDirectory.conflict }
                        return inventory
                    }
                    guard inventory.updateAvailable else {
                        throw Problem("当前扩展比应用内版本更新。请先更新双栖，或手动选择已核验的备份。")
                    }
                } else {
                    try store.migrateLegacy()
                }
                try store.activate(source.bundled, replacing: current, restoring: false)
            case .rollback(let version):
                guard let current else { throw Store.missing }
                guard inventory.backups.contains(version), let backup = try store.saved(version) else {
                    throw Problem("没有可用的该版本备份。请刷新状态并重新选择。")
                }
                try store.activate(backup, replacing: current, restoring: true)
            }
            return try store.inspect().0
        }
    }

    private struct Release {
        let version: String
        let image: ExtensionDirectory.Image
        var files: [String: Data] { image.files.filter { Catalog.names.contains($0.key) } }
    }

    /// Only the catalog inside the app bundle can authorize executable bytes.
    /// Neither a local manifest nor the fixed marker establishes trust.
    private struct Catalog {
        static let names: Set<String> = [
            "manifest.json", "background.js", "bookmarks.js", "bridge.js", "fill.js",
            "popup.html", "popup.css", "popup.js", "icon16.png", "icon32.png", "icon48.png", "icon128.png"
        ]
        static let marker = "twinsync-managed.json"
        static let markerData = Data(#"{"managed":true}"#.utf8)
        typealias Versions = [String: [String: String]]
        let side: Side
        let versions: Versions
        let bundled: Release

        init(side: Side, resources: URL?) throws {
            do {
                guard let root = resources?.appendingPathComponent("Extensions", isDirectory: true),
                      let directory = try ExtensionDirectory.open(root),
                      let index = try JSONSerialization.jsonObject(with: directory.catalog()) as? [String: Any],
                      Set(index.keys) == Set(Side.allCases.map(\.rawValue)),
                      let versions = index[side.rawValue] as? Versions, !versions.isEmpty,
                      let source = try ExtensionDirectory.open(root.appendingPathComponent(side.rawValue, isDirectory: true))
                else { throw ExtensionDirectory.conflict }
                for (version, files) in versions {
                    guard BrowserBuild.components(version) != nil, Set(files.keys) == Self.names,
                          files.values.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy {
                              (48...57).contains($0) || (97...102).contains($0)
                          } }) else { throw ExtensionDirectory.conflict }
                }
                self.side = side
                self.versions = versions
                bundled = try Self.verify(source, side: side, versions: versions, managed: false)
            } catch {
                throw Problem("应用内的扩展或版本校验清单不完整。请重新安装完整的双栖应用，再试一次。")
            }
        }

        static func verify(_ directory: ExtensionDirectory, side: Side, versions: Versions, managed: Bool) throws -> Release {
            let image = try directory.image(names: managed ? names.union([marker]) : names)
            let files = image.files
            guard !managed || files[marker] == markerData, let data = files["manifest.json"],
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  manifest["manifest_version"] as? Int == 3,
                  let version = manifest["version"] as? String, let hashes = versions[version],
                  let background = manifest["background"] as? [String: Any] else { throw ExtensionDirectory.conflict }
            switch side {
            case .chrome:
                guard background["service_worker"] as? String == "background.js",
                      (manifest["key"] as? String)?.isEmpty == false,
                      manifest["browser_specific_settings"] == nil else { throw ExtensionDirectory.conflict }
            case .zen:
                guard background["scripts"] as? [String] == ["background.js"],
                      let settings = manifest["browser_specific_settings"] as? [String: Any],
                      let gecko = settings["gecko"] as? [String: Any],
                      gecko["id"] as? String == Identity.zenID else { throw ExtensionDirectory.conflict }
            }
            for (name, expected) in hashes {
                guard let bytes = files[name],
                      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == expected else {
                    throw ExtensionDirectory.conflict
                }
            }
            return Release(version: version, image: image)
        }
    }

    private struct Store {
        static let missing = Problem("还没有当前扩展。请先安装应用内版本。")
        let support: URL
        let source: Catalog
        var root: URL { support.appendingPathComponent("TwinSync Extensions", isDirectory: true) }
        var current: URL { root.appendingPathComponent("current", isDirectory: true) }
        var backups: URL { root.appendingPathComponent("backups", isDirectory: true) }

        private func load(_ parent: URL, managed: Bool, version: String? = nil) throws -> Release? {
            let path = parent.appendingPathComponent(source.side.rawValue, isDirectory: true)
            guard let directory = try ExtensionDirectory.open(path, support: support) else { return nil }
            let release = try Catalog.verify(directory, side: source.side, versions: source.versions, managed: managed)
            guard version == nil || version == release.version else { throw ExtensionDirectory.conflict }
            return release
        }

        func saved(_ version: String) throws -> Release? {
            guard BrowserBuild.components(version) != nil else { throw ExtensionDirectory.conflict }
            return try load(backups.appendingPathComponent(version, isDirectory: true), managed: false, version: version)
        }

        func inventory(current version: String?, backups versions: [String]) -> ExtensionInventory {
            let folder = current.appendingPathComponent(source.side.rawValue, isDirectory: true)
            let target = source.side == .chrome ? folder : folder.appendingPathComponent("manifest.json", isDirectory: false)
            return ExtensionInventory(bundled: source.bundled.version, current: version,
                                      currentBackedUp: version.map(versions.contains) ?? false,
                                      backups: versions.filter { $0 != version }.sorted {
                                          BrowserBuild.older($1, than: $0)
                                      }, target: target)
        }

        func inspect() throws -> (ExtensionInventory, Release?) {
            let active = try load(current, managed: true)
            var versions = [String]()
            if let root = try ExtensionDirectory.open(backups, support: support) {
                for version in try root.names() where BrowserBuild.components(version) != nil {
                    if try saved(version) != nil { versions.append(version) }
                }
            }
            return (inventory(current: active?.version, backups: versions), active)
        }

        func backup(_ release: Release) throws {
            if let existing = try saved(release.version) {
                guard existing.files == release.files else { throw ExtensionDirectory.conflict }
                return
            }
            let path = backups.appendingPathComponent(release.version, isDirectory: true)
            guard let parent = try ExtensionDirectory.open(path, support: support, create: true) else {
                throw ExtensionDirectory.conflict
            }
            try parent.publish(release.files, as: source.side)
            guard try saved(release.version)?.files == release.files else { throw ExtensionDirectory.conflict }
        }

        func migrateLegacy() throws {
            for version in source.versions.keys where BrowserBuild.older(version, than: source.bundled.version) {
                let old = root.appendingPathComponent(version, isDirectory: true)
                // An untrusted legacy directory is neither installed nor modified.
                guard let verified = try? load(old, managed: false, version: version) else { continue }
                try backup(verified)
            }
        }

        func activate(_ release: Release, replacing old: Release?, restoring: Bool) throws {
            if let old { try backup(old) }
            guard let parent = try ExtensionDirectory.open(current, support: support, create: true) else {
                throw ExtensionDirectory.conflict
            }
            var files = release.files
            files[Catalog.marker] = Catalog.markerData
            files[".DS_Store"] = old?.image.files[".DS_Store"]
            try parent.publish(files, as: source.side, replacing: old?.image) {
                if let old, try saved(old.version)?.files != old.files { throw ExtensionDirectory.conflict }
                if restoring, try saved(release.version)?.files != release.files { throw ExtensionDirectory.conflict }
            }
        }
    }
}
