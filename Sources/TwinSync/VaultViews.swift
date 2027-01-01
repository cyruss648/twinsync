import SwiftUI
import AppKit
import SyncCore

struct VaultPage: View {
    @ObservedObject var model: AppModel
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 16) {
            if let request = model.fill { requestHeader(request) }
            if model.demo {
                EmptyNote(icon: "key", title: "示例资料库不提供密码", message: "结束体验后可查看本机账号。")
            } else if !model.accountsReady {
                accountStatus
            } else if let request = model.fill {
                fillAccounts(request)
            } else {
                if !model.originFilter.isEmpty {
                    HStack {
                        Glyph(name: "globe", tint: .ocean, size: 33)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.originFilter).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                            Text("只查看此网站的登录信息").note()
                        }
                        Spacer()
                        Button("显示所有账号") {
                            model.originFilter = ""
                            model.vaultBrowserFilter = nil
                            model.selection = []
                        }.buttonStyle(.smallAction).disabled(model.busy)
                    }.card(padding: 13).padding(.horizontal, 27)
                }
                managedAccounts
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.lockEpoch) {
            guard !model.demo else { return }
            _ = await model.loadAccountList()
        }
        .overlay {
            if targeted && model.canPresent {
                RoundedRectangle(cornerRadius: 15).strokeBorder(Color.iris, lineWidth: 2).padding(15)
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            guard model.canPresent, !model.demo, files.count == 1, let file = files.first,
                  file.isFileURL, file.pathExtension.lowercased() == "csv" else { return false }
            model.inbound(.password, url: file)
            return true
        } isTargeted: { targeted = $0 && model.canPresent && !model.demo }
    }

    @ViewBuilder private var accountStatus: some View {
        if let error = model.accountLoadError {
            EmptyNote(icon: "exclamationmark.triangle", title: "无法读取账号列表", message: error)
            Button("重试") { Task { _ = await model.loadAccountList() } }
                .buttonStyle(.primary).disabled(model.busy)
            Spacer(minLength: 54)
        } else {
            ProgressView("正在读取本机账号…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func requestHeader(_ request: CredentialRequest) -> some View {
        HStack(spacing: 12) {
            BrowserIcon(browser: request.session.side.browser, size: 36)
            VStack(alignment: .leading, spacing: 5) {
                Text("\(request.session.side.title) 请求填入 · 配置 \(String(request.session.instance.prefix(8)))")
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.quiet)
                Text(request.origin).font(.system(size: 15, weight: .semibold))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let seconds = max(0, Int(ceil(request.expires.timeIntervalSince(tick.date))))
                Text("\(seconds) 秒").monospacedDigit().note()
            }
            Button("取消请求") { model.cancelFill() }
                .buttonStyle(.smallAction).keyboardShortcut(.cancelAction)
        }.card(padding: 14).padding(.horizontal, 27)
    }

    /// Keep fill mode independent of the table. A table selection, double click,
    /// contextual action, or stale search cannot open another credential here.
    @ViewBuilder private func fillAccounts(_ request: CredentialRequest) -> some View {
        let accounts = model.visibleCredentials
        VStack(alignment: .leading, spacing: 5) {
            Label("每次填入都需验证。请核对网站和账号，填入后不会自动提交表单。", systemImage: "lock.shield")
                .note()
            if model.legacyVault {
                Text("读取旧版密码时，系统钥匙串可能另行请求授权。").note()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28)
        if accounts.isEmpty {
            EmptyNote(icon: "key", title: "此网站没有可填入的账号",
                      message: "只匹配相同协议、域名和端口。请取消请求，再到密码库导入账号。")
            Spacer(minLength: 54)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(accounts) { item in
                        HStack(spacing: 12) {
                            Glyph(name: "person.fill", tint: .ocean, size: 32)
                            Text(item.label).font(.system(size: 14, weight: .medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("验证并填入") { model.sendCredential(item, for: request) }
                                .buttonStyle(.primary).disabled(model.busy)
                        }.card(padding: 14)
                    }
                }.padding(.trailing, 3)
            }.padding(.horizontal, 27).padding(.bottom, 24)
        }
    }

    @ViewBuilder private var accessStatus: some View {
        if model.unlocked, let deadline = model.passwordDeadline {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = max(Duration.zero, ContinuousClock.now.duration(to: deadline))
                let time = remaining.formatted(.time(pattern: .minuteSecond(
                    padMinuteToLength: 2, fractionalSecondsLength: 0, roundFractionalSeconds: .up)))
                Tag(text: "已验证 · \(time)", color: .ocean).monospacedDigit()
            }
            Text(model.legacyVault ? "可逐条查看或复制密码" : "可直接查看、复制或导出密码").note()
        } else {
            Tag(text: "密码受保护", color: .ocean)
            Text(model.legacyVault ? "首次查看或复制时验证，10 分钟内有效。" : "首次查看、复制或导出时验证，10 分钟内有效。").note()
        }
    }

    private var legacyNotice: some View {
        HStack(spacing: 12) {
            Glyph(name: "key.fill", tint: .ember, size: 33)
            VStack(alignment: .leading, spacing: 5) {
                Text("旧版密码库只读，无法批量导出。读取单条密码时，钥匙串可能另行请求授权。")
                    .font(.system(size: 13, weight: .medium))
                Text("点「导入密码」，选择完整的密码 CSV 建立新版密码库。旧库会保留在本机。")
                    .note().fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("导入密码") { model.inbound(.password) }
                .buttonStyle(.smallAction).disabled(!model.canPresent)
        }.card(padding: 13).padding(.horizontal, 27)
    }

    @ViewBuilder private var managedAccounts: some View {
        let accounts = model.visibleCredentials
        if model.legacyVault { legacyNotice }
        HStack(spacing: 9) {
            accessStatus
            Spacer()
            if model.indexReady {
                Menu {
                    Button("全部来源") { choose(nil) }
                    ForEach(VaultBrowser.choices) { browser in
                        Button(browser.title) { choose(browser) }
                    }
                } label: { Label(model.vaultBrowserFilter?.title ?? "关联浏览器", systemImage: "line.3.horizontal.decrease") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(!model.canPresent)
            }
            if model.unlocked {
                Button { model.lock() } label: { Label("结束密码授权", systemImage: "lock") }
                    .buttonStyle(.smallAction).help("下次访问密码时重新验证，仍可浏览账号列表")
            }
        }.padding(.horizontal, 28)
        if accounts.isEmpty {
            EmptyNote(icon: "key", title: "没有符合条件的账号",
                      message: model.legacyVault ? "请调整搜索条件或显示所有账号。" : "可以从浏览器导出的 CSV 导入，也可以手动添加网站、账号和密码。")
            if !model.legacyVault {
                Button { model.newItem() } label: { Label("添加密码", systemImage: "plus") }
                    .buttonStyle(.primary).disabled(!model.canPresent)
            }
            Spacer(minLength: 54)
        } else {
            accountTable(accounts)
        }
        HStack {
            Text(model.selection.isEmpty ? "\(accounts.count) 个账号" : "已选 \(model.selection.count) 个账号").note()
            Spacer()
            Text("点眼睛查看单条密码，15 秒后自动隐藏。").note()
        }.padding(.horizontal, 27).padding(.bottom, 20)
    }

    private func choose(_ browser: VaultBrowser?) {
        guard model.canPresent, model.indexReady else { return }
        model.vaultBrowserFilter = browser
        model.selection = []
    }

    private func accountTable(_ accounts: [VaultItem]) -> some View {
        Table(accounts, selection: $model.selection) {
            TableColumn("网站") { item in
                HStack(spacing: 9) {
                    let host = URL(string: item.origin)?.host ?? item.origin
                    Monogram(title: host, site: item.origin)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(host).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                        Text(item.origin).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.middle)
                    }
                }.frame(height: 51).help(item.origin)
            }.width(min: 180, ideal: 242)
            TableColumn("账号") { item in
                Text(item.label).lineLimit(1).truncationMode(.middle).help(item.label)
            }.width(min: 100, ideal: 180)
            TableColumn("关联浏览器") { item in
                if model.indexReady {
                    Origins(targets: model.reminders.origins[item.sourceKey] ?? [])
                } else {
                    Text("未读取").note().help("尚未读取浏览器关联信息")
                }
            }.width(min: 90, ideal: 105, max: 126)
            TableColumn("操作") { item in
                HStack(spacing: 0) {
                    IconButton(title: "查看密码", symbol: "eye", color: .ocean) { inspect(item) }
                    IconButton(title: "复制密码，30 秒后清理", symbol: "doc.on.doc") { model.copySecret(item) }
                    if !model.legacyVault {
                        IconButton(title: "编辑密码", symbol: "pencil") { edit(item) }
                        IconButton(title: "永久删除本机密码", symbol: "trash", color: .rust) { model.deleteAccount(item) }
                    }
                }.disabled(!model.canPresent)
            }.width(132)
        }.tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            if model.canPresent {
                if ids.count == 1, let item = accounts.first(where: { ids.contains($0.id) }) {
                    Button("查看密码…") { inspect(item) }
                    Button("复制密码…") { model.copySecret(item) }
                    if !model.legacyVault {
                        Button("编辑…") { edit(item) }
                        Button("永久删除…", role: .destructive) { model.deleteAccount(item) }
                        Divider()
                    }
                }
                if !model.legacyVault {
                    Button("导出所选账号…") {
                        guard model.canPresent, !ids.isEmpty, ids.isSubset(of: Set(model.visibleCredentials.map(\.id))) else { return }
                        model.selection = ids
                        model.outbound(.password)
                    }.disabled(ids.isEmpty)
                }
            }
        } primaryAction: { ids in
            if ids.count == 1, let item = accounts.first(where: { ids.contains($0.id) }) { edit(item) }
        }.padding(.horizontal, 14)
    }

    private func inspect(_ item: VaultItem) {
        guard model.canPresent, model.accountsReady, !model.demo, model.page == .vault,
              model.visibleCredentials.contains(where: { $0.id == item.id }) else { return }
        model.panel = .inspectPassword(item, UUID())
    }
    private func edit(_ item: VaultItem) {
        guard model.canPresent, model.accountsReady, !model.demo, !model.legacyVault, model.page == .vault,
              model.visibleCredentials.contains(where: { $0.id == item.id }) else { return }
        model.panel = .password(item, origin: item.origin)
    }
}

