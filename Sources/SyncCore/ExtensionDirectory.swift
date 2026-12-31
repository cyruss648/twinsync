import Darwin
import Foundation

/// Every file operation is relative to a checked directory descriptor. In
/// particular, neither publication nor cleanup follows a path supplied by a file.
final class ExtensionDirectory {
    static let conflict = Problem("扩展或备份目录有链接、权限异常或内容不符。请在 Application Support 的 TwinSync Extensions 中核对并移走冲突项，再试一次。")
    private static let location = Problem("无法保存扩展。请检查 Application Support 的权限及可用空间，再重试。")
    private static let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW

    private let fd: Int32
    private let url: URL
    private let support: URL?
    private let node: Node

    fileprivate struct Node: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private init(_ fd: Int32, url: URL, support: URL?, node: Node) {
        self.fd = fd
        self.url = url
        self.support = support
        self.node = node
    }

    deinit { Darwin.close(fd) }

    // macOS's /var and /tmp are system aliases. Below them and throughout the
    // app resources and support trees, open each directory without links.
    static func open(_ url: URL, support: URL? = nil, create: Bool = false) throws -> ExtensionDirectory? {
        guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw conflict }
        var parts = url.path.split(separator: "/").map(String.init)[...]
        guard !parts.contains("."), !parts.contains("..") else { throw conflict }
        let firstOwned = support.map { $0.path.split(separator: "/").count - 1 } ?? Int.max
        let base = parts.first == "var" || parts.first == "tmp" ? "/" + parts.removeFirst() : "/"
        var fd = Darwin.open(base, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw conflict }
        defer { if fd >= 0 { Darwin.close(fd) } }
        var info = stat()
        for index in parts.indices {
            let name = parts[index]
            var child = openat(fd, name, flags)
            if child < 0, errno == ENOENT {
                guard create, index >= firstOwned else { return nil }
                guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw location }
                child = openat(fd, name, flags)
            }
            guard child >= 0 else { throw conflict }
            Darwin.close(fd)
            fd = child
            if index >= firstOwned {
                guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                      index == firstOwned || info.st_mode & 0o022 == 0 else { throw conflict }
            }
        }
        guard fstat(fd, &info) == 0 else { throw conflict }
        let result = ExtensionDirectory(fd, url: url, support: support, node: Node(info))
        fd = -1
        return result
    }

    private func verifyPath() throws {
        guard try Self.open(url, support: support)?.node == node else { throw Self.conflict }
    }

    func locked<T>(writing: Bool, perform: () throws -> T) throws -> T {
        guard flock(fd, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            throw Problem("双栖正在检查或更新扩展。请稍后再试。")
        }
        defer { flock(fd, LOCK_UN) }
        try verifyPath()
        let result = try perform()
        try verifyPath()
        return result
    }

    func names() throws -> Set<String> {
        let reader = openat(fd, ".", Self.flags)
        guard reader >= 0 else { throw Self.conflict }
        guard let stream = fdopendir(reader) else {
            Darwin.close(reader)
            throw Self.conflict
        }
        defer { closedir(stream) }
        var result = Set<String>()
        while true {
            errno = 0
            guard let member = readdir(stream) else {
                guard errno == 0 else { throw Self.conflict }
                return result
            }
            let length = Int(member.pointee.d_namlen)
            let name = withUnsafeBytes(of: &member.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            if name != ".", name != ".." { result.insert(name) }
        }
    }

    private func contains(_ name: String, _ expected: Node) -> Bool {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && Node(info) == expected
    }

    fileprivate struct Entry: Equatable {
        let bytes: Data
        let node: Node
        let changed: Int
        let changedNS: Int

        init(_ bytes: Data, _ info: stat) {
            self.bytes = bytes
            node = Node(info)
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
        }
    }

    private func entry(_ name: String) throws -> Entry {
        var member = stat()
        guard fstatat(fd, name, &member, AT_SYMLINK_NOFOLLOW) == 0, member.st_mode & S_IFMT == S_IFREG,
              member.st_nlink == 1 else { throw Self.conflict }
        let input = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw Self.conflict }
        let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(), after = stat()
        guard fstat(input, &before) == 0, Node(member) == Node(before), before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_mode & 0o111 == 0,
              support == nil || (before.st_uid == geteuid() && before.st_mode & 0o022 == 0),
              before.st_size > 0 || name == ".DS_Store", before.st_size <= 2 * 1024 * 1024 else { throw Self.conflict }
        do {
            let data = try file.read(upToCount: Int(before.st_size) + 1) ?? Data()
            let result = Entry(data, before)
            guard data.count == before.st_size, fstat(input, &after) == 0, result == Entry(data, after),
                  contains(name, result.node) else { throw Self.conflict }
            return result
        } catch { throw Self.conflict }
    }

    func catalog() throws -> Data {
        let data = try entry("versions.json").bytes
        try verifyPath()
        return data
    }

    func zenPackage() throws -> Data? {
        let name = ZenInstaller.filename
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.conflict
        }
        let data = try entry(name).bytes
        try verifyPath()
        return data
    }

    struct Image {
        fileprivate let directory: ExtensionDirectory
        fileprivate let entries: [String: Entry]
        var files: [String: Data] { entries.mapValues(\.bytes) }

        fileprivate func verify() throws {
            guard try directory.names() == Set(entries.keys) else { throw ExtensionDirectory.conflict }
            for (name, expected) in entries {
                guard try directory.entry(name) == expected else { throw ExtensionDirectory.conflict }
            }
        }
    }

    func image(names allowed: Set<String>) throws -> Image {
        let actual = try names()
        guard actual.subtracting([".DS_Store"]) == allowed else { throw Self.conflict }
        var contents = [String: Entry]()
        for name in actual { contents[name] = try entry(name) }
        try verifyPath()
        return Image(directory: self, entries: contents)
    }

    private func write(_ files: [String: Data], created: inout [String: Node]) throws {
        for (file, data) in files {
            guard file != ".", file != "..", !file.contains("/"), !file.utf8.contains(0) else { throw Self.conflict }
            let output = openat(fd, file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw Self.location }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
            var info = stat()
            guard fstat(output, &info) == 0 else { throw Self.location }
            created[file] = Node(info)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch { throw Self.location }
        }
        guard fsync(fd) == 0 else { throw Self.location }
    }

    /// Authorize the exact old image again immediately before exchange. Keep it
    /// pinned until the new path has been verified, so a failed check can undo
    /// the exchange without ever removing the live path.
    func publish(_ files: [String: Data], as side: Side, replacing old: Image? = nil,
                 beforeCommit: () throws -> Void = {}) throws {
        let target = side.rawValue
        let temporary = ".TwinSync-\(UUID().uuidString)"
        let stageURL = url.appendingPathComponent(temporary, isDirectory: true)
        guard mkdirat(fd, temporary, 0o700) == 0 else { throw Self.location }
        var initial = stat()
        guard fstatat(fd, temporary, &initial, AT_SYMLINK_NOFOLLOW) == 0,
              initial.st_mode & S_IFMT == S_IFDIR, initial.st_uid == geteuid() else { throw Self.location }
        let node = Node(initial)
        var cleanup = true
        defer {
            if cleanup, contains(temporary, node) { unlinkat(fd, temporary, AT_REMOVEDIR) }
        }
        guard let stage = try Self.open(stageURL, support: support), stage.node == node else { throw Self.conflict }
        var created = [String: Node]()
        defer {
            if cleanup, contains(temporary, node) {
                for (name, id) in created where stage.contains(name, id) { unlinkat(stage.fd, name, 0) }
            }
        }
        try stage.write(files, created: &created)
        let ready = try stage.image(names: Set(files.keys).subtracting([".DS_Store"]))
        guard ready.files == files else { throw Self.location }
        try beforeCommit()
        try ready.verify()
        try old?.verify()
        try verifyPath()
        guard contains(temporary, node), old.map({ contains(target, $0.directory.node) }) ?? true else { throw Self.conflict }
        let flags = UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renameatx_np(fd, temporary, fd, target, flags) == 0 else { throw Self.conflict }
        cleanup = false
        do {
            guard fsync(fd) == 0, contains(target, node),
                  old.map({ contains(temporary, $0.directory.node) }) ?? true else { throw Self.conflict }
            try ready.verify()
            try old?.verify()
            try verifyPath()
        } catch {
            if contains(target, node), old.map({ contains(temporary, $0.directory.node) }) ?? true,
               renameatx_np(fd, target, fd, temporary, flags) == 0 {
                cleanup = true
                _ = fsync(fd)
                throw Self.conflict
            }
            throw Problem("无法确认扩展切换结果。请先检查 TwinSync Extensions 中的 current 和隐藏目录 \(temporary)。")
        }
        if let old, contains(temporary, old.directory.node) {
            // Only remove verified members of the retired copy, never a tree.
            for (name, expected) in old.entries where (try? old.directory.entry(name)) == expected {
                unlinkat(old.directory.fd, name, 0)
            }
            if contains(temporary, old.directory.node) { unlinkat(fd, temporary, AT_REMOVEDIR) }
        }
    }
}
