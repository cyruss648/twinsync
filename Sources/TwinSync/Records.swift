import SwiftUI
import AppKit
import SyncCore

struct ReviewPage: View {
    @ObservedObject var model: AppModel
    @State private var target: VaultBrowser?
    @State private var kind: Asset = .book
    @State private var query = ""
    var rows: [ReviewItem] {
        let all = kind == .book ? model.state.catalogue.reviews : model.reminders.tasks
        return all.filter { item in
            (target == nil || target == item.target) && (query.isEmpty || item.title.localizedCaseInsensitiveContains(query) ||
                item.detail.localizedCaseInsensitiveContains(query) || item.bookmarkVersions.contains { version in
                    version.displayTitle.localizedCaseInsensitiveContains(query) ||
                        version.url?.localizedCaseInsensitiveContains(query) == true
                })
        }.sorted { $0.date > $1.date }
    }
    var body: some View {
        let displayed = rows
        VStack(alignment: .leading, spacing: 16) {
            Hint(text: "导入文件后，旧版本可能仍在浏览器里。请逐个核对，保留仍需使用的版本。标为已核对只会移除该浏览器的这条提醒。", icon: "checklist", color: .iris)
            HStack(spacing: 14) {
                Picker("内容", selection: $kind) {
                    Text("书签 \(model.state.catalogue.reviews.count)").tag(Asset.book)
                    Text(model.unlocked ? "密码 \(model.reminders.tasks.count)" : "密码").tag(Asset.password).disabled(model.demo)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 188)
                Picker("浏览器", selection: $target) {
                    Text("全部浏览器").tag(nil as VaultBrowser?)
                    ForEach(VaultBrowser.choices) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().frame(width: 125)
                Spacer()
                if !displayed.isEmpty || !query.isEmpty {
                    TextField(kind == .book ? "筛选标题或网址" : "筛选网站或账号", text: $query).field().frame(width: 185)
                }
            }
            if kind == .password && !model.unlocked {
                EmptyNote(icon: "lock.fill", title: "解锁后核对密码", message: "账号标识仅在解锁后显示。这里不会显示密码内容。")
                HStack { Spacer(); Button("解锁密码库") { Task { _ = await model.unlock() } }.buttonStyle(.primary).disabled(!model.writable); Spacer() }
                Spacer(minLength: 80)
            } else if displayed.isEmpty {
                EmptyNote(icon: "checkmark.circle", title: "没有待核对的项目", message: "修改或删除有浏览器来源、导出目标的记录后，会在这里列出旧项。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(displayed) { item in
                            ReviewCard(model: model, item: item, password: kind == .password)
                        }
                    }.padding(.trailing, 3)
                }
            }
        }.padding(.horizontal, 28).padding(.bottom, 24)
            .onChange(of: kind) { _, _ in query = "" }
            .onChange(of: query) { _, _ in if kind == .password { model.touch() } }
            .onChange(of: model.unlocked) { _, _ in query = "" }
    }
}

private struct ReviewCard: View {
    @ObservedObject var model: AppModel
    let item: ReviewItem
    let password: Bool
    @State private var expanded = false

