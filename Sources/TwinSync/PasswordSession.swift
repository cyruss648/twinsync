import AppKit
import Foundation
import SyncCore

/// This marker contains no account information. It prevents a missing v2
/// archive from silently reactivating an older set of Keychain credentials.
struct PasswordArchiveMarker: Sendable {
    private let url: URL
    init(directory: URL) { url = directory.appendingPathComponent("passwords-v2.active") }

    func present() throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1
            else { throw Problem("本机密码库标记异常，已停止切换。") }
            return true
        }
        guard errno == ENOENT else { throw Problem("无法确认本机密码库状态。") }
        return false
    }

    func record() throws {
        if try !present() {
            try Data("TwinSync v2\n".utf8).write(to: url, options: .withoutOverwriting)
        }
    }
}

@MainActor
extension AppModel {
    /// Opening the page and a CSV preview need account attributes only. In
    /// particular do not open encrypted reminders or call LocalAuthentication.
    @discardableResult
    func loadAccountList() async -> Bool {
        guard !demo, !openExample, fatal == nil else { return false }
        if accountsReady { return true }
        accountLoadError = nil
        let epoch = lockEpoch
        let request = loadingAccounts ?? Task.detached(priority: .userInitiated) { [localPasswords, legacySource, passwordDirectory] in
            let local = Vault(localStore: localPasswords)
            let marker = PasswordArchiveMarker(directory: passwordDirectory)
            if localPasswords.exists {
                let items = try local.list()
                // Repair a missing marker after an interrupted first publication.
                try marker.record()
                return (local, items, false)
            }
            guard try !marker.present() else {
                throw Problem("新版密码库文件缺失。为避免显示过期账号，已停止切换，请先恢复新版文件。")
            }
            try Task.checkCancellation()
            let items = try legacySource.list()
            try Task.checkCancellation()
            return items.isEmpty ? (local, [], false) : (legacySource, items, true)
        }
        loadingAccounts = request
        defer { if request == loadingAccounts { loadingAccounts = nil } }
        do {
            let (selected, items, legacy) = try await request.value
            guard !Task.isCancelled, epoch == lockEpoch, !openExample else { return false }
            vault = selected
            legacyVault = legacy
            credentials = items
            return true
        } catch {
            if epoch == lockEpoch { accountLoadError = error.localizedDescription }
            return false
        }
    }

    func openPasswordReviews() async {
        guard canPresent, page == .review, await loadAccountList(), canPresent, page == .review else {
            if let accountLoadError { error = accountLoadError }
            return
        }
        guard !legacyVault else {
            error = "旧库回写清单保留在原处。请在密码库选择完整的来源文件，建立新版加密库。"
            return
        }
        busy = true
        defer { busy = false }
        do { try await authorizePasswords("查看密码回写清单") }
        catch { self.error = error.localizedDescription }
    }

    func authorizePasswords(_ reason: String, storage: Bool = true, upgrade: Bool = false) async throws {
        try await preparePasswordAccess(storage: storage, upgrade: upgrade) {
            #if DEBUG
            if let test = self.passwordAuthenticatorForTesting { return try await test() }
            #endif
            try await self.authorize(reason + "。验证后 10 分钟内可查看、复制或导出密码。")
        }
    }

