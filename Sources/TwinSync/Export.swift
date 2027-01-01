import SwiftUI
import AppKit
import SyncCore

@MainActor
extension AppModel {
    /// Check the selection even before asking for access. Once a backup has
    /// started, a replacement grant must never revive its comparison or consent.
    func requirePasswordExport(_ epoch: UUID, selection: Set<String>, grant: PublicationGuard? = nil) throws {
        try requireAccounts(epoch)
        guard !legacyVault, vault !== legacySource else {
            throw Problem("旧库仅供查阅，请先建立新版加密库再导出密码。")
        }
        guard page == .vault, case .outbound(.password, _, _) = panel, !selection.isEmpty,
              let credentials, selection.isSubset(of: Set(credentials.map(\.id))) else {
            throw Problem("导出范围已变化，请重新选择账号。")
        }
        if let grant {
            try requireVault(epoch)
            guard grant === passwordPublication else { throw Problem("密码授权已变化，请重新核对并备份。") }
        }
    }
}

struct TransferDone: View {
    let target: VaultBrowser
    let asset: Asset
    let files: [URL]
    let backup: BrowserBackup
    var problem: String?
    @State private var status = ""
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SheetHeader(icon: "checkmark.circle.fill", title: "已生成 \(files.count) 份\(asset.fileFormat) 文件", subtitle: "目标浏览器尚未确认导入。请按下面的步骤完成迁移。", tint: .ocean)
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    HStack {
                        BrowserIcon(browser: target, size: 31)
                        Text(target.title).font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting(files) }.buttonStyle(.smallAction)
                    }
                    Text("备份配置 · \(backup.profile ?? "未命名")  ·  \(backup.id.uuidString.prefix(8))")
                        .font(.system(size: 12.5, weight: .medium)).textSelection(.enabled)
                    Text("请切到刚备份的同一配置。双栖只能打开应用或管理页。若已切换配置或目标数据有变化，请停止导入并重新备份。").note()
                    Text(files.first?.deletingLastPathComponent().path ?? "").font(.system(size: 12)).foregroundStyle(Color.quiet)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    DividerLine()
                    Text(target.instructions(what: asset, importing: false)).font(.system(size: 14, weight: .medium)).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
                    if files.count > 1 { Text("已按文件大小和数量分批，请依次导入每个编号的 CSV。").note() }
                    Button(asset == .book ? "打开 \(target.title)" : "打开密码管理页") {
                        if asset == .book { target.open(for: asset) }
                        else { Task { do { status = try await BrowserEntry.openPasswords(target) } catch { status = error.localizedDescription } } }
                    }.buttonStyle(.secondaryAction)
                    if !status.isEmpty { Text(status).note() }
                }.card()
            }.scrollBounceBehavior(.basedOnSize)
            Hint(text: asset == .book ? "浏览器可能把导入项放入新目录。请核对层级和重复项，再在回写清单中检查旧项。" :
                "这是明文密码文件。请立即导入并核对，完成后删除所有 CSV 副本。不要上传到云盘或用表格软件打开。", icon: "exclamationmark.triangle", color: .ember)
            if let problem { Text(problem).note() }
            Spacer()
            HStack {
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
            }
        }
    }
}

struct ExportSheet: View {
    @ObservedObject var model: AppModel
    let asset: Asset
    let selection: Set<String>?
    let filtered: Bool
    @State private var target: VaultBrowser
    init(model: AppModel, asset: Asset, selection: Set<String>?, filtered: Bool = false) {
        self.model = model
        self.asset = asset
        self.selection = selection
        self.filtered = filtered
        _target = State(initialValue: model.recentBrowser == .chrome ? .zen : .chrome)
    }
    @State private var entire = false
    @State private var backingUp = false
    @State private var ticket: BackupTicket?
    @State private var comparison: ExportComparison?
    @State private var selectedBooks: Snapshot?
    @State private var selectedPasswords = Set<String>()
    @State private var passwordSession: (epoch: UUID, grant: PublicationGuard)?
    @State private var onlyNew = true
    @State private var includeUnchanged = false
    @State private var changedAccounts = Set<String>()
    @State private var writing = false
    @State private var files = [URL]()
    @State private var problem: String?
    @State private var plain = false
    @Environment(\.dismiss) var dismiss