    private var versions: [Mark] { item.bookmarkVersions }
    private var multiple: Bool { versions.count > 1 }
    private var current: Mark? { password ? nil : model.index.byID[item.key] }
    private var canAct: Bool { model.canPresent && (!password || model.unlocked) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                BrowserIcon(browser: item.target, size: 33)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.title).lineLimit(1).font(.system(size: 13.5, weight: .semibold))
                        Tag(text: item.action == .delete ? "核对删除" : "核对修改",
                            color: item.action == .delete ? .rust : .ember)
                        if multiple { Tag(text: "\(versions.count) 个版本", color: .iris) }
                    }
                    Text(item.target.title + "  ·  " + (item.detail.isEmpty ? "无用户名" : item.detail))
                        .font(.system(size: 12)).foregroundStyle(Color.quiet).lineLimit(expanded ? nil : 2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 6)
                if !model.demo { Button("打开") { openBrowser() }.buttonStyle(.smallAction).disabled(!canAct) }
                Button(multiple ? (expanded ? "全部已核对" : "查看各版本") : "已核对") {
                    if multiple && !expanded { expanded = true } else { acknowledge() }
                }.buttonStyle(.lightAction).disabled(!canAct)
            }
            if password && (item.title.count > 32 || item.detail.count > 40) {
                DisclosureGroup("查看完整网站和用户名", isExpanded: $expanded) {
                    Text(item.title + "\n" + (item.detail.isEmpty ? "无用户名" : item.detail))
                        .note().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.font(.system(size: 12.5)).foregroundStyle(Color.quiet)
            }
            if !versions.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 9) {
                        // A parent can be renamed or moved while the child's
                        // ID, immediate parent, title and URL stay identical.
                        ForEach(versions.indices, id: \.self) { i in
                            let label = multiple ? "浏览器版本 \(i + 1)" : "浏览器原有版本"
                            version(versions[i], label: label, reference: item.bookmarkDetail(at: i), retained: false)
                        }
                        if item.action == .edit, let current {
                            version(current, label: "资料库当前版本", reference: nil, retained: true)
                        }
                        if multiple {
                            Text("各版本都可能留在浏览器中。请同时核对目录、标题和网址，尤其留意曾改名或移动的上级文件夹。").note()
                        }
                    }.padding(.top, 6)
                } label: {
                    Text(multiple ? "核对 \(versions.count) 个可能留存的版本" : "查看书签详情").note()
                }
            }
        }.card(padding: 13)
    }

    private func version(_ mark: Mark, label: String, reference: String?, retained: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Tag(text: label, color: retained ? .ocean : .quiet)
                Text(mark.displayTitle).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
            }
            Text(reference ?? [model.index.path(mark.parent), mark.url].compactMap { $0 }.joined(separator: "  ·  "))
                .note().textSelection(.enabled)
        }
    }

    private func openBrowser() {
        guard canAct, !model.demo else { return }
        if password {
            Task {
                do { model.notice(try await BrowserEntry.openPasswords(item.target)) }
                catch { model.error = error.localizedDescription }
            }
        } else { item.target.open(for: .book) }
    }

    private func acknowledge() {
        guard canAct else { return }
        let finish = {
            guard model.writable, !password || model.unlocked else { return }
            let active = password ? model.reminders.tasks : model.state.catalogue.reviews
            guard active.contains(item) else { model.notice("清单已更新，请重新核对。"); return }
            model.complete(item, password: password)
        }
        guard multiple || item.action == .delete else { finish(); return }
        let scope = multiple ? "全部 \(versions.count) 个版本" : "这条删除提醒"
        func concise(_ value: String) -> String {
            value.count <= 140 ? value : String(value.prefix(68)) + " … " + String(value.suffix(68))
        }
        model.confirmation = Confirmation(title: "已在 \(item.target.title) 中核对\(scope)？",
            message: "「\(concise(item.title))」\n\(concise(item.detail))\n\n确认后会移除该项目在 \(item.target.title) 的整条提醒，不会更改浏览器里的内容。",
            action: "已核对", destructive: false, perform: finish)
    }
}

struct TrashPage: View {
    @ObservedObject var model: AppModel
    @State private var shown: [UUID: Int] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Hint(text: "只保留从资料库移除的书签和文件夹。恢复不会直接改动浏览器。密码删除后无法在此找回。", icon: "arrow.uturn.backward", color: .quiet)
            if model.state.catalogue.trash.isEmpty {
                EmptyNote(icon: "trash", title: "没有已删除的书签", message: "删除的书签会按操作分组，可连同文件夹一起恢复。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.state.catalogue.trash) { entry in
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 5) {
                                    DividerLine()
                                    let limit = shown[entry.id] ?? 20
                                    ForEach(entry.items.prefix(limit)) { mark in
                                        Label(mark.displayTitle, systemImage: mark.folder ? "folder" : "bookmark")
                                            .lineLimit(1).font(.system(size: 12.5)).help(mark.url ?? mark.displayTitle)
                                    }
                                    if entry.items.count > limit {
                                        let count = min(50, entry.items.count - limit)
                                        Button("再显示 \(count) 项（剩余 \(entry.items.count - limit) 项）") {
                                            shown[entry.id] = limit + count
                                        }.buttonStyle(.smallAction).disabled(!model.writable)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                            } label: {
                                HStack(spacing: 12) {
                                    Glyph(name: "bookmark.fill", tint: .quiet)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                        Text("\(entry.items.count) 项  ·  \(entry.date.shortLabel)").note()
                                    }
                                    Spacer()
                                    Button("恢复") { if model.canPresent { model.restore(entry) } }.buttonStyle(.smallAction).disabled(!model.writable)
                                    IconButton(title: "永久移除", symbol: "trash.slash", color: .rust) {
                                        if model.canPresent { model.forget(entry) }
                                    }.disabled(!model.writable)
                                }
                            }.card(padding: 14)
                        }
                    }.padding(.trailing, 4)
                }
            }
        }.padding(.horizontal, 28).padding(.bottom, 24)
    }
}

