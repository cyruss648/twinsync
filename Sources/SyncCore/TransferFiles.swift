import Foundation
import Darwin

/// A cancellation is permanent. Once cancel() returns, no further writes or
/// publication can begin under this authorization. A completed rename wins.
public final class PublicationGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    private let deadline: ContinuousClock.Instant?
    public init(until deadline: ContinuousClock.Instant? = nil) { self.deadline = deadline }
    public func cancel() { lock.withLock { cancelled = true } }

    fileprivate func perform<T>(_ action: () throws -> T) throws -> T {
        try lock.withLock {
            guard !cancelled, !Task.isCancelled, deadline.map({ .now < $0 }) ?? true else { throw Problem("授权已失效，已停止写出文件。") }
            return try action()
        }
    }
}

/// Captured before confirmation. Reading a file changes its access time, which
/// intentionally does not participate in equality.
public struct TransferIdentity: Equatable, Sendable {
    fileprivate let device: dev_t
    fileprivate let inode: ino_t
    fileprivate let owner: uid_t
    fileprivate let mode: mode_t
    fileprivate let links: nlink_t
    fileprivate let size: off_t
    private let modified: Int
    private let modifiedNS: Int
    private let changed: Int
    private let changedNS: Int
    private let created: Int
    private let createdNS: Int

    fileprivate init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        owner = info.st_uid
        mode = info.st_mode
        links = info.st_nlink
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNS = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNS = info.st_ctimespec.tv_nsec
        created = info.st_birthtimespec.tv_sec
        createdNS = info.st_birthtimespec.tv_nsec
    }

    fileprivate func sameNode(as other: Self) -> Bool {
        device == other.device && inode == other.inode && created == other.created && createdNS == other.createdNS
    }

    fileprivate var regular: Bool { mode & S_IFMT == S_IFREG && links == 1 }
    fileprivate var privateDirectory: Bool {
        mode & S_IFMT == S_IFDIR && owner == geteuid() && mode & 0o7777 == 0o700
    }
}

public enum TransferFiles {
    private static let changed = Problem("文件已变化或不再是原件，请重新选择并核对。")
    private static let location = Problem("请选择可访问的本机文件，不能使用符号链接。")
    private static let incomplete = Problem("文件未通过写入核验，请检查本机文件权限和剩余空间。")
    private static let occupied = Problem("目标文件或目录已存在。请更换名称，避免覆盖原件。")
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let chunkSize = 64 * 1024

    /// All child operations use the same pinned directory. Recheck its public
    /// path before accepting a read, removing the original or publishing output.
    private final class Target {
        let fd: Int32
        let parent: String
        let name: String

        init(_ url: URL) throws {
            let leaf = url.lastPathComponent
            guard url.isFileURL, url.host?.isEmpty != false, url.query == nil, url.fragment == nil,
                  !url.hasDirectoryPath, !url.path.utf8.contains(0), !leaf.isEmpty,
                  ![".", ".."].contains(leaf), !leaf.contains("/") else { throw location }
            parent = url.deletingLastPathComponent().path
            name = leaf
            fd = Darwin.open(parent, directoryFlags)
            guard fd >= 0 else { throw location }
        }

        deinit { if fd >= 0 { Darwin.close(fd) } }

        func verify() throws {
            var info = stat()
            guard lstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  try TransferFiles.descriptor(fd).sameNode(as: TransferIdentity(info)) else { throw changed }
        }

        func requireAbsent(_ leaf: String) throws {
            var info = stat()
            guard fstatat(fd, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw occupied }
            guard errno == ENOENT else { throw location }
        }
    }

