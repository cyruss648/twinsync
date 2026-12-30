import Foundation
import Darwin

/// Prepare only the requested browser's unpacked extension, outside the signed app.
/// The native host and the browser's existing registration remain untouched.
public enum ExtensionFiles {
    private static let names: Set<String> = [
        "manifest.json", "background.js", "bookmarks.js", "bridge.js", "fill.js",
        "popup.html", "popup.css", "popup.js", "icon16.png", "icon32.png", "icon48.png", "icon128.png"
    ]
    private static let sourceError = Problem("应用内的扩展缺失或不完整。请重新安装完整的双栖应用，再定位扩展。")
    private static let locationError = Problem("无法创建扩展文件夹。请检查用户资源库中 Application Support 的权限和可用空间，避免使用替身或链接。")
    private static let conflict = Problem("现有扩展目录有链接、权限异常或内容与应用不同，已保留原件。请在 Application Support 的 TwinSync Extensions 中核对并移走冲突项，再试一次。")

    public static func prepare(_ side: Side, resources: URL?, support: URL = Identity.support) throws -> URL {
        guard let resources else { throw sourceError }
        let source = resources.appendingPathComponent("Extensions/\(side.rawValue)", isDirectory: true)
        let files = try contents(of: source)
        guard let data = files["manifest.json"],
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["manifest_version"] as? Int == 3,
              let version = manifest["version"] as? String,
              version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil,
              let background = manifest["background"] as? [String: Any] else { throw sourceError }
        switch side {
        case .chrome:
            guard background["service_worker"] as? String == "background.js",
                  (manifest["key"] as? String)?.isEmpty == false,
                  manifest["browser_specific_settings"] == nil else { throw sourceError }
        case .zen:
            guard background["scripts"] as? [String] == ["background.js"],
                  let settings = manifest["browser_specific_settings"] as? [String: Any],
                  let gecko = settings["gecko"] as? [String: Any],
                  gecko["id"] as? String == Identity.zenID else { throw sourceError }
        }

        let root = support.appendingPathComponent("TwinSync Extensions", isDirectory: true)
        let versionDir = root.appendingPathComponent(version, isDirectory: true)
        let result = versionDir.appendingPathComponent(side.rawValue, isDirectory: true)
        let parent = try directory(versionDir, support: support, create: true)
        defer { Darwin.close(parent) }
        var info = stat()
        if fstatat(parent, side.rawValue, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw conflict }
            try publish(files, to: result, parent: parent, support: support)
        }
        guard try contents(of: result, support: support) == files else { throw conflict }
        return side == .chrome ? result : result.appendingPathComponent("manifest.json", isDirectory: false)
    }

    // Walk from a system root, allowing macOS's /var and /tmp aliases. Never
    // follow a link in the supplied path. All creation is relative to a pinned fd.
    private static func directory(_ url: URL, support: URL? = nil, create: Bool = false) throws -> Int32 {
        let issue = support == nil ? sourceError : conflict
        guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw issue }
        var parts = url.path.split(separator: "/").map(String.init)[...]
        guard !parts.contains("."), !parts.contains("..") else { throw issue }
        let firstOwned = support.map { $0.path.split(separator: "/").count - 1 } ?? Int.max
        let base = parts.first == "var" || parts.first == "tmp" ? "/" + parts.removeFirst() : "/"
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        var fd = Darwin.open(base, flags)
        guard fd >= 0 else { throw issue }
        do {
            for index in parts.indices {
                let name = parts[index]
                var child = openat(fd, name, flags | O_NOFOLLOW)
                if child < 0, errno == ENOENT, create, index >= firstOwned {
                    guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw locationError }
                    child = openat(fd, name, flags | O_NOFOLLOW)
                }
                guard child >= 0 else { throw issue }
                Darwin.close(fd)
                fd = child
                if index >= firstOwned {
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                          index == firstOwned || info.st_mode & 0o022 == 0 else { throw issue }
                }
            }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func contents(of url: URL, support: URL? = nil) throws -> [String: Data] {
        let issue = support == nil ? sourceError : conflict
        let fd = try directory(url, support: support)
        defer { Darwin.close(fd) }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: url.path),
              Set(entries).subtracting([".DS_Store"]) == names else { throw issue }
        var files = [String: Data]()
        for name in entries {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_mode & 0o111 == 0,
                  support == nil || (info.st_uid == geteuid() && info.st_mode & 0o022 == 0) else { throw issue }
            if name == ".DS_Store" { continue }
            let file = url.appendingPathComponent(name, isDirectory: false)
            guard let bytes = try? TransferFiles.read(file, limit: 2 * 1024 * 1024) else { throw issue }
            files[name] = bytes
        }
        let current = try directory(url, support: support)
        defer { Darwin.close(current) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, fstat(current, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else { throw issue }
        return files
    }

    private static func publish(_ files: [String: Data], to url: URL, parent: Int32, support: URL) throws {
        let name = ".TwinSync-\(UUID().uuidString)"
        guard mkdirat(parent, name, 0o700) == 0 else { throw locationError }
        var staged = stat(), current = stat()
        guard fstatat(parent, name, &staged, AT_SYMLINK_NOFOLLOW) == 0,
              staged.st_mode & S_IFMT == S_IFDIR, staged.st_uid == geteuid() else { throw locationError }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var created = [String: ino_t]()
        var published = false
        defer {
            if !published {
                // Do not recursively remove a folder or an item we did not create.
                var info = stat()
                for (file, inode) in created where fstatat(fd, file, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_ino == inode {
                    unlinkat(fd, file, 0)
                }
                if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                   info.st_dev == staged.st_dev, info.st_ino == staged.st_ino {
                    unlinkat(parent, name, AT_REMOVEDIR)
                }
            }
            if fd >= 0 { Darwin.close(fd) }
        }
        guard fd >= 0, fstat(fd, &current) == 0,
              current.st_dev == staged.st_dev, current.st_ino == staged.st_ino else { throw locationError }
        for (file, data) in files {
            let output = openat(fd, file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw locationError }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            var info = stat()
            guard fstat(output, &info) == 0 else { throw locationError }
            created[file] = info.st_ino
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch { throw locationError }
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        guard try contents(of: temporary, support: support) == files,
              fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_ino == staged.st_ino, current.st_dev == staged.st_dev else { throw conflict }
        guard renameatx_np(parent, name, parent, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            // A simultaneous click may have published the same extension first.
            // The caller verifies that winner before returning its path.
            if errno == EEXIST { return }
            throw locationError
        }
        published = true
    }
}