extension BrowserBackup {
    fileprivate var targetLabel: String { "\(target.title) · \(profile ?? "未命名配置")" }
    fileprivate var shortID: String { String(id.uuidString.prefix(8)) }
    fileprivate var summary: String {
        let books = bookmarksEmpty ? "书签 0（声明为空）" : "书签 \(bookmarkCount) · 文件夹 \(folderCount)"
        let secrets = passwordsEmpty ? "密码 0（声明为空）" : "密码 \(passwordCount)"
        return "\(date.formatted(date: .numeric, time: .standard)) · \(books) · \(secrets)"
    }
    // Reuse the same identifying information on the card and both confirmation surfaces.
    var recordIdentity: String { "\(targetLabel) · \(purpose.title) · \(shortID)\n\(summary)" }
}

private struct HistoryAccess {
    let id = UUID()
    let epoch: UUID
    let deadline: ContinuousClock.Instant
    init(epoch: UUID, now: ContinuousClock.Instant = .now) {
        self.epoch = epoch
        deadline = now.advanced(by: .seconds(120))
    }
    func valid(for epoch: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        self.epoch == epoch && now < deadline
    }
}

struct HistoryPage: View {
    @ObservedObject var model: AppModel
    @State private var tab = 0
    @State private var backups: [BrowserBackup]?
    @State private var badCount = 0
    @State private var loadingID: UUID?
    @State private var access: HistoryAccess?
    @State private var deletionAlert: UUID?
    @State private var problem = ""
    @State private var receipts: [URL] = []
    private var loading: Bool { loadingID != nil }
    private var canAct: Bool { model.canPresent && !loading }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Picker("分类", selection: $tab) {
                    Text("浏览器备份").tag(0)
                    Text("直连快照").tag(1)
                    Text("操作记录").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 320)
                Spacer()
                if tab == 0 && backups != nil {
                    if loading { ProgressView().controlSize(.small) }
                    Button("隐藏列表") { hideBackups() }.buttonStyle(.lightAction).disabled(!canAct)
                    Button("刷新") { load() }.buttonStyle(.smallAction).disabled(!canAct)
                }
                if tab == 2 && (!model.state.events.isEmpty || !model.state.backups.isEmpty) {
                    Button("清理记录与快照") { clear() }.buttonStyle(.smallAction).disabled(!canAct || model.state.interrupted != nil)
                }
            }
            if model.state.interrupted != nil {
                HStack {
                    if let ref = model.state.interruptedFirstTransfer {
                        Hint(text: "上次向 \(ref.side.title) 补齐时中断。先核对现状，再点「重置同步记录」，回到浏览器连接并重新选「仅向 \(ref.side.title) 补齐」。已完成的写入和备份都会保留。", color: .ember)
                    } else {
                        Hint(text: "上次直连未完成，先核对两端现状。重置只会移除对照记录。", color: .ember)
                    }
                    Button("重置同步记录") { if canAct { model.resetRecovery() } }.buttonStyle(.smallAction).disabled(!canAct)
                }
            }
            if !receipts.isEmpty {
                HStack {
                    Hint(text: "发现 \(receipts.count) 个非空接收文件夹，请核对并清理明文副本。", color: .ember)
                    Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting(receipts) }.buttonStyle(.smallAction).disabled(!canAct)
                }
            }
            if !problem.isEmpty { Hint(text: problem, color: .rust) }
            if tab == 0 { archive }
            if tab == 1 { snapshots }
            if tab == 2 { events }
        }.padding(.horizontal, 28).padding(.bottom, 24)
            .onAppear { checkReceipts(); if model.demo { tab = 2 } }
            .onChange(of: model.lockEpoch) { _, _ in closeList() }
            .onChange(of: tab) { _, _ in closeList() }
            .onDisappear { closeList() }
            .onChange(of: model.panel?.id) { _, id in
                closeList()
                if id == nil { checkReceipts() }
            }
            .task(id: access?.id) {
                // Refreshing within the same lock epoch starts a separate 120-second window.
                guard let grant = access else { return }
                do { try await Task.sleep(until: grant.deadline, clock: .continuous) }
                catch { return }
                guard access?.id == grant.id else { return }
                hideBackups()
            }
    }
    @ViewBuilder var archive: some View {
        Hint(text: "保存目标浏览器的 HTML 和 CSV 原件，声明为空的类别没有文件。备份只用本机钥匙串密钥解密，不会自动过期。列表在验证后 2 分钟隐藏。", icon: "lock.shield.fill", color: .ocean)
        if let backups {
            if badCount > 0 { Hint(text: "另有 \(badCount) 份备份无法校验，已保留原文件。", color: .ember) }
            if backups.isEmpty {
                EmptyNote(icon: "externaldrive", title: "还没有可用备份", message: "从书签或密码库选择导出，写回之前会创建第一份备份。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(backups) { ref in
                            HStack(spacing: 12) {
                                BrowserIcon(browser: ref.target, size: 38)
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(ref.targetLabel).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                        Tag(text: ref.purpose.title, color: .ocean)
                                        Text(ref.shortID).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.quiet)
                                    }
                                    Text(ref.summary).note()
                                    if ref.skippedBookmarks > 0 || ref.invalidPasswords > 0 {
                                        Text("另有 \(ref.skippedBookmarks) 个未识别书签，密码中有 \(ref.invalidPasswords) 条不支持的记录。原件已保留。").note()
                                    }
                                }.help(ref.recordIdentity)
                                Spacer(minLength: 6)
                                Button("取出原件") {
                                    guard canAct, isVisible(ref) else { return }
                                    model.panel = .restoreBackup(ref)
                                }.buttonStyle(.smallAction)
                                    .disabled(!canAct || (ref.bookmarksEmpty && ref.passwordsEmpty))
                                IconButton(title: "永久删除此备份", symbol: "trash", color: .rust) { delete(ref) }
                                    .disabled(!canAct)
                            }.card(padding: 14)
                        }
                    }.padding(.trailing, 3)
                }
            }
        } else {
            VStack(spacing: 14) {
                Spacer()
                Glyph(name: "externaldrive.badge.checkmark", tint: .ocean, size: 65)
                Text("在这里找回写入前的版本").font(.system(size: 18, weight: .semibold))
                Text(model.demo ? "示例资料库不会访问本机加密备份。" : "先验证身份，再按浏览器和时间选择需要的备份。").note()
                Button { load() } label: { Label("查看加密备份", systemImage: "touchid") }
                    .buttonStyle(.primary).disabled(!canAct || model.demo)
                if loading { ProgressView().controlSize(.small) }
                Spacer()
            }.frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder var snapshots: some View {
        Hint(text: "保留最近 8 次直连应用前的范围快照，另保留未完成的首份快照。只能补回缺项，不会覆盖新内容。需要原配置在线。", icon: "arrow.triangle.2.circlepath")
        if model.state.backups.isEmpty {
            EmptyNote(icon: "clock.arrow.circlepath", title: "还没有直连快照", message: "通过扩展核对并应用书签变更后，写入前的状态会出现在这里。")
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(model.state.backups) { ref in
                        let side = ref.side
                        HStack(spacing: 10) {
                            BrowserIcon(browser: side.browser, size: 31)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(side.title)  ·  \(ref.date.formatted(date: .numeric, time: .standard))  ·  \(ref.id.uuidString.prefix(8))").captionLabel()
                                if let link = ref.links[side] {
                                    let roots = [link.bar?.display, link.other?.display].compactMap { $0 }
                                    Text("配置 \(link.instance.prefix(8)) · " + roots.joined(separator: " / ")).note()
                                }
                                Text("浏览器 \(side == .chrome ? ref.chromeCount : ref.zenCount) 项  ·  资料库 \(side == .chrome ? ref.zenCount : ref.chromeCount) 项").note()
                            }
                            Spacer()
                            Button("补回浏览器原有项") { if canAct { model.panel = .compare(side, ref, side) } }.buttonStyle(.smallAction)
                            Button("补回资料库原有项") { if canAct { model.panel = .compare(side, ref, side.other) } }.buttonStyle(.smallAction)
                        }.card(padding: 13)
                            .disabled(!canAct || model.pairedSession(side) == nil || model.state.links[side] != ref.links[side])
                    }
                }
            }
        }
    }
    @ViewBuilder var events: some View {
        if model.state.events.isEmpty {
            EmptyNote(icon: "list.bullet.clipboard", title: "暂无操作记录", message: "这里记录最近 100 次操作的摘要，不含网址、账号或密码。")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.state.events) { item in
                        HStack(spacing: 11) {
                            Glyph(name: icon(item.category), tint: item.category == .interrupted ? .ember : .iris, size: 29)
                            Text(item.message).font(.system(size: 13)).lineLimit(2)
                            Spacer()
                            Text(item.date.shortLabel).note()
                        }.padding(.vertical, 12)
                        DividerLine()
                    }
                }.padding(.trailing, 5)
            }
        }
    }
    func icon(_ kind: Event.Category) -> String {
        switch kind {
        case .change: return "pencil"
        case .inbound: return "tray.and.arrow.down"
        case .outbound: return "tray.and.arrow.up"
        case .sync: return "arrow.triangle.2.circlepath"
        case .restore: return "clock.arrow.circlepath"
        case .interrupted: return "exclamationmark.triangle"
        case .setup: return "gearshape"
        }
    }
    private func hideBackups() {
        access = nil
        backups = nil
        badCount = 0
        if let deletionAlert, model.confirmation?.id == deletionAlert { model.confirmation = nil }
        deletionAlert = nil
    }
    private func closeList() {
        loadingID = nil
        problem = ""
        hideBackups()
    }
    private func isVisible(_ ref: BrowserBackup) -> Bool {
        tab == 0 && model.page == .history && access?.valid(for: model.lockEpoch) == true &&
            backups?.contains(ref) == true
    }
    private func load() {
        guard canAct, !model.demo, let directory = model.store?.directory else { return }
        let attempt = UUID(), epoch = model.lockEpoch
        loadingID = attempt
        model.busy = true
        problem = ""
        Task {
            defer {
                if loadingID == attempt { loadingID = nil }
                model.busy = false
            }
            do {
                guard loadingID == attempt, epoch == model.lockEpoch else { return }
                try await model.authorize("查看双栖的本机加密备份列表")
                guard loadingID == attempt, epoch == model.lockEpoch else { return }
                let grant = HistoryAccess(epoch: epoch)
                let data = try await Task.detached { try BrowserBackupStore(directory: directory).inventory() }.value
                guard loadingID == attempt, tab == 0, model.page == .history, epoch == model.lockEpoch else { return }
                guard grant.valid(for: model.lockEpoch) else {
                    hideBackups()
                    problem = "验证已过期，请重新查看备份。"
                    return
                }
                access = grant
                backups = data.available
                badCount = data.unavailable
            } catch {
                if loadingID == attempt, epoch == model.lockEpoch { problem = error.localizedDescription }
            }
        }
    }
    private func delete(_ ref: BrowserBackup) {
        guard canAct, isVisible(ref), let grant = access else { return }
        let confirmation = Confirmation(title: "永久删除本次加密备份？",
            message: "\(ref.recordIdentity)\n\n此备份中的书签和密码原件将无法找回。其他备份和资料库会保留。",
            action: "永久删除") {
            guard model.writable, !loading, access?.id == grant.id, isVisible(ref),
                  let directory = model.store?.directory else { return }
            model.busy = true
            Task {
                defer { model.busy = false }
                do {
                    guard access?.id == grant.id, isVisible(ref) else { return }
                    try await model.authorize("永久删除 \(ref.target.title) 备份 \(ref.shortID)")
                    guard access?.id == grant.id, isVisible(ref) else {
                        model.notice("备份列表已隐藏，未删除备份。")
                        return
                    }
                    try await Task.detached { try BrowserBackupStore(directory: directory).delete(ref.id) }.value
                    backups?.removeAll { $0.id == ref.id }
                    model.notice("已删除指定备份。")
                } catch {
                    if access?.id == grant.id { problem = error.localizedDescription }
                }
            }
        }
        deletionAlert = confirmation.id
        model.confirmation = confirmation
    }
    private func clear() {
        guard canAct, model.state.interrupted == nil else { return }
        model.confirmation = Confirmation(title: "清理操作记录与直连快照？", message: "完整的加密浏览器备份、资料库、最近删除和回写清单会保留。", action: "清理") {
            guard model.writable, model.state.interrupted == nil else { return }
            do {
                if let store = model.store { try model.persist(store.removeHistory(from: model.state)) }
                else if model.demo { model.state.events = [] }
            } catch { model.error = error.localizedDescription }
        }
    }
    func checkReceipts() {
        guard let directory = model.store?.directory else { return }
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        receipts = folders.filter { folder in
            let name = folder.lastPathComponent
            guard name.hasPrefix("Receipt-"), UUID(uuidString: String(name.dropFirst(8))) != nil,
                  (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
            return (try? fm.contentsOfDirectory(atPath: folder.path).contains { !$0.hasPrefix(".") }) == true
        }
    }
}

