import Foundation

/// A delivery is authorized by a newly created archive, never by a historical ID.
/// Tickets are process-local, target-specific and single use. An uncertain result
/// consumes the ticket too. The next operation requires a new capture.
public final class BackupTicket: @unchecked Sendable {
    public let backup: BrowserBackup
    public let passwordComparison: ExportComparison?
    private enum Verification {
        case archive(BrowserBackupStore)
        case passwords(BrowserBackupStore.PasswordProof)
    }
    private let verification: Verification
    private let directSnapshot: Snapshot?
    private let lock = NSLock()
    private var used = false
    public var available: Bool { lock.withLock { !used } }
    private init(backup: BrowserBackup, verification: Verification, directSnapshot: Snapshot?,
                 passwordComparison: ExportComparison? = nil) {
        self.backup = backup
        self.verification = verification
        self.directSnapshot = directSnapshot
        self.passwordComparison = passwordComparison
    }
    public static func prepare(_ store: BrowserBackupStore, target: VaultBrowser, profile: String?,
                               purpose: BrowserBackupPurpose, bookmarks: BrowserBackupInput,
                               passwords: BrowserBackupInput, directSnapshot: Snapshot? = nil,
                               passwordSelection: (ids: Set<String>, store: LocalVaultStore)? = nil) throws -> BackupTicket {
        if let passwordSelection {
            guard purpose == .passwords, !passwordSelection.ids.isEmpty, passwordSelection.store.isUnlocked else {
                throw Problem("请先验证密码访问权限并选择需要导出的账号。")
            }
        }
        if purpose == .direct {
            guard let directSnapshot, let profile, UUID(uuidString: profile) != nil,
                  target == .chrome || target == .zen else { throw Problem("缺少直连配置的完整编号或当前快照。") }
            try BackupCoverage.verify(bookmarks: bookmarks, covers: directSnapshot)
        } else if directSnapshot != nil {
            throw Problem("直连快照与当前操作不匹配。")
        }
        let verified = try store.createVerified(target: target, profile: profile, purpose: purpose,
                                                bookmarks: bookmarks, passwords: passwords)
        let backup = verified.contents.metadata
        guard let proof = verified.proof else {
            return BackupTicket(backup: backup, verification: .archive(store), directSnapshot: directSnapshot)
        }
        // Compare only the originals just authenticated and read back. The
        // ticket keeps the result (counts and IDs), never the local vault.
        let comparison = try passwordSelection.map { selection in
            do {
                guard selection.store.isUnlocked else { throw Problem("密码授权已到期。") }
                let result = try ExportComparison.passwords(selection.ids, vault: Vault(localStore: selection.store),
                                                            backup: verified.contents)
                guard selection.store.isUnlocked else { throw Problem("密码授权已到期。") }
                return result
            } catch {
                throw Problem("加密备份已保留，未放行本次导出。" + error.localizedDescription)
            }
        }
        return BackupTicket(backup: backup, verification: .passwords(proof), directSnapshot: nil,
                            passwordComparison: comparison)
    }
    private func consume(target: VaultBrowser, purpose: BrowserBackupPurpose) throws {
        try lock.withLock {
            guard !used, backup.target == target, backup.purpose == purpose else {
                throw Problem("备份不匹配或已使用。请为本次操作重新备份目标浏览器。")
            }
            used = true
        }
        // Don't hold the UI's availability lock during Keychain or disk access.
        switch verification {
        case .passwords(let proof):
            try proof.verify(backup)
        case .archive(let store):
            guard try store.read(backup.id).metadata == backup else {
                throw Problem("备份无法验证，已取消写回。")
            }
        }
    }
    public func consumeDirect(side: Side, instance: String, expected: Snapshot) throws {
        guard instance == backup.profile, let directSnapshot, directSnapshot == expected else {
            throw Problem("备份所属的浏览器配置或书签快照有变化，请重新核对并备份。")
        }
        try consume(target: side.browser, purpose: .direct)
    }

    public func exportBookmarks(_ data: Data, for target: VaultBrowser, to url: URL, authorization: PublicationGuard? = nil) throws {
        guard ["html", "htm"].contains(url.pathExtension.lowercased()) else { throw Problem("请使用 HTML 文件名。") }
        try consume(target: target, purpose: .bookmarks)
        try TransferFiles.writeNew(data, to: url, authorization: authorization)
    }

    public func exportPasswords(_ files: [Data], for target: VaultBrowser, to url: URL, authorization: PublicationGuard? = nil) throws -> [URL] {
        try consume(target: target, purpose: .passwords)
        return try TransferFiles.writeCSV(files, base: url, authorization: authorization)
    }
    public func recover(_ previous: BrowserBackup, passwords: Bool, to url: URL, authorization: PublicationGuard? = nil) throws {
        guard case let .archive(store) = verification, backup.purpose == .restore,
              previous.target == backup.target, previous.profile == backup.profile, previous.id != backup.id, previous.date <= backup.date else {
            throw Problem("请选择此目标浏览器的另一份历史备份。")
        }
        let original = try store.read(previous.id)
        guard original.metadata == previous, let data = passwords ? original.passwords : original.bookmarks,
              (passwords ? ["csv"] : ["html", "htm"]).contains(url.pathExtension.lowercased()) else {
            throw Problem("快照中没有此类原始文件，或目标文件类型不符。")
        }
        try consume(target: previous.target, purpose: .restore)
        try TransferFiles.writeNew(data, to: url, authorization: authorization)
    }
}

/// A user-started, non-recursive receiving folder. No global Downloads access.
/// Detection never reads file contents, which are read only after confirmation.
public final class TransferInbox: @unchecked Sendable {
    public let url: URL
    private let rootID: (dev_t, ino_t)
    public init(parent: URL) throws {
        var url = parent.appendingPathComponent("Receipt-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(url.path, 0o700) == 0 else { throw Problem("无法创建本次专用的接收文件夹。") }
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFDIR else {
            throw Problem("无法核对接收文件夹。")
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        self.url = url
        rootID = (st.st_dev, st.st_ino)
    }
    deinit { removeIfEmpty() }
    private var valid: Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_dev == rootID.0 && st.st_ino == rootID.1 &&
            st.st_mode & S_IFMT == S_IFDIR && st.st_uid == getuid() && st.st_mode & 0o077 == 0
    }
    public func matches(extensions: Set<String>) -> [URL] {
        guard valid, let entries = try? FileManager.default.contentsOfDirectory(at: url,
                         includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        return entries.filter { file in
            var st = stat()
            return extensions.contains(file.pathExtension.lowercased()) && lstat(file.path, &st) == 0 &&
                st.st_mode & S_IFMT == S_IFREG && st.st_uid == getuid() && st.st_nlink == 1 && st.st_size > 0
        }
    }
    public func removeVerified(_ file: URL, expected: TransferIdentity, contents: Data) throws {
        guard matches(extensions: [file.pathExtension.lowercased()]).contains(where: {
            $0.standardizedFileURL.path == file.standardizedFileURL.path
        }) else {
            throw Problem("文件已变化，未清理。请在接收文件夹中手动核对。")
        }
        try TransferFiles.removeVerified(file, expected: expected, data: contents)
    }
    public func removeIfEmpty() {
        if valid { _ = rmdir(url.path) }
    }
}

public extension BrowserBackupPurpose {
    var title: String {
        switch self {
        case .bookmarks: return "导出书签前"
        case .passwords: return "导出密码前"
        case .direct: return "书签直连写入前"
        case .restore: return "恢复前"
        }
    }
}
