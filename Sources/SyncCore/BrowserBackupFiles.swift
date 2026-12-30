import Foundation
import Darwin

/// Pin the private directory by descriptor. Every file name below is constructed
/// from a UUID. No user-supplied alias, file name or browser name enters a path.
final class BrowserBackupFiles {
    private static let subdirectory = "BrowserBackups"
    private static let suffix = ".tsbackup"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private static let directoryError = Problem("本机备份目录不可用，请检查目录所有者、权限及符号链接。")
    private static let fileError = Problem("备份文件不存在、权限异常或内容不完整，已停止操作。")
    private let fd: Int32

    init?(directory: URL, create: Bool) throws {
        guard directory.isFileURL, directory.host?.isEmpty != false, !directory.path.utf8.contains(0)
        else { throw Self.directoryError }
        let parent = Darwin.open(directory.path, Self.directoryFlags)
        if !create && parent < 0 && errno == ENOENT { return nil }
        guard parent >= 0 else { throw Self.directoryError }
        defer { Darwin.close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw Self.directoryError }
        if create {
            if mkdirat(parent, Self.subdirectory, 0o700) == 0 {
                guard fsync(parent) == 0 else { throw Self.directoryError }
            } else if errno != EEXIST { throw Self.directoryError }
        }
        let opened = openat(parent, Self.subdirectory, Self.directoryFlags)
        if !create && opened < 0 && errno == ENOENT { return nil }
        guard opened >= 0 else { throw Self.directoryError }
        guard fstat(opened, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            Darwin.close(opened)
            throw Self.directoryError
        }
        fd = opened
    }

    deinit { Darwin.close(fd) }

    private func name(_ id: UUID) -> String { id.uuidString + Self.suffix }

    func entries() throws -> (ids: [UUID], malformed: Int) {
        let reader = openat(fd, ".", Self.directoryFlags)
        guard reader >= 0 else { throw Self.directoryError }
        guard let directory = fdopendir(reader) else {
            Darwin.close(reader)
            throw Self.directoryError
        }
        defer { closedir(directory) }
        var result: [UUID] = []
        var malformed = 0
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw Self.directoryError }
                return (result.sorted { $0.uuidString < $1.uuidString }, malformed)
            }
            let count = Int(entry.pointee.d_namlen)
            let file = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(count), as: UTF8.self)
            }
            guard file.lowercased().hasSuffix(Self.suffix) else { continue }
            guard let id = UUID(uuidString: String(file.dropLast(Self.suffix.count))), name(id) == file else {
                malformed += 1
                continue
            }
            result.append(id)
        }
    }

    private func sameFile(_ file: String, _ original: stat) -> Bool {
        var current = stat()
        return fstatat(fd, file, &current, AT_SYMLINK_NOFOLLOW) == 0
            && current.st_dev == original.st_dev && current.st_ino == original.st_ino
    }

    private func load(_ id: UUID) throws -> (Data, stat) {
        let file = name(id)
        let input = openat(fd, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Self.fileError }
        let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, info.st_size > 0,
              info.st_size <= BrowserBackupArchive.sizeLimit else { throw Self.fileError }
        do {
            let size = Int(info.st_size)
            var bytes = Data()
            bytes.reserveCapacity(size)
            while let chunk = try handle.read(upToCount: min(131_072, size - bytes.count + 1)), !chunk.isEmpty {
                bytes.append(chunk)
                guard bytes.count <= size else { throw Self.fileError }
            }
            guard bytes.count == size, sameFile(file, info) else { throw Self.fileError }
            return (bytes, info)
        } catch { throw Self.fileError }
    }

    func read(_ id: UUID) throws -> Data { try load(id).0 }

    func delete(_ id: UUID, verify: (Data) throws -> Void) throws {
        let (data, info) = try load(id)
        try verify(data)
        let file = name(id)
        guard sameFile(file, info), unlinkat(fd, file, 0) == 0 else {
            throw Problem("无法确认或删除这一份备份。")
        }
    }

    /// Synchronize the encrypted staging file, publish without replacement, then
    /// require a successful readback of that exact inode. Roll back this file only.
    func write(_ data: Data, id: UUID, verify: () throws -> Void) throws {
        let final = name(id)
        var active = ".\(id.uuidString).part"
        let output = openat(fd, active, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Problem("无法新建备份文件，已停止回写。") }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        var original = stat()
        guard fstat(output, &original) == 0 else {
            try? handle.close()
            throw Self.fileError
        }
        var accepted = false
        defer {
            if !accepted, sameFile(active, original) { unlinkat(fd, active, 0) }
        }
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard sameFile(active, original),
                  renameatx_np(fd, active, fd, final, UInt32(RENAME_EXCL)) == 0 else { throw Self.fileError }
            active = final
            guard fsync(fd) == 0, sameFile(final, original) else { throw Self.fileError }
            try verify()
            guard sameFile(final, original) else { throw Self.fileError }
            accepted = true
        } catch {
            try? handle.close()
            throw Problem("备份未完整保存或未通过回读核验，已停止回写。请检查本机文件权限和剩余空间。")
        }
    }
}