struct PasswordEditor: View {
    @ObservedObject var model: AppModel
    let old: VaultItem?
    @State var origin: String
    @State private var username = ""
    @State private var password = ""
    @State private var visible = false
    @StateObject private var peek = SavedPasswordPeek()
    private var canEdit: Bool {
        model.accountsReady && !model.legacyVault && !model.demo && model.fill == nil
    }
    private var revealed: String? {
        guard let old, model.unlocked else { return nil }
        return peek.password(for: SavedPasswordContext(accountID: old.id, epoch: model.lockEpoch,
                                                       inspection: nil))
    }
    @State private var revealID = UUID()
    @State private var editorEpoch: UUID?
    @State private var problem: String?
    @State private var reading = false
    @State private var confirmSite = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "key.fill", title: old == nil ? "添加登录信息" : "编辑登录信息",
                        subtitle: "账号和密码保存在这台 Mac 的双栖密码库中。", tint: .ocean)
            VStack(alignment: .leading, spacing: 7) {
                Text("网站").captionLabel()
                TextField("https://example.com", text: $origin).field().onChange(of: origin) { _, _ in hidePassword() }
                if let normalized = try? Vault.normalizedOrigin(for: origin) {
                    Text("保存为 \(normalized)" + (normalized.hasPrefix("http://") ? "  ·  HTTP 站点不能使用扩展填入" : "")).note()
                } else { Text("请包含协议，保存时会去掉路径和查询参数。").note() }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("账号").captionLabel()
                TextField("用户名或邮箱，可留空", text: $username).field().onChange(of: username) { _, _ in hidePassword() }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("密码").captionLabel()
                HStack(spacing: 5) {
                    Group {
                        if let revealed {
                            ProtectedPasswordText(secret: revealed).frame(height: 18)
                        } else if visible { TextField("密码", text: $password).privacySensitive() }
                        else { SecureField(old == nil ? "输入新密码" : "留空沿用原密码", text: $password) }
                    }.field()
                    IconButton(title: visible || revealed != nil ? "隐藏" : "显示",
                               symbol: visible || revealed != nil ? "eye.slash" : "eye") { showSecret() }
                    Button("随机生成") {
                        do {
                            password = try Vault.generatePassword()
                            peek.hide()
                            visible = true
                            revealID = UUID()
                        } catch { problem = error.localizedDescription }
                    }.buttonStyle(.smallAction)
                }
                if old != nil {
                    Text(revealed == nil ? "只更新本机副本。更改网站实际密码请前往该网站。" : "正在查看原密码。请先隐藏，再输入新密码。").note()
                }
            }
            if let problem { Hint(text: problem, color: .rust) }
            HStack {
                if reading || model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button(model.unlocked ? "保存" : "验证并保存") {
                    hidePassword()
                    if let old, (try? Vault.normalizedOrigin(for: origin)) != old.origin { confirmSite = true }
                    else { save() }
                }.buttonStyle(.primary).keyboardShortcut(.defaultAction).disabled(origin.isEmpty || (old == nil && password.isEmpty))
            }
        }.padding(25).frame(width: 493)
            .onAppear { editorEpoch = model.lockEpoch; username = old?.username ?? "" }
            .onDisappear { clear() }
            .onChange(of: model.lockEpoch) { _, _ in clear() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                visible = false
                peek.lostFocus()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                visible = false
                peek.lostFocus()
            }
            .task(id: revealID) {
                guard visible else { return }
                let token = revealID
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                if revealID == token { visible = false }
            }
            .disabled(model.busy || reading || !canEdit)
            .interactiveDismissDisabled(model.busy || reading)
            .alert("将登录信息更换到另一个网站？", isPresented: $confirmSite) {
                Button("取消", role: .cancel) {}
                Button("更换网站") { save() }
            } message: { Text("更改网站后，密码可能用于新站点的填入。请核对新网址的协议、域名和端口。") }
    }

    private func clear() {
        editorEpoch = nil
        password = ""
        username = ""
        hidePassword()
        confirmSite = false
    }

    private func hidePassword() {
        peek.hide()
        visible = false
    }

    private func showSecret() {
        guard let epoch = editorEpoch, epoch == model.lockEpoch, !reading, !model.busy, canEdit else { return }
        if revealed != nil { peek.hide(); return }
        if visible || !password.isEmpty || old == nil { visible.toggle(); revealID = UUID(); return }
        guard let old, (try? Vault.normalizedOrigin(for: origin)) == old.origin,
              username.utf8.elementsEqual(old.username.utf8) else {
            problem = "请先核对原网站和账号，再查看密码。"
            return
        }
        guard let window = NSApp.keyWindow, window.isSheet else { return }
        reading = true
        Task {
            defer { reading = false }
            do {
                try await model.revealSecret(old, epoch: epoch, window: window, using: peek)
                problem = nil
            } catch {
                if editorEpoch == epoch, model.lockEpoch == epoch { problem = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard let epoch = editorEpoch, epoch == model.lockEpoch, !reading, !model.busy, canEdit else { return }
        reading = true
        Task {
            defer { reading = false }
            do {
                try await model.editSecret(old, origin: origin, username: username, value: password, epoch: epoch)
                guard editorEpoch == epoch, model.lockEpoch == epoch else { return }
                clear()
                dismiss()
            } catch {
                if editorEpoch == epoch, model.lockEpoch == epoch { problem = error.localizedDescription }
            }
        }
    }
}