    var total: Int { asset == .book ? model.index.order.count : (model.credentials?.count ?? 0) }
    var chosen: Set<String>? { entire ? nil : selection }
    var bookSet: Snapshot? { onlyNew ? comparison?.newBooks : selectedBooks }
    var accountIDs: Set<String> {
        guard let comparison else { return [] }
        return comparison.passwordSelection(within: selectedPasswords, includeUnchanged: includeUnchanged,
                                            replacements: changedAccounts)
    }
    var canWrite: Bool {
        guard comparison != nil, let ticket, ticket.available, ticket.backup.target == target,
              !writing, !model.busy else { return false }
        if asset == .book { return ticket.backup.purpose == .bookmarks && bookSet?.items.isEmpty == false }
        guard let passwordSession else { return false }
        return ticket.backup.purpose == .passwords && passwordSession.epoch == model.lockEpoch
            && passwordSession.grant === model.passwordPublication && model.unlocked && !model.legacyVault
            && model.accountsReady && !accountIDs.isEmpty && plain
    }

    var body: some View {
        Group {
            if !files.isEmpty, let ticket {
                TransferDone(target: target, asset: asset, files: files, backup: ticket.backup, problem: problem)
            } else if backingUp {
                BackupStep(model: model, target: target, purpose: asset == .book ? .bookmarks : .passwords,
                           passwordSelection: asset == .password ? selectedPasswords : nil) {
                    backingUp = false
                } complete: { ticket in
                    self.ticket = ticket
                    backingUp = false
                    if asset == .password {
                        passwordSession = (model.lockEpoch, model.passwordPublication)
                        comparison = ticket.passwordComparison
                        if comparison == nil { problem = "密码差异未能核对，请重新备份。" }
                    } else { compareBookmarks(ticket) }
                }
            } else if let ticket {
                finalStep(ticket)
            } else { selectionStep }
        }.padding(25).frame(width: 650, height: 634)
            .interactiveDismissDisabled(writing || model.busy)
            .onChange(of: model.passwordDeadline) { old, next in
                guard asset == .password, old != nil, next == nil, files.isEmpty,
                      passwordSession != nil, !writing else { return }
                reset()
                problem = "密码授权已结束。原备份保留，请重新核对目标并备份后再导出。"
            }
    }
    var selectionStep: some View {
        VStack(alignment: .leading, spacing: 19) {
            SheetHeader(icon: "square.and.arrow.up", title: "导出\(asset.title)到浏览器", subtitle: "选定目标，备份现状，再根据差异生成导入文件。")
            Text("目标浏览器").captionLabel()
            BrowserChoice(selection: $target)
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle("导出范围")
                if let selection {
                    Picker("导出范围", selection: $entire) {
                        Text("\(filtered ? "筛选结果" : model.selection.isEmpty ? "当前目录" : "已选") \(selection.count) 项").tag(false)
                        Text("全部 \(total) 项").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                } else {
                    Text("资料库中的全部 \(total) 项").font(.system(size: 14, weight: .medium))
                }
                if asset == .book {
                    Text(chosen == nil ? "保留资料库中的全部文件夹和书签。" : filtered
                         ? "仅导出符合筛选条件的项目及其上级目录，不包含隐藏的子项。"
                         : "所选文件夹包含所有子项，包括被筛选隐藏的书签。单选书签会保留其上级目录。").note()
                } else {
                    Text("网站、用户名和密码会按 \(target.title) 的格式写入 CSV，超出单个文件限制时分批生成。").note()
                }
            }.frame(maxWidth: .infinity, alignment: .leading).card()
            Hint(text: "本次需要 \(target.title) 现有的书签和密码各一份。加密备份通过校验后，双栖会比对内容，默认仅导出缺少的项目。", icon: "shield.lefthalf.filled", color: .ocean)
            Text("浏览器文件导入通常只合并数据。改名、覆盖和删除需在回写清单中另行核对。").note()
            Spacer()
            if let problem { Hint(text: problem, color: .rust) }
            HStack {
                Button("取消") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Spacer()
                Button("下一步 · 备份目标") { select() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
                    .disabled(total == 0)
            }
        }
    }
    @ViewBuilder func finalStep(_ token: BackupTicket) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            SheetHeader(icon: "square.and.arrow.up", title: "生成 \(target.title) 的导入文件", subtitle: "请确认范围。选择文件名后才会写到磁盘。")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    BackupSummary(ticket: token)
                    if let comparison {
                        if let issue = comparison.ambiguity {
                            Hint(text: issue, color: .ember)
                            Text("双栖无法确定哪些书签已经存在。可关闭并整理目录，或在下方确认导出所选范围的全部项目。").note()
                            Toggle("我了解可能产生重复，仍导出所选的全部 \(comparison.total) 项", isOn: Binding(
                                get: { !onlyNew }, set: { onlyNew = !$0 }
                            )).toggleStyle(.checkbox)
                        } else {
                            HStack {
                                StatLabel(label: asset == .book ? "所选项及目录" : "所选账号", count: comparison.total)
                                StatLabel(label: "目标缺少", count: comparison.newCount, color: .ocean)
                                StatLabel(label: "已存在", count: comparison.same)
                                if asset == .password { StatLabel(label: "密码不同", count: comparison.differing.count, color: .ember) }
                            }
                            if asset == .password {
                                if comparison.same > 0 {
                                    Toggle("同时导出密码相同的 \(comparison.same) 个账号", isOn: $includeUnchanged)
                                        .toggleStyle(.checkbox)
                                }
                                if !comparison.differing.isEmpty { conflictRows(comparison.differing) }
                                Text("本次导出 · 新增 \(comparison.newCount)  ·  相同 \(includeUnchanged ? comparison.same : 0)  ·  密码不同 \(changedAccounts.count)").captionLabel()
                                Hint(text: "将生成含有明文密码的 CSV。请保存至本机非同步目录，导入核对后立即删除。", icon: "lock.open", color: .ember)
                                Toggle("我了解明文风险，确认导出 \(accountIDs.count) 个账号", isOn: $plain)
                                    .toggleStyle(.checkbox).disabled(accountIDs.isEmpty)
                            } else {
                                Toggle("只导出目标中缺少的项目", isOn: $onlyNew).toggleStyle(.checkbox)
                                Text("将写出 \(bookSet?.items.count ?? 0) 个项目，包含必要的上级目录。目标浏览器可能产生同名文件夹。").note()
                            }
                            if comparison.newCount == 0 && onlyNew && !includeUnchanged && comparison.differing.isEmpty {
                                Text("目标中没有缺少的项目，可直接关闭。").note()
                            }
                        }
                    } else if writing { ProgressView("正在核对目标已有数据…") }
                    if let problem { Hint(text: problem, color: .rust) }
                }.padding(.vertical, 3).padding(.trailing, 4)
            }.scrollBounceBehavior(.basedOnSize)
            DividerLine()
            HStack {
                Button("关闭") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button("重新备份") { reset(); backingUp = true }.buttonStyle(.lightAction)
                Spacer()
                if writing { ProgressView().controlSize(.small) }
                Button(asset == .book ? "保存 HTML…" : "保存明文 CSV…") { save(token) }
                    .buttonStyle(.primary).disabled(!canWrite)
            }
        }.disabled(writing)
            .onChange(of: onlyNew) { _, _ in plain = false }
            .onChange(of: includeUnchanged) { _, _ in plain = false }
            .onChange(of: changedAccounts) { _, _ in plain = false }
    }
    @ViewBuilder private func conflictRows(_ ids: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("密码不同 · 额外导出 \(changedAccounts.count) / \(ids.count) 个账号").captionLabel()
                Spacer()
                Button(changedAccounts == ids ? "全部取消" : "全部选中") {
                    changedAccounts = changedAccounts == ids ? [] : ids
                }.buttonStyle(.smallAction)
            }
            Text("勾选要带到浏览器的本机版本。浏览器可能保留原值或提示覆盖，请逐个核对。").note()
            LazyVStack(alignment: .leading, spacing: 7) {
                ForEach((model.credentials ?? []).filter { ids.contains($0.id) }) { item in
                    Toggle(isOn: Binding(get: { changedAccounts.contains(item.id) }, set: { active in
                        if active { changedAccounts.insert(item.id) } else { changedAccounts.remove(item.id) }
                    })) {
                        HStack {
                            Text(item.origin).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(item.label).foregroundStyle(Color.quiet).lineLimit(1).truncationMode(.middle)
                        }.help(item.origin + "  ·  " + item.label)
                    }.toggleStyle(.checkbox)
                }
            }
        }.card(padding: 12)
    }
    func reset() {
        ticket = nil
        passwordSession = nil
        problem = nil
        comparison = nil
        changedAccounts.removeAll()
        includeUnchanged = false
        plain = false
        onlyNew = true
    }
    func select() {
        do {
            if asset == .book {
                selectedBooks = try model.index.selection(chosen, includeDescendants: !filtered)
            } else {
                let selected = chosen ?? Set((model.credentials ?? []).map(\.id))
                try model.requirePasswordExport(model.lockEpoch, selection: selected)
                selectedPasswords = selected
            }
            problem = nil
            backingUp = true
        } catch { problem = error.localizedDescription }
    }
    func compareBookmarks(_ token: BackupTicket) {
        guard let directory = model.store?.directory, let books = selectedBooks else { return }
        writing = true
        Task {
            defer { writing = false }
            do {
                let generation = model.lockEpoch
                let data = try await Task.detached(priority: .userInitiated) {
                    let target = try BrowserBackupStore(directory: directory).read(token.backup.id)
                    return try ExportComparison.bookmarks(books, backup: target)
                }.value
                guard generation == model.lockEpoch, ticket === token else { return }
                comparison = data
            } catch { problem = error.localizedDescription }
        }
    }
    private func requirePasswordSave(_ token: BackupTicket, browser: VaultBrowser,
                                     ids: Set<String>, epoch: UUID) throws -> PublicationGuard {
        guard let passwordSession, passwordSession.epoch == epoch, ticket === token, token.available,
              token.backup.target == browser, token.backup.purpose == .passwords, target == browser,
              plain, !ids.isEmpty, ids == accountIDs else {
            throw Problem("目标、备份或明文导出范围已变化，请重新核对。")
        }
        try model.requirePasswordExport(epoch, selection: selectedPasswords, grant: passwordSession.grant)
        return passwordSession.grant
    }
    func save(_ token: BackupTicket) {
        let generation = model.lockEpoch
        let browser = target, ids = accountIDs
        guard canWrite, ticket === token, let path = Pick.destination(asset, target: browser),
              generation == model.lockEpoch, ticket === token, browser == target, ids == accountIDs,
              canWrite, case let .outbound(requested, _, _) = model.panel, requested == asset else { return }
        writing = true
        model.busy = true
        Task {
            defer { writing = false; model.busy = false }
            do {
                if asset == .book, let books = bookSet {
                    let permission = model.publication
                    try await Task.detached(priority: .userInitiated) {
                        let data = try BookmarkHTML.export(books)
                        try token.exportBookmarks(data, for: browser, to: path, authorization: permission)
                    }.value
                    files = [path]
                    try model.change(.outbound, "为 \(browser.title) 生成 \(books.items.count) 项书签和文件夹，待浏览器导入") {
                        $0.noteExport(Set(books.items.map(\.id)), target: browser)
                    }
                } else if asset == .password {
                    // Backing up the target already started this fixed window.
                    // Never renew it from a save panel left open past expiry.
                    let permission = try requirePasswordSave(token, browser: browser, ids: ids, epoch: generation)
                    let vault = Vault(localStore: model.localPasswords)
                    let batches = try await Task.detached(priority: .userInitiated) {
                        try vault.exportCSVBatches(for: browser, ids: ids)
                    }.value
                    guard try requirePasswordSave(token, browser: browser, ids: ids, epoch: generation) === permission else {
                        throw Problem("密码授权已变化，请重新核对并备份。")
                    }
                    files = try await Task.detached(priority: .userInitiated) {
                        try token.exportPasswords(batches, for: browser, to: path, authorization: permission)
                    }.value
                    try await model.exportedPasswords(ids, target: browser)
                }
            } catch { problem = error.localizedDescription + (token.available || !files.isEmpty ? "" : " 再次尝试前，请重新备份。") }
        }
    }
}

