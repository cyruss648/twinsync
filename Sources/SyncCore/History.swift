import Foundation
import Darwin

public struct Event: Codable, Identifiable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable { case sync, restore, interrupted, setup, change, inbound, outbound }
    public let id: UUID
    public let date: Date
    public let category: Category
    public let message: String
    public init(_ category: Category, _ text: String) {
        self.id = UUID()
        self.date = Date()
        self.category = category
        self.message = text
    }
}

public struct BackupRef: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let chromeCount: Int
    public let zenCount: Int
    public let links: LinkPair
    public let side: Side
    // Missing in older v1 records. No existing snapshot bytes need rewriting.
    private let toBrowserOnly: Bool?
    public var isFirstTransfer: Bool { toBrowserOnly == true }
    public init(snapshots: Snapshots, links: LinkPair, side: Side, toBrowserOnly: Bool = false) {
        self.side = side
        self.toBrowserOnly = toBrowserOnly ? true : nil
        self.id = UUID()
        self.date = Date()
        self.chromeCount = snapshots.chrome.items.count
        self.zenCount = snapshots.zen.items.count
        self.links = links
    }
}

public struct LibraryState: Codable, Equatable {
    public var version = 1
    public var links = LinkPair()
    public var catalogue = Catalogue()
    public var baselines: [String: BookmarkBaseline] = [:]
    public var lastSync: [String: Date] = [:]
    public var interrupted: UUID?
    public var events: [Event] = []
    public var backups: [BackupRef] = []
    public var interruptedFirstTransfer: BackupRef? {
        guard let interrupted else { return nil }
        return backups.first { $0.id == interrupted && $0.isFirstTransfer }
    }
    public init() {}
    public mutating func log(_ category: Event.Category, _ message: String) {
        events.insert(Event(category, message), at: 0)
        events = Array(events.prefix(100))
    }
    public mutating func clearBinding(_ side: Side) {
        links[side] = nil
        baselines[side.rawValue] = nil
        lastSync[side.rawValue] = nil
    }
}

public final class LibraryStore {
    public let directory: URL
    private let file: URL
    private let lock: Int32
    public init(directory: URL = Identity.directory) throws {
        self.directory = directory
        file = directory.appendingPathComponent("state.json")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, chmod(directory.path, 0o700) == 0 else {
            throw Problem("双栖的本机目录不可用，请检查文件权限。")
        }
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        let fd = Darwin.open(directory.appendingPathComponent("session.lock").path,
                             O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("无法锁定本机状态。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Problem("已有一份双栖在运行。请回到该窗口。")
        }
        lock = fd
    }
    deinit {
        flock(lock, LOCK_UN)
        close(lock)
    }
    public func load() throws -> LibraryState {
        let state: LibraryState
        do {
            if try !regularFileExists(file) { return LibraryState() }
            state = try JSONDecoder().decode(LibraryState.self, from: TransferFiles.read(file, limit: Int.max))
        } catch { throw Problem("同步状态无法读取。为避免误删，已保留原文件并停用同步。") }
        guard state.version == 1 else { throw Problem("同步状态版本不兼容，请使用匹配的双栖版本。") }
        try state.catalogue.validate()
        return state
    }
    public func save(_ state: LibraryState) throws { try write(state, to: file) }

    public func begin(_ snapshots: Snapshots, state: LibraryState, side: Side,
                      toBrowserOnly: Bool = false) throws -> LibraryState {
        guard state.interruptedFirstTransfer == nil,
              !toBrowserOnly || (state.interrupted == nil && state.baselines[side.rawValue] == nil) else {
            throw Problem("单向补齐无法与其他同步共用恢复快照。请先处理未完成的操作。")
        }
        let ref = BackupRef(snapshots: snapshots, links: state.links, side: side, toBrowserOnly: toBrowserOnly)
        let url = backupURL(ref)
        try write(snapshots, to: url)
        var next = state
        next.interrupted = state.interrupted ?? ref.id
        next.backups.insert(ref, at: 0)
        let stale = next.backups.dropFirst(8).filter { $0.id != next.interrupted }
        let staleIDs = Set(stale.map(\.id))
        next.backups.removeAll { staleIDs.contains($0.id) }
        do { try save(next) }
        catch {
            try? removeSnapshot(url)
            throw error
        }
        for ref in stale { try? removeSnapshot(backupURL(ref)) }
        return next
    }
    public func readBackup(_ ref: BackupRef) throws -> Snapshots {
        do {
            let url = backupURL(ref)
            guard try regularFileExists(url) else { throw Problem("快照不存在。") }
            return try JSONDecoder().decode(Snapshots.self, from: TransferFiles.read(url, limit: Int.max))
        } catch { throw Problem("这份快照已丢失或无法读取。当前书签未更改。") }
    }
    public func removeHistory(from state: LibraryState) throws -> LibraryState {
        guard state.interrupted == nil else { throw Problem("请先处理未完成的同步，保留恢复用快照。") }
        var next = state
        next.events = []
        // Remove only the named snapshot files. Never touch the current baseline.
        let urls = state.backups.map(backupURL)
        for url in urls { _ = try regularFileExists(url) }
        for url in urls { try removeSnapshot(url) }
        next.backups = []
        try save(next)
        return next
    }
    private func backupURL(_ ref: BackupRef) -> URL {
        directory.appendingPathComponent("before-\(ref.id.uuidString).json")
    }
    private func regularFileExists(_ url: URL) throws -> Bool {
        var info = stat()
        let status = lstat(url.path, &info)
        if status != 0 && errno == ENOENT { return false }
        guard status == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG else {
            throw Problem("快照文件类型或权限已变化。已停止清理，请检查备份目录。")
        }
        return true
    }
    private func removeSnapshot(_ url: URL) throws {
        guard try regularFileExists(url) else { return }
        // unlink will never recursively remove a directory, even if the file
        // was replaced after lstat.
        guard unlink(url.path) == 0 || errno == ENOENT else {
            throw Problem("无法清除这份快照，请检查文件权限。")
        }
    }
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try JSONEncoder().encode(value)
        let temp = directory.appendingPathComponent("write-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("本机文件不可写，已停止同步。") }
        defer { close(fd); unlink(temp.path) }
        try data.withUnsafeBytes { buffer in
            var at = 0
            while at < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + at, buffer.count - at)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Problem("本机存储空间不足或不可写，已停止同步。") }
                at += n
            }
        }
        guard fsync(fd) == 0, rename(temp.path, url.path) == 0 else {
            throw Problem("无法持久保存本机状态，已停止同步。")
        }
        let dir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dir >= 0 { _ = fsync(dir); close(dir) }
    }
}
