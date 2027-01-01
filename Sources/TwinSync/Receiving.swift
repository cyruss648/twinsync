import SwiftUI
import AppKit
import SyncCore
import UniformTypeIdentifiers

@MainActor
enum Pick {
    static func source(_ asset: Asset) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择浏览器导出的\(asset.title)文件"
        panel.prompt = "选择"
        panel.allowedContentTypes = [asset.fileType]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        return panel.runModal() == .OK ? panel.url : nil
    }
    static func destination(_ asset: Asset, target: VaultBrowser, restore: Bool = false) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [asset.fileType]
        panel.nameFieldStringValue = "TwinSync-\(target.title)-\(restore ? "恢复" : "")\(asset.title)-\(Int(Date().timeIntervalSince1970)).\(asset.fileFormat.lowercased())"
        panel.title = asset == .book ? "保存 HTML 书签" : "保存明文 CSV · 请选择未开启云同步的本机位置"
        panel.prompt = "保存新文件"
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

@MainActor
final class Receiving: ObservableObject {
    @Published private var choices: [Asset: ReceiptChoice] = [:]
    private var pendingOpen: Task<Void, Never>?
    var bookURL: URL? { url(.book) }
    var passURL: URL? { url(.password) }
    var emptyBooks: Bool { empty(.book) }
    var emptyPasswords: Bool { empty(.password) }
    var identities: [Asset: TransferIdentity] { choices.compactMapValues(\.identity) }
    @Published var inbox: TransferInbox?
    @Published var status = ""
    @Published var opening = false
    @Published var cleanAfterVerification = true
    @Published var approved = false
    @Published var includeRemoved = false
    @Published var profile = ""
    @Published var busy = false
    @Published var problem = ""
    private func extensions(_ asset: Asset) -> Set<String> {
        asset == .book ? ["html", "htm"] : ["csv"]
    }
    private func matches(_ asset: Asset) -> [URL] {
        inbox?.matches(extensions: extensions(asset)) ?? []
    }
    func validateSelection(_ asset: Asset) throws {
        guard let choice = choices[asset] else { throw Problem("请先选择文件。") }
        try choice.validate(matches: matches(asset))
    }

