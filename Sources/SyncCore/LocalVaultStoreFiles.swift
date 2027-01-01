import Darwin
import Foundation

/// One pinned local directory. No path component comes from an account or a CSV.
/// Directory flock coordinates separate store instances and application processes.
final class LocalVaultStoreFiles {
    static let name = "passwords-v2.sealed"
    private static let limit = 256 * 1024 * 1024
    private static let invalid = Problem("本机密码库文件或权限已变化，已停止操作。")
    private static let unavailable = Problem("无法安全保存本机密码库，请检查文件权限和可用空间。")
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    private let path: String
    private let fd: Int32

    init?(directory: URL, create: Bool = false) throws {
        guard directory.isFileURL, directory.host?.isEmpty != false, directory.query == nil,
              directory.fragment == nil, directory.path.hasPrefix("/"),
              !directory.path.utf8.contains(0),
              !directory.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Self.invalid }
        // /var and /tmp are macOS aliases. Refuse links anywhere below them.
        let raw = directory.path
        path = raw.hasPrefix("/var/") || raw.hasPrefix("/tmp/") ? "/private" + raw : raw
        var opened = Darwin.open(path, Self.flags)
        if opened < 0 && errno == ENOENT {
            guard create else { return nil }
            let parent = Darwin.open((path as NSString).deletingLastPathComponent, Self.flags)
            guard parent >= 0 else { throw Self.invalid }
            defer { Darwin.close(parent) }
            guard mkdirat(parent, directory.lastPathComponent, 0o700) == 0 || errno == EEXIST
            else { throw Self.unavailable }
            opened = Darwin.open(path, Self.flags)
        }
        guard opened >= 0 else { throw Self.invalid }
        var info = stat(), volume = statfs()
        guard fstat(opened, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              fstatfs(opened, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            Darwin.close(opened)
            throw Self.invalid
        }
        fd = opened
    }

    deinit { Darwin.close(fd) }

    private func verifyDirectory() throws {
        let current = Darwin.open(path, Self.flags)
        guard current >= 0 else { throw Self.invalid }
        defer { Darwin.close(current) }
        var info = stat(), original = stat()
        guard fstat(fd, &original) == 0, fstat(current, &info) == 0,
              original.st_dev == info.st_dev, original.st_ino == info.st_ino,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw Self.invalid }
    }

    func locked<T>(writing: Bool, _ body: () throws -> T) throws -> T {
        guard flock(fd, (writing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            throw Problem("本机密码库正在使用中，请稍后再试。")
        }
        defer { flock(fd, LOCK_UN) }
        try verifyDirectory()
        let result = try body()
        try verifyDirectory()
        return result
    }

    fileprivate struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changed: Int
        let changedNS: Int
        let modified: Int
        let modifiedNS: Int

        init(_ info: stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o600, (0...Int64(LocalVaultStoreFiles.limit)).contains(info.st_size)
            else { throw LocalVaultStoreFiles.invalid }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
            modified = info.st_mtimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
        }

        func sameNode(_ other: Stamp) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    struct Image {
        let bytes: Data
        fileprivate let stamp: Stamp
    }

    private func stamp(_ name: String) throws -> Stamp? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.invalid
        }
        return try Stamp(info)
    }

    private func stamp(_ file: Int32) throws -> Stamp {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw Self.invalid }
        return try Stamp(info)
    }

    func exists() throws -> Bool { try stamp(Self.name) != nil }

    func read() throws -> Image? { try read(Self.name) }

    private func read(_ name: String) throws -> Image? {
        guard let expected = try stamp(name) else { return nil }
        let input = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Self.invalid }
        let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? file.close() }
        guard expected.size > 0, try stamp(input) == expected,
              let bytes = try? file.read(upToCount: Int(expected.size) + 1), bytes.count == expected.size,
              try stamp(input) == expected, try stamp(name) == expected else { throw Self.invalid }
        return Image(bytes: bytes, stamp: expected)
    }

    /// Keep the session lock only around the final rename. File I/O and the
    /// system keychain prompt must never delay a screen lock or manual lock.
    func publish(_ bytes: Data, replacing old: Image?, commit: (() throws -> Void) throws -> Void) throws {
        guard !bytes.isEmpty, bytes.count <= Self.limit else { throw Self.unavailable }
        let stage = ".TwinSync-\(UUID().uuidString).part"
        let output = openat(fd, stage, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw Self.unavailable }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fchmod(output, 0o600) == 0 else { throw Self.unavailable }
        let created = try stamp(output)
        defer {
            if let remaining = try? stamp(stage), remaining.sameNode(created) {
                unlinkat(fd, stage, 0)
            }
        }
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
            try handle.close()
        } catch { throw Self.unavailable }
        guard let ready = try read(stage), ready.stamp.sameNode(created), ready.bytes == bytes
        else { throw Self.unavailable }
        try verifyDirectory()
        guard try stamp(stage) == ready.stamp, try stamp(Self.name) == old?.stamp else { throw Self.invalid }
        let flags = UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
        try commit {
            guard renameatx_np(fd, stage, fd, Self.name, flags) == 0 else { throw Self.invalid }
        }
        // A non-cooperating writer could have changed the name just before the
        // swap. Verify the retired copy before deleting it, or put it back.
        if let old {
            guard let retired = try? read(stage), retired.stamp.sameNode(old.stamp), retired.bytes == old.bytes,
                  let live = try? stamp(Self.name), live.sameNode(created),
                  try stamp(stage) == retired.stamp else {
                if let live = try? stamp(Self.name), live.sameNode(created) {
                    _ = renameatx_np(fd, stage, fd, Self.name, UInt32(RENAME_SWAP))
                }
                throw Self.invalid
            }
            guard unlinkat(fd, stage, 0) == 0 else { throw Self.unavailable }
        }
        guard fsync(fd) == 0, let live = try stamp(Self.name), live.sameNode(created),
              live.size == bytes.count else { throw Self.unavailable }
    }
}