struct GuideSheet: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            SheetHeader(icon: "book.fill", title: "双栖使用指南", subtitle: "以从 Chrome 整理到 Zen 为例。反方向操作相同。")
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    item("1", "从来源浏览器导出", "在 Chrome 书签管理器导出 HTML。密码管理工具的设置中可以下载 CSV。确认当前个人资料，完成浏览器要求的验证。")
                    item("2", "导入资料库并整理", "在书签或密码库点「导入」，选择 Chrome。密码冲突时点「查看此行密码」逐条核对，每个账号只选一条。已导入的密码可在密码库点眼睛查看，验证后显示 15 秒。")
                    item("3", "选择目标并备份两类数据", "在双栖点「导出」，选择 Zen，核对范围。每次写回前都要从同一个目标配置重新导出完整书签 HTML 和密码 CSV。仅当某一类确实为空时才能声明为空。双栖会加密保存并回读校验。")
                    item("4", "在目标浏览器导入并核对", "默认只生成目标缺少的项目。到 Zen 的「管理书签」或 about:logins 手动导入。文件导入未必会覆盖或移除旧项，到「回写清单」展开各版本，逐个核对后手动处理。")
                    item("5", "需要找回旧版本时", "打开「活动与备份」，验证身份，按配置、用途、编号和日期选「取出原件」。先备份当前两类数据，再取出旧文件。恢复时仍需在目标浏览器导入并核对。")
                    item("6", "可选的浏览器连接", "在「浏览器连接」配对后点「核对书签」。首次可选「仅向 Zen 补齐」，将所选目录中的资料库缺项补给 Zen。Zen 独有项不会入库，也不建立双向对照。写入前仍要备份。")
                    item("7", "在 Zen 中安装和更新", "登记后点「在 Zen 中安装…」，在 Zen 确认权限。也可在 about:addons 点齿轮 →「从文件安装附加组件…」，选择随附的 TwinSync-Zen.xpi。无需先移除旧版，配置编号变化时请重新配对。重启后保留安装。可在同一菜单点「检查更新」。")
                    item("8", "Chrome 与 Zen 临时扩展", "Chrome 从固定目录加载。Zen 临时调试可选择 manifest.json，重启后需重新加载。「随应用更新」会先备份固定目录，再更新文件并请求空闲的已配对扩展重载。回滚只恢复目录中的扩展代码，不会更改 Zen 安装的 XPI。")
                    Hint(text: "双栖不会后台读取浏览器内置密码。扩展仅在你主动请求、验证身份并选择账号后，尝试填入当前 HTTPS 页面的同源登录表单。不会自动提交。", icon: "puzzlepiece.extension")
                    Hint(text: "CSV 含明文密码。请使用本机非同步目录，核对后立即清理所有明文副本。密码删除后无法从「最近删除」恢复。浏览器自带的云同步可能将改动传到其他设备。", icon: "lock.shield", color: .ember)
                }.padding(.trailing, 7).padding(.vertical, 3)
            }
            HStack {
                if let url = Bundle.main.url(forResource: "浏览器导入与导出", withExtension: "md") {
                    Button("各浏览器详细步骤") { NSWorkspace.shared.open(url) }.buttonStyle(.smallAction)
                }
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 610, height: 603)
    }
    func item(_ number: String, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(Color.iris)
                .frame(width: 26, height: 26).background(Color.selected, in: Circle())
            VStack(alignment: .leading, spacing: 6) { Text(title).font(.system(size: 14, weight: .medium)); Text(body).note() }
        }
    }
}
