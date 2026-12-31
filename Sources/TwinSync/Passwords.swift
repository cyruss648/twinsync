import Foundation
import LocalAuthentication
import AppKit
import SyncCore

struct ImportSummary {
    let report: VaultImportReport
    let resolvedIDs: Set<Int>
    var resolved: Int { resolvedIDs.count }
    let resolutionFailures: Int
}

extension VaultItem {
    var label: String { username.isEmpty ? "未填写用户名" : username }
}

/// A Keychain operation and the encrypted reminder file are separate commits.
/// Mark an uncertain outcome explicitly so a stale sheet cannot retry the edit.
private struct VaultChangeWarning: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

@MainActor
extension AppModel {
    var visibleCredentials: [VaultItem] {
        guard let credentials else { return [] }
        if let fill {
            guard isCurrent(fill) else { return [] }
            return credentials.filter { $0.origin == fill.origin }
        }
        return credentials.filter { item in
            (originFilter.isEmpty || item.origin == originFilter) &&
            (vaultBrowserFilter.map { reminders.origins[item.sourceKey]?.contains($0) == true } ?? true) &&
            (search.isEmpty || item.origin.localizedCaseInsensitiveContains(search)
             || item.username.localizedCaseInsensitiveContains(search))
        }
    }

    private func isCurrent(_ request: CredentialRequest) -> Bool {
        guard let active = fill, page == .vault, panel == nil, !demo, !openExample, fatal == nil,
              active.session === request.session, active.request == request.request,
              active.origin == request.origin, active.expires == request.expires, Date() < request.expires,
              UUID(uuidString: request.request) != nil, request.session.paired, !request.session.closed,
              installed.contains(request.session.side), pairedSession(request.session.side) === request.session,
              (try? Vault.normalizedSecureOrigin(for: request.origin)) == request.origin else { return false }
        return true
    }

    private func containsCredential(_ item: VaultItem) -> Bool {
        credentials?.contains {
            $0.id == item.id && $0.origin == item.origin && $0.username.utf8.elementsEqual(item.username.utf8)
        } == true
    }

    private func requireVault(_ epoch: UUID) throws {
        guard !Task.isCancelled, epoch == lockEpoch, unlocked, !demo, !openExample, fatal == nil,
              fill == nil else { throw Problem("密码库已锁定或操作已过期，请重新解锁并核对。") }
    }

    private func requireEditor(_ old: VaultItem?, epoch: UUID) throws {
        try requireVault(epoch)
        guard page == .vault, case let .password(selected, _) = panel, selected?.id == old?.id,
              old.map(containsCredential) ?? true else { throw Problem("编辑的账号已变化，请重新选择。") }
    }