    func url(_ asset: Asset) -> URL? { choices[asset]?.file }
    func empty(_ asset: Asset) -> Bool { choices[asset]?.empty == true }
    @discardableResult
    func set(_ asset: Asset, url: URL?, detected: Bool = false) -> Bool {
        approved = false
        includeRemoved = false
        problem = ""
        status = ""
        var choice = ReceiptChoice()
        defer { choices[asset] = choice }
        guard let url else { choice.invalidate(); return false }
        do {
            try choice.select(url, extensions: extensions(asset), detected: detected)
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
    func setEmpty(_ asset: Asset, confirmed: Bool) {
        approved = false
        problem = ""
        choices[asset, default: ReceiptChoice()].declareEmpty(confirmed)
    }
    var ready: Bool { !opening && (bookURL != nil || emptyBooks) && (passURL != nil || emptyPasswords) && approved }
    func clearForNewSource(_ model: AppModel) {
        finish(model)
        inbox = nil
        choices = [:]
        approved = false
        includeRemoved = false
        status = ""
        problem = ""
    }
    func makeInbox(_ model: AppModel) throws -> TransferInbox {
        if let inbox { return inbox }
        guard let store = model.store else { throw Problem("接收文件夹不可用。") }
        let inbox = try TransferInbox(parent: store.directory)
        self.inbox = inbox
        return inbox
    }
    func scan(assets: [Asset]) {
        guard let inbox, !busy, !opening else { return }
        for kind in assets {
            if let _ = url(kind) {
                do { try validateSelection(kind) }
                catch {
                    set(kind, url: nil)
                    problem = "接收文件有更新，请手动选择最新的 \(kind.fileFormat) 文件。"
                }
                continue
            }
            if choices[kind]?.requiresSelection == true { continue }
            let matches = inbox.matches(extensions: kind == .book ? ["htm", "html"] : ["csv"])
            if matches.count == 1, let file = matches.first {
                if set(kind, url: file, detected: true) {
                    status = "已收到\(kind.title)文件。请核对来源和文件名。"
                }
            } else if matches.count > 1 {
                set(kind, url: nil)
                status = "接收文件夹有多个\(kind.fileFormat) 文件，请手动选择正确的一份。"
            }
        }
    }
    func copyPath(_ model: AppModel) throws {
        let inbox = try makeInbox(model)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(inbox.url.path, forType: .string)
        status = "已复制接收路径。在浏览器保存窗口按 ⇧⌘G，粘贴路径并回车。"
    }
    func open(_ browser: VaultBrowser, kind: Asset, model: AppModel, trigger: Bool = false) {
        guard !opening, !busy else { return }
        opening = true
        if trigger {
            approved = false
            includeRemoved = false
            choices[kind] = ReceiptChoice()
            if !matches(kind).isEmpty { choices[kind]?.invalidate() }
        }
        let epoch = model.lockEpoch
        pendingOpen = Task {
            defer {
                if !Task.isCancelled { opening = false; pendingOpen = nil }
            }
            do {
                try Task.checkCancellation()
                guard epoch == model.lockEpoch else { return }
                if trigger { try copyPath(model) }
                if kind == .password {
                    let result = try await (trigger ? BrowserEntry.beginPasswordExport(browser) : BrowserEntry.openPasswords(browser))
                    try Task.checkCancellation()
                    guard epoch == model.lockEpoch else { return }
                    status = result
                    if trigger { status += " 接收路径已复制，请在保存窗口按 ⇧⌘G 后粘贴。" }
                    if choices[kind]?.requiresSelection == true { status += " 请手动选择本次新文件。" }
                } else {
                    browser.open(for: kind)
                    status = browser.instructions(what: kind, importing: true)
                }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
    func clean(_ url: URL?, data: Data?) -> Bool {
        guard let url, let data, let inbox, cleanAfterVerification,
              url.deletingLastPathComponent().standardizedFileURL.path == inbox.url.standardizedFileURL.path else { return false }
        guard let identity = identities[url == bookURL ? .book : .password] else { return false }
        do { try inbox.removeVerified(url, expected: identity, contents: data); return true }
        catch { problem = error.localizedDescription; return false }
    }
    func cancelOpening() {
        pendingOpen?.cancel()
        pendingOpen = nil
        opening = false
    }
    func finish(_ model: AppModel) {
        cancelOpening()
        guard let inbox else { return }
        inbox.removeIfEmpty()
        if !inbox.matches(extensions: ["csv"]).isEmpty {
            model.notice("本次接收文件夹仍有明文 CSV。请到活动与备份中查看并清理。")
        }
    }
}

struct ReceiveRow: View {
    @ObservedObject var form: Receiving
    var asset: Asset
    var allowEmpty: Bool
    @State private var drag = false
    var body: some View {
        HStack(spacing: 11) {
            Glyph(name: asset.icon, tint: asset == .book ? .iris : .ocean, size: 33)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(asset.title) \(asset.fileFormat)").font(.system(size: 13.5, weight: .semibold))
                if let url = form.url(asset) {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).font(.system(size: 12)).foregroundStyle(Color.ocean).help(url.path)
                    if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                        Text("修改于 " + date.shortLabel).font(.system(size: 11)).foregroundStyle(Color.quiet)
                    }
                } else {
                    Text(form.empty(asset) ? "由你确认此项为空" : "拖入文件或点右侧选择").note()
                }
            }
            Spacer(minLength: 4)
            if allowEmpty {
                Toggle("确实无\(asset.title)", isOn: Binding(get: { form.empty(asset) },
                    set: { value in form.setEmpty(asset, confirmed: value) }))
                    .toggleStyle(.checkbox).font(.system(size: 12)).fixedSize()
            }
            Button(form.url(asset) == nil ? "选择文件" : "重新选择") {
                if let file = Pick.source(asset) { form.set(asset, url: file) }
            }.buttonStyle(.smallAction)
        }.card(padding: 12).disabled(form.opening)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(drag ? Color.iris : .clear, lineWidth: 2))
        .dropDestination(for: URL.self) { urls, _ in
            guard !form.busy, !form.opening else { return false }
            guard urls.count == 1, let file = urls.first else {
                form.set(asset, url: nil)
                form.problem = "请只拖入一份文件并重新核对。"
                return false
            }
            return form.set(asset, url: file)
        } isTargeted: { drag = $0 }
    }
}

struct ReceiveTools: View {
    @ObservedObject var form: Receiving
    @ObservedObject var model: AppModel
    let browser: VaultBrowser
    let kinds: [Asset]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                if kinds.contains(.password) {
                    Button("发起密码导出") { form.open(browser, kind: .password, model: model, trigger: true) }
                        .buttonStyle(.smallAction).help("只发起官方导出入口。请核对配置，验证和保存由你完成。")
                    Button("打开密码管理页") { form.open(browser, kind: .password, model: model) }.buttonStyle(.lightAction)
                } else {
                    Button("打开 \(browser.title)") { form.open(browser, kind: .book, model: model) }.buttonStyle(.smallAction)
                }
                Spacer(minLength: 1)
                if let inbox = form.inbox {
                    IconButton(title: "查看接收文件夹", symbol: "folder") { NSWorkspace.shared.open(inbox.url) }
                }
                Button("复制接收路径") {
                    do { try form.copyPath(model) } catch { form.problem = error.localizedDescription }
                }.buttonStyle(.smallAction)
            }.disabled(form.opening || form.busy)
            Text(form.status.isEmpty
                 ? "可选用本次专用文件夹。在浏览器的保存窗口按 ⇧⌘G，粘贴接收路径。双栖会识别放入的文件。"
                 : form.status).note().lineLimit(4)
        }
        .onChange(of: model.lockEpoch) { _, _ in form.cancelOpening() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in form.scan(assets: kinds) }
    }
}