    private static func descriptor(_ fd: Int32) throws -> TransferIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw changed }
        return TransferIdentity(info)
    }

    private static func entry(_ fd: Int32, _ name: String) throws -> TransferIdentity {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw changed }
        return TransferIdentity(info)
    }

    public static func identity(_ url: URL) throws -> TransferIdentity {
        let target = try Target(url)
        let id = try entry(target.fd, target.name)
        guard id.regular else { throw Problem("请选择普通文件，不能使用链接。") }
        try target.verify()
        return id
    }

    public static func read(_ url: URL, limit: Int, expected: TransferIdentity? = nil) throws -> Data {
        let target = try Target(url)
        let id = try entry(target.fd, target.name)
        guard id.regular, expected == nil || expected == id else { throw changed }
        guard id.size > 0 else { throw Problem("这个文件是空的。") }
        guard id.size <= limit else { throw Problem("文件过大。单个文件上限为 \(limit / 1_048_576) MiB。") }
        let fd = openat(target.fd, target.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw location }
        defer { Darwin.close(fd) }
        let data = try contents(fd, expected: id)
        guard try entry(target.fd, target.name) == id else { throw changed }
        try target.verify()
        return data
    }

    /// Check before and after reading, including same-length writes and changes
    /// of permissions or link count. File size has already been bounded by the caller.
    private static func contents(_ fd: Int32, expected: TransferIdentity,
                                 authorization: PublicationGuard? = nil) throws -> Data {
        guard try descriptor(fd) == expected else { throw changed }
        var data = Data(count: Int(expected.size))
        try data.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { throw changed }
            var offset = 0
            while offset < buffer.count {
                try authorization?.perform {}
                let count = pread(fd, start.advanced(by: offset), min(chunkSize, buffer.count - offset), off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw changed }
                offset += count
            }
        }
        guard try descriptor(fd) == expected else { throw changed }
        return data
    }

    /// Only used for a user-approved cleanup in the receiving folder. Claim the
    /// name exclusively and re-check the claimed inode before removing anything.
    public static func removeVerified(_ url: URL, expected: TransferIdentity, data: Data) throws {
        let target = try Target(url)
        guard expected.regular, expected.owner == geteuid(), !data.isEmpty, expected.size == data.count,
              try entry(target.fd, target.name) == expected else { throw changed }
        let fd = openat(target.fd, target.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw changed }
        defer { Darwin.close(fd) }
        guard try contents(fd, expected: expected) == data else { throw changed }
        try target.verify()
        let claim = ".TwinSync-\(UUID().uuidString).removing"
        guard try entry(target.fd, target.name) == expected,
              renameatx_np(target.fd, target.name, target.fd, claim, UInt32(RENAME_EXCL)) == 0 else { throw changed }
        do {
            // Renaming updates ctime, so compare the pinned descriptor and bytes again.
            let current = try descriptor(fd)
            guard current.sameNode(as: expected), current.regular, current.owner == expected.owner,
                  current.size == data.count, try entry(target.fd, claim) == current,
                  try contents(fd, expected: current) == data,
                  try entry(target.fd, claim) == current, unlinkat(target.fd, claim, 0) == 0 else { throw changed }
        } catch {
            guard renameatx_np(target.fd, claim, target.fd, target.name, UInt32(RENAME_EXCL)) == 0 else {
                throw Problem("原件未能安全清理。请在接收目录中核对隐藏文件 \(claim)。")
            }
            throw changed
        }
    }

    public static func writeNew(_ content: Data, to url: URL, authorization: PublicationGuard? = nil) throws {
        _ = try publish([content], base: url, authorization: authorization ?? PublicationGuard())
    }

    public static func writeCSV(_ files: [Data], base: URL, authorization: PublicationGuard? = nil) throws -> [URL] {
        guard base.pathExtension.lowercased() == "csv" else { throw Problem("请选择 CSV 文件名。") }
        return try publish(files, base: base, authorization: authorization ?? PublicationGuard())
    }

    private struct StagedFile {
        let name: String
        let identity: TransferIdentity
    }

    /// A batch must contain precisely the verified files. Never publish
    /// unexpected entries or recursively delete an externally added item.
    private static func checkMembers(_ fd: Int32, _ staged: [StagedFile]) throws {
        let reader = openat(fd, ".", directoryFlags)
        guard reader >= 0 else { throw incomplete }
        guard let directory = fdopendir(reader) else {
            Darwin.close(reader)
            throw incomplete
        }
        defer { closedir(directory) }
        var names = Set(staged.map(\.name))
        while true {
            errno = 0
            guard let member = readdir(directory) else {
                guard errno == 0, names.isEmpty else { throw incomplete }
                return
            }
            let length = Int(member.pointee.d_namlen)
            let name = withUnsafeBytes(of: &member.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard names.remove(name) != nil else { throw incomplete }
        }
    }

    /// A partial write always has an unimportable suffix. Even a complete batch
    /// stays private until the single exclusive rename of its containing directory.
    private static func stage(_ bytes: Data, name: String, at fd: Int32,
                              authorization: PublicationGuard) throws -> StagedFile {
        let partial = ".\(UUID().uuidString).part"
        let output = try authorization.perform {
            openat(fd, partial, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard output >= 0 else { throw incomplete }
        var open = true
        defer { if open { Darwin.close(output) } }
        let initial = try descriptor(output)
        var active = partial
        var accepted = false
        defer {
            if !accepted, let current = try? entry(fd, active), current.sameNode(as: initial) {
                unlinkat(fd, active, 0)
            }
        }
        guard initial.regular, initial.owner == geteuid(), fchmod(output, 0o600) == 0,
              try descriptor(output).mode & 0o7777 == 0o600 else { throw incomplete }
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { throw incomplete }
            var offset = 0
            while offset < buffer.count {
                let written = try authorization.perform {
                    Darwin.write(output, start.advanced(by: offset), min(chunkSize, buffer.count - offset))
                }
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw incomplete }
                offset += written
            }
        }
        guard fsync(output) == 0 else { throw incomplete }
        let verified = try descriptor(output)
        guard verified.sameNode(as: initial), verified.size == bytes.count, verified.regular,
              verified.owner == geteuid(), verified.mode & 0o7777 == 0o600,
              try contents(output, expected: verified, authorization: authorization) == bytes else { throw incomplete }
        open = false
        guard Darwin.close(output) == 0 else { throw incomplete }
        try authorization.perform {
            guard try entry(fd, active) == verified,
                  renameatx_np(fd, active, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw incomplete }
        }
        active = name
        let staged = try entry(fd, name)
        guard staged.sameNode(as: verified), staged.regular, staged.size == verified.size,
              staged.owner == verified.owner, staged.mode == verified.mode else { throw incomplete }
        accepted = true
        return StagedFile(name: name, identity: staged)
    }

    private static func publish(_ files: [Data], base: URL, authorization: PublicationGuard) throws -> [URL] {
        guard !files.isEmpty, files.allSatisfy({ !$0.isEmpty }) else { throw Problem("没有可写出的内容。") }
        try authorization.perform {}
        let target = try Target(base)
        let batch = files.count > 1
        let folder = base.deletingPathExtension()
        let final = batch ? folder.lastPathComponent : target.name
        guard !final.isEmpty, ![".", ".."].contains(final), !final.contains("/") else { throw location }
        try target.requireAbsent(target.name)
        if batch { try target.requireAbsent(final) }
        let hidden = ".TwinSync-\(UUID().uuidString).part"
        guard try authorization.perform({ mkdirat(target.fd, hidden, 0o700) }) == 0 else { throw location }
        let id = try entry(target.fd, hidden)
        var published = false
        defer {
            if !(batch && published), let info = try? entry(target.fd, hidden), info.sameNode(as: id) {
                unlinkat(target.fd, hidden, AT_REMOVEDIR)
            }
        }
        let fd = openat(target.fd, hidden, directoryFlags)
        guard fd >= 0 else { throw location }
        defer { Darwin.close(fd) }
        guard id.sameNode(as: try descriptor(fd)), id.owner == geteuid(), fchmod(fd, 0o700) == 0,
              try descriptor(fd).privateDirectory else { throw location }
        var staged = [StagedFile]()
        defer {
            if !published {
                for file in staged where (try? entry(fd, file.name)) == file.identity {
                    unlinkat(fd, file.name, 0)
                }
            }
        }
        for (i, data) in files.enumerated() {
            let name = batch ? String(format: "part-%03d.csv", i + 1) : "ready"
            staged.append(try stage(data, name: name, at: fd, authorization: authorization))
        }
        guard fsync(fd) == 0 else { throw incomplete }
        let directory = try descriptor(fd)
        guard directory.privateDirectory else { throw incomplete }
        if batch { try checkMembers(fd, staged) }
        for file in staged {
            try authorization.perform {}
            guard try entry(fd, file.name) == file.identity else { throw incomplete }
        }
        let sourceFD = batch ? target.fd : fd
        let source = batch ? hidden : staged[0].name
        try authorization.perform {
            try target.verify()
            guard try entry(target.fd, hidden) == directory else { throw incomplete }
            if batch { try target.requireAbsent(target.name) }
            else if try entry(fd, source) != staged[0].identity { throw incomplete }
            guard renameatx_np(sourceFD, source, target.fd, final, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? occupied : incomplete
            }
            published = true
        }
        let expected = batch ? directory : staged[0].identity
        guard fsync(target.fd) == 0, let result = try? entry(target.fd, final),
              result.sameNode(as: expected), (try? target.verify()) != nil else {
            throw Problem("已发布文件，但未能确认保存状态。请先核对目标位置并清理任何明文副本，避免重复导出。")
        }
        return batch ? staged.map { folder.appendingPathComponent($0.name) } : [base]
    }
}
