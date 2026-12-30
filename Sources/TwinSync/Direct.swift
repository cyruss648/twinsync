import Foundation
import AppKit
import SyncCore

struct DirectPlan {
    let side: Side
    let link: BrowserLink
    let session: UUID
    let revision: UUID
    let authorization: UUID
    let initial: Snapshots
    let backup: Snapshot?
    let clients: Clients
    var plan: BookmarkPlan
    var answers: [String: Side] = [:]
    let recovery: Bool
    var modifiesBrowser: Bool { plan.operations.contains { $0.side == side } }
    var projectedLibrary: Snapshot { side == .chrome ? plan.zen : plan.chrome }
    var label: String { backup != nil ? "补回快照" : recovery ? "中断后合并" : "核对书签" }
}

@MainActor
extension AppModel {
    func startServerIfNeeded() {
        guard !demo, server == nil, !installed.isEmpty, let store else { return }
        do {
            server = try BridgeServer(directory: store.directory, bridge: bridgePath) { [weak self] session in
                self?.accept(session)
            }
        } catch { self.error = error.localizedDescription }
    }
    func updateRegistration() {
        installed = Set(Side.allCases.filter { registration.installed($0) })
        let revoked = sessions.filter { !installed.contains($0.side) }
        revoked.forEach { $0.close() }
        if installed.isEmpty { server = nil }
    }
    func toggleRegistration(_ side: Side) {
        guard !demo, !busy else { return }
        let uninstall = installed.contains(side)
        confirmation = Confirmation(title: uninstall ? "移除 \(side.title) 的连接？" : "允许 \(side.title) 连接双栖？",
            message: uninstall ? "将移除双栖登记的本机连接并解除配对。请在浏览器中另行移除扩展。书签和密码会保留。" :
                "只在当前用户的 NativeMessagingHosts 目录登记双栖。下一步需你在浏览器加载扩展并选择资料配置。不安装也可以通过文件导入和导出。",
            action: uninstall ? "移除连接" : "登记连接", destructive: uninstall) { [weak self] in
                guard let self, self.writable else { return }
                do {
                    if uninstall {
                        try self.registration.uninstall(side)
                        // Revoke the channel even if clearing the saved link fails.
                        self.updateRegistration()
                        try self.unpair(side)
                    } else {
                        if self.state.links[side] != nil { try self.unpair(side) }
                        try self.registration.install(side)
                    }
                    self.updateRegistration()
                    if self.installed.isEmpty { self.server = nil } else { self.startServerIfNeeded() }
                    self.notice(uninstall ? "已移除双栖的连接。" : "登记完成。在浏览器中加载扩展即可配对。")
                } catch {
                    self.updateRegistration()
                    self.error = error.localizedDescription
                }
            }
    }
    func revealExtension(_ side: Side) {
        guard let resources = Bundle.main.resourceURL else { return }
        let directory = resources.appendingPathComponent("Extensions/\(side.rawValue)")
        let file = directory.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            error = "应用包中找不到扩展，请使用构建脚本打包的完整应用。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([side == .chrome ? directory : file])
    }
    func pairedSession(_ side: Side) -> BrowserSession? {
        guard installed.contains(side), let link = state.links[side] else { return nil }
        let matching = sessions.filter {
            !$0.closed && $0.side == side && $0.instance == link.instance
        }
        guard matching.count == 1, let result = matching.first,
              link.accepts(instance: result.instance, roots: result.roots) else { return nil }
        return result
    }
    func refreshSessions() {
        for item in sessions {
            let active = installed.contains(item.side) && pairedSession(item.side) === item
            item.status(paired: active, message: active ? "已连接。请在双栖中预览并确认书签变更。" : "请在双栖中核对配置编号并配对。")
        }
        objectWillChange.send()
    }
    func accept(_ session: BrowserSession) {
        guard installed.contains(session.side), !demo, sessions.count < 12 else { session.close(); return }
        session.onMessage = { [weak self] session, message in self?.received(session, message: message) }
        session.onClose = { [weak self] closing in
            guard let self else { return }
            self.sessions.removeAll { $0.id == closing.id }
            if self.fill?.session === closing { self.cancelFill() }
            self.refreshSessions()
        }
        sessions.append(session)
        refreshSessions()
    }
    func received(_ session: BrowserSession, message: FromExtension) {
        guard session === pairedSession(session.side), session.paired else { return }
        switch message.type {
        case "changed":
            dirty.insert(session.side)
        case "manage", "fill":
            guard let origin = message.origin, let request = message.request,
                  UUID(uuidString: request) != nil, let secure = try? Vault.normalizedSecureOrigin(for: origin),
                  origin == secure else { return }
            guard !busy, context == nil, panel == nil, fill == nil, confirmation == nil, !openExample else {
                session.result(request, "请先完成当前操作，再重新请求。")
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
            go(.vault)
            originFilter = secure
            if message.type == "fill" {
                fill = CredentialRequest(session: session, request: request, origin: secure,
                                         expires: Date().addingTimeInterval(110))
            } else { session.result(request, "已打开双栖。请在本机查看、添加或编辑账号。") }
        case "filled": notice(message.ok == true ? "已填入当前页面，未提交表单。" : "页面已变化，未完成填入。")
        default: break
        }
    }
    func bind(_ session: BrowserSession, link: BrowserLink) throws {
        guard !busy, sessions.contains(where: { $0 === session }), installed.contains(session.side),
              link.accepts(instance: session.instance, roots: session.roots) else {
            throw Problem("配置或目录已变化，请重试。")
        }
        guard sessions.filter({ $0.instance == session.instance && $0.side == session.side }).count == 1 else {
            throw Problem("多个配置使用相同编号，请只保留一个连接再试。")
        }
        var next = state
        if next.links[session.side]?.rebound(instance: session.instance, roots: session.roots) != link {
            next.clearBinding(session.side)
            next.links[session.side] = link
        }
        next.log(.setup, "已确认 \(session.side.title) 的配置和书签范围")
        try persist(next)
        refreshSessions()
    }
    func unpair(_ side: Side) throws {
        guard !busy else { throw Problem("请先等待本次操作完成。") }
        var next = state
        next.clearBinding(side)
        next.log(.setup, "已解除 \(side.title) 配对")
        try persist(next)
        if fill?.session.side == side { cancelFill() }
        dirty.remove(side)
        refreshSessions()
    }
    func makeDirectPlan(_ side: Side, backup: BackupRef?, source: Side?) async throws -> DirectPlan {
        guard let bound = state.links[side], let remote = pairedSession(side), remote.paired else {
            throw Problem("请先完成 \(side.title) 配对，并保持浏览器在线。")
        }
        let revision = state.catalogue.revision, generation = lockEpoch
        let library = LibraryPeer(remote: side, link: bound, catalogue: state.catalogue) { [weak self] in
            self?.state.catalogue.revision == revision
        }
        let clients = try library.pair(with: remote, boundTo: bound)
        let snapshots = try await clients.read()
        var historic: Snapshot?
        if let backup, let source {
            guard let store, backup.side == side, backup.links[side] == bound else { throw Problem("快照与当前浏览器配置或范围不一致。") }
            historic = try store.readBackup(backup)[source]
        }
        if let pending = state.interrupted {
            guard let ref = state.backups.first(where: { $0.id == pending }),
                  ref.side == side, ref.links[side] == bound else {
                throw Problem("请先核对未完成同步的原浏览器配置，或在活动与备份中重置未完成的同步。")
            }
        }
        let recovery = state.interrupted != nil
        let baseline = recovery ? nil : state.baselines[side.rawValue]
        let selected = historic
        let result = try await Task.detached(priority: .userInitiated) {
            if let selected { return try BookmarkMerger.restore(chrome: snapshots.chrome, zen: snapshots.zen, from: selected) }
            return try BookmarkMerger.plan(chrome: snapshots.chrome, zen: snapshots.zen, baseline: baseline)
        }.value
        guard generation == lockEpoch, revision == state.catalogue.revision, remote === pairedSession(side),
              state.links[side] == bound else { throw Problem("配置或资料库已有变化，请重新核对。") }
        return DirectPlan(side: side, link: bound, session: remote.id, revision: revision, authorization: generation,
                          initial: snapshots, backup: historic, clients: clients, plan: result, recovery: recovery)
    }
    func resolve(_ value: DirectPlan, key: String, prefer: Side) throws -> DirectPlan {
        var next = value
        next.answers[key] = prefer
        next.plan = try BookmarkMerger.plan(chrome: value.initial.chrome, zen: value.initial.zen,
                                            baseline: state.baselines[value.side.rawValue], resolutions: next.answers)
        return next
    }
    private func validateDirect(_ preview: DirectPlan) throws {
        let side = preview.side
        guard !Task.isCancelled, preview.authorization == lockEpoch,
              state.catalogue.revision == preview.revision, state.links[side] == preview.link,
              let peer = pairedSession(side), peer.id == preview.session, peer.paired,
              registration.installed(side), preview.plan.conflicts.isEmpty else {
            throw Problem("本次授权、连接或资料库有变化，已停止后续写入。请重新预览。")
        }
    }
    func commitDirect(_ preview: DirectPlan, ticket: BackupTicket?) async throws {
        let side = preview.side
        guard let store, !busy else { throw Problem("资料库不可用或正在处理其他操作。") }
        try validateDirect(preview)
        busy = true
        defer { busy = false }
        do {
            if preview.modifiesBrowser {
                guard let ticket else { throw Problem("写入浏览器前必须完成本次完整备份。") }
                let expected = preview.initial[side], instance = preview.link.instance
                try await Task.detached { try ticket.consumeDirect(side: side, instance: instance, expected: expected) }.value
            }
            let result = try await preview.clients.execute(plan: preview.plan, expected: preview.initial, validate: {
                try self.validateDirect(preview)
            }) {
                try self.validateDirect(preview)
                self.state = try store.begin(preview.initial, state: self.state, side: side)
            }
            try validateDirect(preview)
            var next = state
            var verified = Set<String>()
            if !preview.plan.isFirstSync, !preview.recovery, preview.backup == nil {
                let prior = state.baselines[side.rawValue]?.pairs ?? []
                verified = Set(prior.map { side == .chrome ? $0.zen.id : $0.chrome.id })
                    .subtracting(result.snapshots[side.other].items.map(\.id))
            }
            try next.catalogue.integrate(result.snapshots[side.other], roots: preview.link.signature,
                                         target: side.browser, verifiedDeletions: verified)
            next.baselines[side.rawValue] = result.baseline
            next.lastSync[side.rawValue] = Date()
            next.interrupted = nil
            next.log(preview.backup == nil ? .sync : .restore,
                     "\(side.title) 与资料库已核验，新增 \(preview.plan.creations)，修改 \(preview.plan.modifications)，删除 \(preview.plan.deletions)")
            try persist(next)
            dirty.remove(side)
            notice("已回读并核验 \(side.title) 与资料库两端。")
        } catch {
            if state.interrupted != nil { log(.interrupted, "\(side.title) 的写入未完成，需重新核对") }
            if panel == nil { self.error = error.localizedDescription }
            throw error
        }
    }
    func resetRecovery() {
        guard canPresent, let pending = state.interrupted, let ref = state.backups.first(where: { $0.id == pending }) else { return }
        confirmation = Confirmation(title: "结束未完成的同步？", message: "不会重试旧操作。下次与 \(ref.side.title) 核对时只合并补缺。现有备份仍然保留。", action: "重建同步记录") { [weak self] in
            guard let self, self.writable, self.state.interrupted == pending else { return }
            do {
                var next = self.state
                next.interrupted = nil
                next.baselines[ref.side.rawValue] = nil
                next.log(.setup, "已重置 \(ref.side.title) 的对照记录")
                try self.persist(next)
            } catch { self.error = error.localizedDescription }
        }
    }
}