    /// There is a single authorization deadline for the display and the
    /// storage layer. Viewing a row from the input file needs no vault key.
    func preparePasswordAccess(storage: Bool, upgrade: Bool = false,
                               authenticate: @MainActor () async throws -> Void) async throws {
        let epoch = lockEpoch
        try requireAccounts(epoch)
        guard !passwordAccess.pending, context == nil, !upgrade || legacyVault else {
            throw Problem("请等待当前密码操作完成。")
        }
        if let passwordDeadline, .now >= passwordDeadline {
            endPasswordAccess()
            throw Problem("密码授权已到期，请重新操作。")
        }
        do {
            let limit = try await passwordAccess.require(authenticate: authenticate) { deadline in
                try self.requireAccounts(epoch)
                guard storage && (!self.legacyVault || upgrade) else { return }
                guard !self.localPasswords.isUnlocked || (!self.indexReady && !upgrade) else { return }
                let visible = self.credentials ?? []
                let task = Task.detached(priority: .userInitiated) { [localPasswords, vault] () throws -> PrivateIndex in
                    try Task.checkCancellation()
                    if !localPasswords.isUnlocked { try localPasswords.unlock(until: deadline) }
                    try Task.checkCancellation()
                    if !upgrade {
                        let verified = try vault.list()
                        guard verified.count == visible.count,
                              zip(verified, visible).allSatisfy({ $0.id == $1.id && $0.sourceKey == $1.sourceKey })
                        else { throw VaultError.notFound }
                    }
                    return try localPasswords.loadIndex()
                }
                self.preparingVault = task
                defer { if self.preparingVault == task { self.preparingVault = nil } }
                let index = try await task.value
                try self.requireAccounts(epoch)
                guard self.localPasswords.isUnlocked else { throw Problem("密码访问已过期。") }
                if !upgrade {
                    self.reminders = index
                    self.indexReady = true
                }
            }
            try requireAccounts(epoch)
            if passwordDeadline != limit {
                passwordPublication.cancel()
                passwordPublication = PublicationGuard(until: limit)
                passwordDeadline = limit
                expiryTask?.cancel()
                expiryTask = Task { [weak self] in
                    do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
                    guard let self, self.passwordDeadline == limit else { return }
                    self.endPasswordAccess()
                }
            }
        } catch {
            if epoch == lockEpoch {
                revokePasswordGrant()
                if error as? VaultError == .notFound {
                    throw closeStaleVault("授权后发现账号列表已变化。")
                }
            }
            throw error
        }
    }

    func requireAccounts(_ epoch: UUID) throws {
        guard !Task.isCancelled, epoch == lockEpoch, accountsReady, !demo, !openExample, fatal == nil,
              fill == nil else { throw Problem("账号列表或操作已变化，请重新核对。") }
    }

    func requireVault(_ epoch: UUID) throws {
        try requireAccounts(epoch)
        guard unlocked, legacyVault || (indexReady && localPasswords.isUnlocked) else {
            throw Problem("密码授权已到期，请重新验证。")
        }
    }

    func checkTimeout() {
        cancelInvalidFill()
        if let passwordDeadline, .now >= passwordDeadline { endPasswordAccess() }
        if let started = authenticationStarted, started.duration(to: .now) >= .seconds(120) {
            context?.invalidate()
        }
    }

    private func revokePasswordGrant() {
        passwordAccess.revoke()
        expiryTask?.cancel()
        expiryTask = nil
        preparingVault?.cancel()
        preparingVault = nil
        localPasswords.lock()
        passwordPublication.cancel()
        passwordDeadline = nil
        indexReady = false
        reminders = PrivateIndex()
        vaultBrowserFilter = nil
        clearPasteboard()
    }

    /// Expiry never extends while an import is busy. Cancelling a password
    /// session must leave an unrelated bookmark export alone.
    func endPasswordAccess(expired: Bool = true) {
        revokePasswordGrant()
        // File transfers discard sensitive choices on expiry themselves.
        // Keep a completed export's location and plaintext cleanup instructions.
        switch panel {
        case .password, .inspectPassword:
            panel = nil
            if expired { notice("密码授权已结束。再次查看时需要验证。") }
        default: break
        }
        if page == .vault || page == .review { confirmation = nil }
    }

    func lock() {
        context?.invalidate()
        context = nil
        authenticationStarted = nil
        loadingAccounts?.cancel()
        loadingAccounts = nil
        publication.cancel()
        publication = PublicationGuard()
        lockEpoch = UUID()
        endPasswordAccess(expired: false)
        cancelFill()
        originFilter = ""
        if page == .vault || page == .review { selection = []; search = ""; confirmation = nil }
        if panel?.sensitive == true { panel = nil }
    }
}