private struct BackupCapture {
    let left: Data?
    let right: Data?
    let counts: BrowserBackupCounts
    let epoch: UUID
    let passwordGrant: PublicationGuard?
    var book: BrowserBackupInput { left.map(BrowserBackupInput.file) ?? .confirmedEmpty }
    var password: BrowserBackupInput { right.map(BrowserBackupInput.file) ?? .confirmedEmpty }
}

struct BackupStep: View {
    @ObservedObject var model: AppModel
    let target: VaultBrowser
    var purpose: BrowserBackupPurpose
    var initialAlias = ""
    var directSnapshot: Snapshot? = nil
    var passwordSelection: Set<String>? = nil
    var cancel: () -> Void
    var complete: (BackupTicket) -> Void
    @StateObject private var form = Receiving()
    @State private var askEmpty = false
    @State private var capture: BackupCapture?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: "externaldrive.badge.checkmark", title: "备份 \(target.title) 的现有数据",
                        subtitle: "请先从目标浏览器的同一配置导出两份完整文件。备份加密回读成功后才能继续。", tint: .ocean)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("目标配置").captionLabel()
                        TextField("可选，例如 个人 / 工作", text: $form.profile).field().disabled(purpose == .restore || purpose == .direct)
                            .onChange(of: form.profile) { _, _ in form.approved = false }
                    }
                    ReceiveRow(form: form, asset: .book, allowEmpty: true)
                    Text(target.instructions(what: .book, importing: true)).note()
                    ReceiveRow(form: form, asset: .password, allowEmpty: true)
                    Text(target.instructions(what: .password, importing: true)).note()
                    ReceiveTools(form: form, model: model, browser: target, kinds: [.book, .password])
                    if form.inbox != nil {
                        Toggle("验证后清理本次接收文件夹中已备份的原件", isOn: $form.cleanAfterVerification)
                            .toggleStyle(.checkbox).font(.system(size: 12))
                    }
                    Hint(text: "密码 CSV 是明文。其他位置的文件由你自行删除。备份保留导出文件原文，不涵盖浏览器未导出的通行密钥或会话。", icon: "lock.shield", color: .ember)
                    Toggle("我已核对 \(target.title) 的目标配置和最新完整数据，之后没有改动。", isOn: $form.approved)
                        .toggleStyle(.checkbox).font(.system(size: 13, weight: .medium))
                    if !form.problem.isEmpty { Hint(text: form.problem, color: .rust) }
                }.padding(.vertical, 3).padding(.trailing, 5)
            }.scrollBounceBehavior(.basedOnSize).disabled(form.busy)
            DividerLine()
            HStack {
                Button("返回", action: cancel).buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction).disabled(form.busy)
                Spacer()
                if form.busy { ProgressView().controlSize(.small); Text("正在验证备份…").note() }
                Button("加密备份并校验") {
                    preflight()
                }.buttonStyle(.primary).disabled(form.busy || !form.ready || model.busy)
            }
        }.onAppear { form.profile = initialAlias }
            .onDisappear { capture = nil; form.finish(model) }
            .onChange(of: model.passwordDeadline) { old, next in
                guard purpose == .passwords, old != nil, next == nil, askEmpty else { return }
                askEmpty = false
                capture = nil
                form.busy = false
                form.problem = "密码授权已结束，请重新确认目标文件并备份。"
            }
            .interactiveDismissDisabled(form.busy)
            .alert("请再次核对备份内容", isPresented: $askEmpty) {
                Button("返回检查", role: .cancel) { capture = nil; form.busy = false }
                Button("确认这是完整现状") { if let capture { create(capture) } }
            } message: {
                if let captured = capture {
                    let n = captured.counts
                    Text("目标为 \(target.title)，识别到书签 \(n.bookmarkCount) 条、文件夹 \(n.folderCount) 个、密码 \(n.passwordCount) 条。至少一项为空或没有可识别的记录。未提供文件的类别无法恢复原件。仅在核对目标完整数据后继续。")
                }
            }
    }

    private func requireApproval(_ epoch: UUID, grant: PublicationGuard?) throws {
        guard !Task.isCancelled, epoch == model.lockEpoch, form.busy, form.ready else {
            throw Problem("备份授权或选择已变化，请重新核对。")
        }
        if purpose == .passwords {
            guard let grant, let passwordSelection else { throw Problem("请重新选择需要导出的账号。") }
            try model.requirePasswordExport(epoch, selection: passwordSelection, grant: grant)
        }
    }

    private func preflight() {
        guard !model.busy, !form.busy, form.ready else { return }
        let generation = model.lockEpoch
        form.busy = true
        form.problem = ""
        Task {
            do {
                let grant: PublicationGuard?
                if purpose == .passwords {
                    guard let passwordSelection else { throw Problem("请选择需要导出的账号。") }
                    try model.requirePasswordExport(generation, selection: passwordSelection)
                    try await model.authorizePasswords("为 \(target.title) 加密备份并核对待导出的密码")
                    grant = model.passwordPublication
                } else {
                    try await model.authorize("为 \(target.title) 加密备份当前书签和密码")
                    grant = nil
                }
                try requireApproval(generation, grant: grant)
                try form.validateSelection(.book)
                try form.validateSelection(.password)
                let book = form.bookURL, pass = form.passURL
                let stamps = form.identities
                let missingBook = form.emptyBooks, missingPass = form.emptyPasswords
                let live = directSnapshot
                let value = try await Task.detached(priority: .userInitiated) {
                    let a = try book.map { try TransferFiles.read($0, limit: BookmarkHTML.maxBytes, expected: stamps[.book]) }
                    let b = try pass.map { try TransferFiles.read($0, limit: Vault.maxCSVBytes, expected: stamps[.password]) }
                    guard (a == nil) == missingBook, (b == nil) == missingPass else {
                        throw Problem("缺少目标浏览器当前的书签或密码文件。")
                    }
                    let books = a.map(BrowserBackupInput.file) ?? .confirmedEmpty
                    let passwords = b.map(BrowserBackupInput.file) ?? .confirmedEmpty
                    if let live { try BackupCoverage.verify(bookmarks: books, covers: live) }
                    let counts = try BrowserBackupStore.validate(bookmarks: books, passwords: passwords)
                    return BackupCapture(left: a, right: b, counts: counts, epoch: generation, passwordGrant: grant)
                }.value
                try requireApproval(generation, grant: grant)
                if value.counts.bookmarkCount == 0 || value.counts.passwordCount <= value.counts.invalidPasswords {
                    capture = value
                    askEmpty = true
                } else { create(value) }
            } catch { form.problem = error.localizedDescription; form.busy = false }
        }
    }

    private func create(_ value: BackupCapture) {
        capture = nil
        guard value.epoch == model.lockEpoch, let directory = model.store?.directory else { form.busy = false; return }
        Task {
            defer { form.busy = false }
            do {
                try requireApproval(value.epoch, grant: value.passwordGrant)
                try form.validateSelection(.book)
                try form.validateSelection(.password)
                let alias = form.profile, live = directSnapshot
                let selection = passwordSelection.map { (ids: $0, store: model.localPasswords) }
                let archive = BrowserBackupStore(directory: directory)
                let ticket = try await Task.detached(priority: .userInitiated) {
                    try BackupTicket.prepare(archive, target: target, profile: alias, purpose: purpose,
                                             bookmarks: value.book, passwords: value.password, directSnapshot: live,
                                             passwordSelection: selection)
                }.value
                try requireApproval(value.epoch, grant: value.passwordGrant)
                // The files and inbox can change while the archive is being
                // verified. Keep that archive, but never issue its write ticket.
                do {
                    try form.validateSelection(.book)
                    try form.validateSelection(.password)
                } catch {
                    form.approved = false
                    throw Problem("备份过程中源文件发生变化，已保留上一次读取的备份。请重新选择最新的完整文件。")
                }
                _ = form.clean(form.bookURL, data: value.left)
                if form.problem.isEmpty { _ = form.clean(form.passURL, data: value.right) }
                guard form.problem.isEmpty else {
                    form.approved = false
                    form.problem += " 加密备份已保留，未放行本次写回。请核对后重新备份。"
                    return
                }
                try requireApproval(value.epoch, grant: value.passwordGrant)
                model.log(.setup, "已加密并回读 \(target.title) 的书签和密码备份")
                complete(ticket)
            } catch { form.problem = error.localizedDescription }
        }
    }
}

struct BackupSummary: View {
    let ticket: BackupTicket
    var body: some View {
        let ref = ticket.backup
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(Color.ocean)
                Text("已备份并验证 \(ref.target.title)").font(.system(size: 13.5, weight: .semibold))
                if let alias = ref.profile { Text(alias).note().lineLimit(1) }
                Spacer()
                Text(ref.date.shortLabel).note()
            }
            Text("书签 \(ref.bookmarkCount)  ·  文件夹 \(ref.folderCount)  ·  密码 \(ref.passwordCount)  ·  备份 \(ref.id.uuidString.prefix(8))").note()
            if ref.skippedBookmarks + ref.invalidPasswords > 0 {
                Text("未识别 \(ref.skippedBookmarks + ref.invalidPasswords) 项，已保留在备份原文中。").note()
            }
            if ref.bookmarksEmpty || ref.passwordsEmpty {
                Text("由你声明为空的项目没有原始文件。").note()
            }
        }.padding(13).background(Color.ocean.opacity(0.065), in: RoundedRectangle(cornerRadius: 11))
    }
}