    func authorize(_ reason: String, filling request: CredentialRequest? = nil) async throws {
        guard !Task.isCancelled, !demo, !openExample, fatal == nil, context == nil,
              request.map(isCurrent) ?? (fill == nil) else { throw Problem("身份验证暂不可用，请稍后再试。") }
        let session = LAContext()
        var failure: NSError?
        guard session.canEvaluatePolicy(.deviceOwnerAuthentication, error: &failure) else {
            throw Problem("系统无法验证身份。请先设置这台 Mac 的登录密码或触控 ID。")
        }
        let generation = lockEpoch
        let started = Date()
        context = session
        lastUse = started
        defer {
            if context === session { context = nil }
            session.invalidate()
        }
        let ok: Bool
        do {
            // CUA, Finder and launch services can open the app without making
            // it the active application. Activate it before presenting the
            // macOS authentication sheet so the user can actually see and
            // complete the one verification request.
            NSApp.activate(ignoringOtherApps: true)
            ok = try await session.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch { throw Problem("验证未完成，已取消操作。") }
        guard ok, !Task.isCancelled, generation == lockEpoch, context === session,
              Date().timeIntervalSince(started) < 120, request.map(isCurrent) ?? (fill == nil) else {
            throw Problem("验证已过期，请重新操作。")
        }
        lastUse = Date()
    }

    func unlock() async -> Bool {
        guard !busy, !demo, !openExample, context == nil, panel == nil else { return false }
        if unlocked { return true }
        let request = fill, epoch = lockEpoch, area = page
        busy = true
        defer { busy = false; cancelInvalidFill() }
        do {
            let reason = request.map { "解锁双栖密码库，选择用于 \($0.origin) 的账号" } ?? "解锁双栖密码库，查看你在本机保存的账号"
            try await authorize(reason, filling: request)
            guard area == page else { return false }
            try await loadAccounts(epoch: epoch, request: request, area: area)
            return true
        } catch {
            if epoch == lockEpoch, area == page, request?.request == fill?.request {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    private func loadAccounts(epoch: UUID, request: CredentialRequest? = nil, area: Area? = nil) async throws {
        let (items, index) = try await Task.detached(priority: .userInitiated) { [vault, privateFile] in
            let items = try vault.list()
            let metadata = try privateFile?.load() ?? PrivateIndex()
            return (items, metadata)
        }.value
        guard !Task.isCancelled, epoch == lockEpoch, area == nil || area == page,
              request.map(isCurrent) ?? (fill == nil) else { throw Problem("密码库已上锁或当前请求已取消。") }
        credentials = items
        reminders = index
        if page == .vault { selection.formIntersection(Set(visibleCredentials.map(\.id))) }
        lastUse = Date()
    }

    private func closeStaleVault(_ reason: String) -> Problem {
        lock()
        let problem = Problem(reason + " 密码库已锁定，请重新解锁并核对，避免重复操作。")
        error = problem.description
        return problem
    }

    private func reloadAfterChange(epoch: UUID, completed: String) async throws {
        guard epoch == lockEpoch, unlocked else { throw closeStaleVault(completed) }
        do { try await loadAccounts(epoch: epoch) }
        catch { throw closeStaleVault(completed + " 未能刷新账号和回写清单。") }
    }

    func touch() {
        if unlocked { lastUse = Date() }
    }
    func checkTimeout() {
        cancelInvalidFill()
        // Keep the authenticated session alive while an import or export is
        // reading and writing the vault. The operation owns its busy state and
        // will release it before the next timeout check.
        guard !busy else { return }
        if (unlocked || context != nil) && Date().timeIntervalSince(lastUse) >= 120 { lock() }
    }
    func lock() {
        context?.invalidate()
        context = nil
        publication.cancel()
        publication = PublicationGuard()
        lockEpoch = UUID()
        credentials = nil
        reminders = PrivateIndex()
        cancelFill()
        originFilter = ""
        vaultBrowserFilter = nil
        if page == .vault || page == .review { selection = []; search = ""; confirmation = nil }
        if panel?.sensitive == true { panel = nil }
        clearPasteboard()
    }
    func clearPasteboard() {
        guard let count = copiedChangeCount else { return }
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount == count { pasteboard.clearContents() }
        copiedChangeCount = nil
    }
    func schedulePasteboardCleanup(_ change: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            if self?.copiedChangeCount == change { self?.clearPasteboard() }
        }
    }

    func copySecret(_ item: VaultItem) {
        guard canPresent, page == .vault, !demo, containsCredential(item) else { return }
        let epoch = lockEpoch
        busy = true
        Task {
            defer { busy = false }
            do {
                try requireVault(epoch)
                try await authorize("将 \(item.origin) 的密码复制到剪贴板")
                try requireVault(epoch)
                guard page == .vault, containsCredential(item) else { return }
                let value = try await Task.detached { [vault] in try vault.password(for: item.id) }.value
                try requireVault(epoch)
                guard page == .vault, containsCredential(item) else { return }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let element = NSPasteboardItem()
                element.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                element.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
                element.setString(value, forType: .string)
                guard pasteboard.writeObjects([element]) else { throw Problem("无法复制到剪贴板。") }
                let change = pasteboard.changeCount
                copiedChangeCount = change
                schedulePasteboardCleanup(change)
                notice("密码已复制。30 秒后将清除未改变的剪贴板内容。")
            } catch VaultError.notFound {
                _ = closeStaleVault("该账号已变化，没有复制密码。")
            } catch { if epoch == lockEpoch { self.error = error.localizedDescription } }
        }
    }

    func requireViewer(_ item: VaultItem, epoch: UUID, inspection: UUID?) throws {
        guard let inspection else { return try requireEditor(item, epoch: epoch) }
        try requireVault(epoch)
        guard page == .vault, case let .inspectPassword(selected, session) = panel, session == inspection,
              selected.id == item.id, selected.sourceKey == item.sourceKey, containsCredential(item),
              visibleCredentials.contains(where: { $0.id == item.id }) else {
            throw Problem("账号或查看窗口已变化，请重新选择。")
        }
    }

    func revealSecret(_ item: VaultItem, epoch: UUID, inspection: UUID? = nil,
                      window: NSWindow, using peek: SavedPasswordPeek) async throws {
        guard !busy, !peek.pending else { throw Problem("请等待当前操作完成。") }
        try requireViewer(item, epoch: epoch, inspection: inspection)
        busy = true
        defer { busy = false }
        let key = SavedPasswordContext(accountID: item.id, epoch: epoch, inspection: inspection)
        let result = await peek.show(key, current: {
            guard NSApp.isActive, window.isSheet, window.isKeyWindow, NSApp.keyWindow === window else { return false }
            return (try? self.requireViewer(item, epoch: epoch, inspection: inspection)) != nil
        }, authorize: {
            try await self.authorize("显示 \(item.origin) 的登录密码")
        }, read: {
            do {
                return try await Task.detached { [vault] in try vault.password(for: item.id) }.value
            } catch VaultError.notFound {
                throw self.closeStaleVault("该账号已变化，未显示密码。")
            }
        })
        if result == .authorization { throw Problem("未完成身份验证，没有显示密码。") }
        if result == .invalidated { throw Problem("读取失败，请重新核对这个账号。") }
        guard peek.password(for: key) != nil else { throw Problem("查看请求已过期。请回到此窗口重新验证。") }
    }

    func editSecret(_ old: VaultItem?, origin: String, username: String, value: String, epoch: UUID) async throws {
        guard !busy else { throw Problem("请等待当前操作完成。") }
        try requireEditor(old, epoch: epoch)
        let normalized = try Vault.normalizedOrigin(for: origin)
        guard old != nil || !value.isEmpty else { throw Problem("请填写密码。") }
        busy = true
        defer { busy = false }
        try await authorize(old == nil ? "将 \(normalized) 的密码存入钥匙串" : "更新 \(normalized) 的登录记录")
        try requireEditor(old, epoch: epoch)
        let before = reminders
        let completed = old == nil ? "已新增 1 个本机账号。" : "已更新 1 个本机账号。"
        let selected: VaultItem
        do {
            selected = try await Task.detached { [vault, privateFile] in
                var after = before
                let item: VaultItem
                if let old {
                    let password = try value.isEmpty ? vault.password(for: old.id) : value
                    try await self.requireEditor(old, epoch: epoch)
                    item = try vault.update(id: old.id, origin: normalized, username: username, password: password)
                    after.change(old, into: item)
                } else {
                    try await self.requireEditor(nil, epoch: epoch)
                    item = try vault.add(origin: normalized, username: username, password: value)
                    after.recreated(item)
                }
                if after != before {
                    do { try privateFile?.save(after) }
                    catch { throw VaultChangeWarning(completed + " 未能确认回写清单已保存。") }
                }
                return item
            }.value
        } catch let warning as VaultChangeWarning {
            throw closeStaleVault(warning.message)
        } catch VaultError.notFound {
            throw closeStaleVault("原账号已变化，本次修改未写入。")
        }
        clearPasteboard()
        try await reloadAfterChange(epoch: epoch, completed: completed)
        if page == .vault {
            selection = [selected.id]
            search = ""
            if !originFilter.isEmpty, originFilter != selected.origin { originFilter = "" }
            if let filter = vaultBrowserFilter, reminders.origins[selected.sourceKey]?.contains(filter) != true {
                vaultBrowserFilter = nil
            }
        }
        log(.change, old == nil ? "已在钥匙串新增 1 个账号" : "已更新 1 个账号")
        notice(old == nil ? "密码已存入这台 Mac 的钥匙串。" : "已更新本机记录。请核对浏览器中原有的账号。")
    }

    func deleteAccount(_ item: VaultItem) {
        guard canPresent, page == .vault, !demo, containsCredential(item) else { return }
        let epoch = lockEpoch
        let title = item.username.isEmpty ? item.origin : item.username
        confirmation = Confirmation(title: "从本机密码库删除“\(title)”？",
                                    message: "\(item.origin)\n本机这份密码会永久移除，无法从最近删除找回。浏览器中的副本需另行核对。", action: "永久删除") { [weak self] in
            Task { await self?.removeSecret(item, epoch: epoch) }
        }
    }
    private func removeSecret(_ item: VaultItem, epoch: UUID) async {
        guard !busy, page == .vault, fill == nil, panel == nil, epoch == lockEpoch, containsCredential(item) else { return }
        busy = true
        defer { busy = false }
        do {
            try await authorize("永久删除 \(item.origin) 的本机密码记录")
            try requireVault(epoch)
            guard page == .vault, containsCredential(item) else { return }
            let before = reminders
            try await Task.detached { [vault, privateFile] in
                var after = before
                after.change(item, into: nil)
                if after != before {
                    do { try privateFile?.save(after) }
                    catch { throw VaultChangeWarning("未能确认回写清单已保存，尚未删除账号。") }
                }
                do {
                    try await self.requireVault(epoch)
                    try vault.delete(id: item.id)
                } catch {
                    if after != before {
                        do { try privateFile?.save(before) }
                        catch { throw VaultChangeWarning("删除没有完成，也未能还原回写清单。") }
                    }
                    throw error
                }
            }.value
            clearPasteboard()
            try await reloadAfterChange(epoch: epoch, completed: "已永久删除 1 个本机账号。")
            log(.change, "已永久移除本机的 1 个账号")
            notice("本机密码已删除。浏览器内置密码库不会自动删除。")
        } catch let warning as VaultChangeWarning {
            _ = closeStaleVault(warning.message)
        } catch VaultError.notFound {
            _ = closeStaleVault("原账号已变化，未执行删除。")
        } catch { if epoch == lockEpoch { self.error = error.localizedDescription } }
    }

    func importPasswords(data: Data, preview: VaultImportReport, source: VaultBrowser, skipped: Set<String>,
                         conflicts: [VaultImportRow]) async throws -> ImportSummary {
        guard !busy, page == .vault, case .inbound(.password, _, _) = panel else { throw Problem("导入页面已关闭或暂不可用。") }
        let epoch = lockEpoch
        try requireVault(epoch)
        busy = true
        defer { busy = false }
        try await authorize("从你选择的 \(source.title) 文件导入密码" + (conflicts.isEmpty ? "" : "，采用 \(conflicts.count) 条指定的冲突记录"))
        try requireVault(epoch)
        let metadata = reminders
        let summary: ImportSummary
        do {
            summary = try await Task.detached(priority: .userInitiated) { [vault, privateFile] in
                try await self.requireVault(epoch)
                var updated = metadata
                let report = try vault.importCSV(data, excluding: skipped, confirming: preview)
                updated.imported(report, from: source)
                var completed = Set<Int>()
                if report.failed == 0 && !conflicts.isEmpty, (try? await self.requireVault(epoch)) != nil {
                    let current = Dictionary(uniqueKeysWithValues: report.rows.map { ($0.id, $0) })
                    let eligible = conflicts.filter { row in
                        guard let now = current[row.id] else { return false }
                        return now.canResolve && now.sourceKey == row.sourceKey && now.vaultID == row.vaultID
                    }
                    let applied = (try? vault.resolveConflicts(eligible, from: data, excluding: skipped)) ?? [:]
                    updated.resolved(applied, from: source)
                    completed = Set(applied.keys)
                }
                if updated != metadata {
                    do { try privateFile?.save(updated) }
                    catch {
                        throw VaultChangeWarning("已新增 \(report.added) 个账号，采用 \(completed.count) 条冲突记录。未能确认来源清单已保存。")
                    }
                }
                return ImportSummary(report: report, resolvedIDs: completed, resolutionFailures: conflicts.count - completed.count)
            }.value
        } catch let warning as VaultChangeWarning { throw closeStaleVault(warning.message) }
        if summary.report.added + summary.resolved > 0 { clearPasteboard() }
        try await reloadAfterChange(epoch: epoch, completed: "已新增 \(summary.report.added) 个账号，采用 \(summary.resolved) 条冲突记录。")
        log(.inbound, "从 \(source.title) 导入了 \(summary.report.added) 个账号，采用 \(summary.resolved) 条冲突记录")
        return summary
    }

    func exportedPasswords(_ ids: Set<String>, target: VaultBrowser) async throws {
        guard let credentials, fill == nil, !ids.isEmpty else {
            let issue = Problem("明文 CSV 已写出，密码库已锁定。请核对并清理文件，手动核对目标浏览器。")
            error = issue.description
            throw issue
        }
        var next = reminders
        let exported = credentials.filter { ids.contains($0.id) }
        guard exported.count == ids.count else { throw Problem("CSV 已生成，账号已变化，来源清单未更新。") }
        for item in exported { next.record(item, target: target) }
        do { try await updatePrivate(next) }
        catch {
            let issue = Problem("明文 CSV 已生成，未能确认来源清单已保存。请核对并清理文件，再检查目标浏览器。")
            if !unlocked { self.error = issue.description }
            throw issue
        }
        log(.outbound, "为 \(target.title) 导出 \(ids.count) 个账号，待浏览器导入")
    }

    private func updatePrivate(_ next: PrivateIndex) async throws {
        let epoch = lockEpoch
        try requireVault(epoch)
        try await Task.detached { [privateFile] in try privateFile?.save(next) }.value
        try requireVault(epoch)
        reminders = next
    }

    func complete(_ row: ReviewItem, password: Bool) {
        guard !busy, fill == nil, page == .review, context == nil else { return }
        let epoch = lockEpoch
        busy = true
        Task {
            defer { busy = false }
            do {
                if password {
                    try requireVault(epoch)
                    guard reminders.tasks.contains(where: { $0.id == row.id }) else { return }
                    var next = reminders
                    next.acknowledge([row.id])
                    try await updatePrivate(next)
                } else {
                    guard state.catalogue.reviews.contains(where: { $0.id == row.id }) else { return }
                    try change(.change, "已核对 \(row.target.title) 的 1 条书签变更") { $0.acknowledge([row.id]) }
                }
                notice("已标记为核对完成。")
            } catch { if epoch == lockEpoch { self.error = error.localizedDescription } }
        }
    }

    func cancelFill() {
        guard let request = fill else { return }
        fill = nil
        context?.invalidate()
        context = nil
        selection = []
        search = ""
        vaultBrowserFilter = nil
        originFilter = unlocked ? request.origin : ""
        request.session.result(request.request, "已取消填入。")
    }

    private func cancelInvalidFill() {
        if let fill, !isCurrent(fill) { cancelFill() }
    }

    func sendCredential(_ item: VaultItem, for request: CredentialRequest) {
        cancelInvalidFill()
        guard !busy, context == nil, isCurrent(request), item.origin == request.origin,
              containsCredential(item) else { return }
        let epoch = lockEpoch
        busy = true
        Task {
            defer { busy = false; cancelInvalidFill() }
            do {
                guard epoch == lockEpoch, isCurrent(request), containsCredential(item) else { return }
                try await authorize("向 \(request.session.side.title) 的 \(request.origin) 填入所选账号", filling: request)
                guard epoch == lockEpoch, isCurrent(request), containsCredential(item) else { return }
                let secret = try await Task.detached { [vault] in try vault.password(for: item.id) }.value
                guard epoch == lockEpoch, isCurrent(request), containsCredential(item) else { return }
                try request.session.fill(request.request, item: item, password: secret)
                fill = nil
                originFilter = request.origin
                selection = []
                notice("已发回本次请求，等待浏览器确认。")
            } catch {
                guard epoch == lockEpoch, fill?.session === request.session, fill?.request == request.request else { return }
                cancelFill()
                if error as? VaultError == .notFound { _ = closeStaleVault("账号已变化，未填入密码。") }
                else { self.error = error.localizedDescription }
            }
        }
    }
}