struct RestoreSheet: View {
    @ObservedObject var model: AppModel
    let ref: BrowserBackup
    @State private var asset: Asset
    init(model: AppModel, ref: BrowserBackup) {
        self.model = model
        self.ref = ref
        _asset = State(initialValue: ref.bookmarksEmpty ? .password : .book)
    }
    @State private var backing = false
    @State private var ticket: BackupTicket?
    @State private var files: [URL] = []
    @State private var problem: String?
    @State private var warning = false
    @Environment(\.dismiss) var dismiss
    var body: some View {
        Group {
            if !files.isEmpty, let ticket {
                TransferDone(target: ref.target, asset: asset, files: files, backup: ticket.backup)
            } else if backing {
                BackupStep(model: model, target: ref.target, purpose: .restore, initialAlias: ref.profile ?? "") {
                    backing = false
                } complete: { ticket in self.ticket = ticket; backing = false }
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    SheetHeader(icon: "clock.arrow.circlepath", title: "从备份找回原始文件",
                                subtitle: ref.recordIdentity)
                    if let ticket { BackupSummary(ticket: ticket) }
                    Picker("取出内容", selection: $asset) {
                        if !ref.bookmarksEmpty { Text("书签 HTML · \(ref.bookmarkCount) 条").tag(Asset.book) }
                        if !ref.passwordsEmpty { Text("密码 CSV · \(ref.passwordCount) 条").tag(Asset.password) }
                    }.pickerStyle(.segmented).labelsHidden().disabled(ticket != nil)
                    Hint(text: "先备份目标当前的两项数据，再解密并取出所选原始文件。需你在浏览器导入、复核冲突并移除不需要的新增项。此操作不会清空或自动回滚整套浏览器配置。")
                    if asset == .password {
                        Toggle("我了解恢复的密码 CSV 为明文，会在核对后删除", isOn: $warning).toggleStyle(.checkbox)
                    }
                    if let problem { Hint(text: problem, color: .rust) }
                    Spacer()
                    HStack {
                        Button("取消") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                        Spacer()
                        if let ticket, ticket.available {
                            Button("验证身份并取出文件…") { recover(ticket) }.buttonStyle(.primary)
                                .disabled(asset == .password && !warning)
                        } else {
                            Button("先备份当前数据") { problem = nil; backing = true }.buttonStyle(.primary)
                        }
                    }
                }.disabled(model.busy)
            }
        }.padding(25).frame(width: 650, height: 634).interactiveDismissDisabled(model.busy)
    }
    func recover(_ token: BackupTicket) {
        let generation = model.lockEpoch
        guard !model.busy, let path = Pick.destination(asset, target: ref.target, restore: true),
              generation == model.lockEpoch, case .restoreBackup = model.panel else { return }
        model.busy = true
        Task {
            defer { model.busy = false }
            do {
                try await model.authorize("解密并取出 \(ref.target.title) 的\(asset.title)原件")
                let secret = asset == .password
                let permission = model.publication
                try await Task.detached { try token.recover(ref, passwords: secret, to: path, authorization: permission) }.value
                model.log(.restore, "已取出 \(ref.target.title) 的\(asset.title)原件，待浏览器导入")
                files = [path]
            } catch { problem = error.localizedDescription }
        }
    }
}
