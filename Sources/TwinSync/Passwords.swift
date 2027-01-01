import Foundation
import LocalAuthentication
import AppKit
import SyncCore

struct ImportSummary {
    let report: VaultImportReport
    let resolvedIDs: Set<Int>
    var resolved: Int { resolvedIDs.count }
}

extension VaultItem {
    var label: String { username.isEmpty ? "未填写用户名" : username }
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

    private func requireEditor(_ old: VaultItem?, epoch: UUID) throws {
        try requireAccounts(epoch)
        guard !legacyVault, page == .vault, case let .password(selected, _) = panel, selected?.id == old?.id,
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
        let started = ContinuousClock.now
        context = session
        authenticationStarted = started
        defer {
            if context === session { context = nil; authenticationStarted = nil }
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
              started.duration(to: .now) < .seconds(120), request.map(isCurrent) ?? (fill == nil) else {
            throw Problem("验证已过期，请重新操作。")
        }
    }

    func closeStaleVault(_ reason: String) -> Problem {
        lock()
        credentials = nil
        let problem = Problem(reason + " 已结束密码授权，请刷新账号列表后核对。")
        accountLoadError = problem.description
        error = problem.description
        return problem
    }

    private func reloadAfterChange(epoch: UUID, completed: String) async throws {
        do {
            let (items, index) = try await Task.detached { [vault, localPasswords, passwordDirectory] in
                if localPasswords.exists { try PasswordArchiveMarker(directory: passwordDirectory).record() }
                return (try vault.list(), try localPasswords.loadIndex())
            }.value
            try requireAccounts(epoch)
            guard unlocked, localPasswords.isUnlocked else { throw VaultError.invalidMetadata }
            credentials = items
            reminders = index
            indexReady = true
            if page == .vault { selection.formIntersection(Set(visibleCredentials.map(\.id))) }
        } catch {
            throw closeStaleVault(completed + " 未能刷新账号或回写清单，请勿重复提交。")
        }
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
                try requireAccounts(epoch)
                try await authorizePasswords("将 \(item.origin) 的密码复制到剪贴板")
                try requireVault(epoch)
                guard page == .vault, containsCredential(item) else { return }
                let value = try await Task.detached { [vault] in try vault.password(for: item) }.value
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
        try requireAccounts(epoch)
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
        var failure: String?
        let result = await peek.show(key, current: {
            guard NSApp.isActive, window.isSheet, window.isKeyWindow, NSApp.keyWindow === window else { return false }
            return (try? self.requireViewer(item, epoch: epoch, inspection: inspection)) != nil
        }, authorize: {
            do { try await self.authorizePasswords("显示 \(item.origin) 的登录密码") }
            catch {
                if error is Problem || error is VaultError { failure = error.localizedDescription }
                throw error
            }
        }, read: {
            do {
                try self.requireVault(epoch)
                let value = try await Task.detached { [vault] in try vault.password(for: item) }.value
                try self.requireVault(epoch)
                return value
            } catch VaultError.notFound {
                throw self.closeStaleVault("该账号已变化，未显示密码。")
            } catch {
                if error is Problem || error is VaultError { failure = error.localizedDescription }
                throw error
            }
        })
        if result != nil, let failure { throw Problem(failure) }
        if result == .authorization { throw Problem("未完成身份验证，没有显示密码。") }
        if result == .invalidated { throw Problem("读取失败，请重新核对这个账号。") }
        guard peek.password(for: key) != nil else { throw Problem("查看请求已过期。请回到此窗口重新查看。") }
    }

    func editSecret(_ old: VaultItem?, origin: String, username: String, value: String, epoch: UUID) async throws {
        guard !busy else { throw Problem("请等待当前操作完成。") }
        try requireEditor(old, epoch: epoch)
        let normalized = try Vault.normalizedOrigin(for: origin)
        guard old != nil || !value.isEmpty else { throw Problem("请填写密码。") }
        busy = true
        defer { busy = false }
        try await authorizePasswords(old == nil ? "在本机加密保存新密码" : "更新本机登录记录")
        try requireEditor(old, epoch: epoch)
        try requireVault(epoch)
        let completed = old == nil ? "已新增 1 个本机账号。" : "已更新 1 个本机账号。"
        let selected: VaultItem
        do {
            selected = try await Task.detached { [vault] in
                try vault.withLocalTransaction { view, index in
                    if let old {
                        guard try view.list().contains(where: { $0.id == old.id && $0.sourceKey == old.sourceKey })
                        else { throw VaultError.notFound }
                        let password = try value.isEmpty ? view.password(for: old) : value
                        let item = try view.update(id: old.id, origin: normalized, username: username, password: password)
                        index.change(old, into: item)
                        return item
                    }
                    let item = try view.add(origin: normalized, username: username, password: value)
                    index.recreated(item)
                    return item
                }
            }.value
        } catch is UnconfirmedVaultWrite {
            throw closeStaleVault("保存结果未能确认，请勿重复提交。")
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
        log(.change, old == nil ? "已在本机新增 1 个账号" : "已更新 1 个账号")
        notice(old == nil ? "密码已在这台 Mac 上加密保存。" : "已更新本机记录。请核对浏览器中原有的账号。")
    }

    func deleteAccount(_ item: VaultItem) {
        guard !legacyVault, canPresent, page == .vault, !demo, containsCredential(item) else { return }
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
            guard !legacyVault else { throw Problem("旧库仅供查阅，未执行删除。") }
            try await authorizePasswords("永久删除所选本机密码记录")
            try requireVault(epoch)
            guard page == .vault, containsCredential(item) else { return }
            try await Task.detached { [vault] in
                try vault.withLocalTransaction { view, index in
                    guard try view.list().contains(where: { $0.id == item.id && $0.sourceKey == item.sourceKey })
                    else { throw VaultError.notFound }
                    try view.delete(id: item.id)
                    index.change(item, into: nil)
                }
            }.value
            clearPasteboard()
            try await reloadAfterChange(epoch: epoch, completed: "已永久删除 1 个本机账号。")
            log(.change, "已永久移除本机的 1 个账号")
            notice("本机密码已删除。浏览器内置密码库不会自动删除。")
        } catch is UnconfirmedVaultWrite {
            _ = closeStaleVault("删除结果未能确认，请勿重复提交。")
        } catch VaultError.notFound {
            _ = closeStaleVault("原账号已变化，未执行删除。")
        } catch { if epoch == lockEpoch { self.error = error.localizedDescription } }
    }

    func importPasswords(file: URL, expected: TransferIdentity, preview: VaultImportReport, source: VaultBrowser,
                         skipped: Set<String>, includeRemoved: Bool, choices: [String: Int],
                         upgrade: Bool) async throws -> ImportSummary {
        guard !busy, page == .vault, case .inbound(.password, _, _) = panel,
              legacyVault == upgrade, (preview.accountsOnly || !upgrade), let original = credentials
        else { throw Problem("导入页面已关闭或暂不可用。") }
        let epoch = lockEpoch
        try requireAccounts(epoch)
        busy = true
        defer { busy = false }
        try await authorizePasswords(upgrade ? "以所选的 \(source.title) 文件建立新版加密库" :
                                        "从所选的 \(source.title) 文件导入密码", upgrade: upgrade)
        try requireVault(epoch)
        guard page == .vault, case .inbound(.password, _, _) = panel, legacyVault == upgrade,
              localPasswords.isUnlocked else { throw Problem("导入操作已过期。") }
        let summary: ImportSummary
        do {
            summary = try await Task.detached(priority: .userInitiated) { [vault, localPasswords] in
                let data = try TransferFiles.read(file, limit: Vault.maxCSVBytes, expected: expected)
                if upgrade {
                    let plan = VaultUpgrade(legacy: original, preview: preview)
                    let receipt = try plan.install(from: data, source: source, legacy: vault, into: localPasswords,
                                                   excluding: skipped, choices: choices)
                    return ImportSummary(report: receipt.report, resolvedIDs: receipt.resolved)
                }
                return try vault.withLocalTransaction { view, index in
                    guard skipped == (includeRemoved ? [] : index.excluded(for: source)) else {
                        throw Problem("回写清单中有暂缓的旧账号。请返回并重新预览，尚未写入密码。")
                    }
                    let selected = preview.rows.filter { row in
                        row.canResolve && row.sourceKey.flatMap { choices[$0] } == row.id
                    }
                    guard selected.count == choices.count else { throw VaultError.invalidConflict }
                    let report = try view.importCSV(data, excluding: skipped, confirming: preview)
                    guard report.failed == 0 else { throw Problem("有账号无法保存，已撤销本次导入。") }
                    index.imported(report, from: source)
                    let applied = try view.resolveConflicts(selected, from: data, excluding: skipped)
                    guard applied.count == choices.count else { throw VaultError.invalidConflict }
                    index.resolved(applied, from: source)
                    return ImportSummary(report: report, resolvedIDs: Set(applied.keys))
                }
            }.value
        } catch {
            if error is UnconfirmedVaultWrite || (upgrade && localPasswords.exists) {
                throw closeStaleVault("本机已存在新版库，导入结果需重新核对。请勿重复提交。")
            }
            throw error
        }
        if upgrade {
            vault = Vault(localStore: localPasswords)
            legacyVault = false
        }
        clearPasteboard()
        let message = upgrade ? "新版加密库已建立，旧库保留。" :
            "已新增 \(summary.report.added) 个账号，采用 \(summary.resolved) 条指定记录。"
        try await reloadAfterChange(epoch: epoch, completed: message)
        log(.inbound, "\(source.title) · " + message)
        return summary
    }

    func exportedPasswords(_ ids: Set<String>, target: VaultBrowser) async throws {
        guard unlocked, !legacyVault, let credentials, fill == nil, !ids.isEmpty else {
            let issue = Problem("明文 CSV 已写出，密码授权已结束。请核对并清理文件，手动核对目标浏览器。")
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
        guard !legacyVault, indexReady else { throw Problem("旧库仅供查阅。") }
        do {
            try await Task.detached { [vault, reminders] in
                try vault.withLocalTransaction { _, index in
                    guard index == reminders else { throw Problem("回写清单已变化，请重新核对。") }
                    index = next
                }
            }.value
        } catch is UnconfirmedVaultWrite {
            throw closeStaleVault("回写清单的保存结果未能确认。")
        }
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
        originFilter = accountsReady ? request.origin : ""
        request.session.result(request.request, "已取消填入。")
    }

    func cancelInvalidFill() {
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
                // A browser fill always requires explicit fresh consent. It
                // does not start or extend the ten-minute display session.
                let temporary = !legacyVault && !localPasswords.isUnlocked
                defer { if temporary { localPasswords.lock() } }
                if temporary {
                    let task = Task.detached(priority: .userInitiated) { [localPasswords] in
                        try localPasswords.unlock(until: .now.advanced(by: .seconds(110)))
                        return PrivateIndex()
                    }
                    preparingVault = task
                    defer { if preparingVault == task { preparingVault = nil } }
                    _ = try await task.value
                }
                guard epoch == lockEpoch, isCurrent(request), containsCredential(item) else { return }
                let secret = try await Task.detached { [vault] in try vault.password(for: item) }.value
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
