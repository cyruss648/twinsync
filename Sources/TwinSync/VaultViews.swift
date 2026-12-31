import SwiftUI
import AppKit
import SyncCore

struct VaultPage: View {
    @ObservedObject var model: AppModel
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 16) {
            if let request = model.fill {
                requestHeader(request)
                if model.unlocked { fillAccounts(request) }
                else { locked }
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
                            model.touch()
                        }.buttonStyle(.smallAction).disabled(model.busy)
                    }.card(padding: 13).padding(.horizontal, 27)
                }
                if model.unlocked { managedAccounts }
                else { locked }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.selection) { _, _ in model.touch() }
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
        } isTargeted: { targeted = $0 && model.canPresent }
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
        HStack(spacing: 10) {
            Label("请核对网站和账号。验证后只填入当前页面，不会提交表单。", systemImage: "lock.shield")
                .note()
            Spacer()
            Button { model.lock() } label: { Label("锁定", systemImage: "lock") }.buttonStyle(.smallAction)
        }.padding(.horizontal, 28)
        if accounts.isEmpty {
            EmptyNote(icon: "key", title: "此网站没有可填入的账号",
                      message: "只匹配相同协议、域名和端口。请取消请求，再到密码库添加或导入账号。")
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

    @ViewBuilder private var managedAccounts: some View {
        let accounts = model.visibleCredentials
        HStack(spacing: 9) {
            Tag(text: "已解锁", color: .ocean)
            Text("点眼睛查看单条密码 · 2 分钟无操作后上锁").note()
            Spacer()
            Menu {
                Button("全部来源") { choose(nil) }
                ForEach(VaultBrowser.choices) { browser in
                    Button(browser.title) { choose(browser) }
                }
            } label: { Label(model.vaultBrowserFilter?.title ?? "关联浏览器", systemImage: "line.3.horizontal.decrease") }
                .menuStyle(.borderlessButton).fixedSize().disabled(!model.canPresent)
            Button { model.lock() } label: { Label("锁定", systemImage: "lock") }.buttonStyle(.smallAction)
        }.padding(.horizontal, 28)
        if accounts.isEmpty {
            EmptyNote(icon: "key", title: "没有符合条件的账号",
                      message: "可以从浏览器导出的 CSV 导入，也可以手动添加网站、账号和密码。")
            Button { model.newItem() } label: { Label("添加密码", systemImage: "plus") }
                .buttonStyle(.primary).disabled(!model.canPresent)
            Spacer(minLength: 54)
        } else {
            accountTable(accounts)
        }
        HStack {
            Text(model.selection.isEmpty ? "\(accounts.count) 个账号" : "已选 \(model.selection.count) 个账号").note()
            Spacer()
            Text("修改本机密码不会修改网站的实际登录密码。").note()
        }.padding(.horizontal, 27).padding(.bottom, 20)
    }

    private func choose(_ browser: VaultBrowser?) {
        guard model.canPresent else { return }
        model.vaultBrowserFilter = browser
        model.selection = []
        model.touch()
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
            TableColumn("关联浏览器") { item in Origins(targets: model.reminders.origins[item.sourceKey] ?? []) }
                .width(min: 90, ideal: 105, max: 126)
            TableColumn("操作") { item in
                HStack(spacing: 0) {
                    IconButton(title: "查看密码", symbol: "eye", color: .ocean) { inspect(item) }
                    IconButton(title: "复制密码，30 秒后清理", symbol: "doc.on.doc") { model.copySecret(item) }
                    IconButton(title: "编辑密码", symbol: "pencil") { edit(item) }
                    IconButton(title: "永久删除本机密码", symbol: "trash", color: .rust) { model.deleteAccount(item) }
                }.disabled(!model.canPresent)
            }.width(132)
        }.tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { ids in
            if model.canPresent {
                if ids.count == 1, let item = accounts.first(where: { ids.contains($0.id) }) {
                    Button("查看密码…") { inspect(item) }
                    Button("编辑…") { edit(item) }
                    Button("复制密码…") { model.copySecret(item) }
                    Button("永久删除…", role: .destructive) { model.deleteAccount(item) }
                    Divider()
                }
                Button("导出所选账号…") {
                    guard model.canPresent, !ids.isEmpty, ids.isSubset(of: Set(model.visibleCredentials.map(\.id))) else { return }
                    model.selection = ids
                    model.outbound(.password)
                }.disabled(ids.isEmpty)
            }
        } primaryAction: { ids in
            if ids.count == 1, let item = accounts.first(where: { ids.contains($0.id) }) { edit(item) }
        }.padding(.horizontal, 14)
    }

    private var locked: some View {
        VStack(spacing: 0) {
            Spacer()
            ZStack {
                Circle().stroke(Color.ocean.opacity(0.12), lineWidth: 1).frame(width: 156)
                Circle().fill(Color.ocean.opacity(0.063)).frame(width: 130)
                RoundedRectangle(cornerRadius: 24)
                    .fill(LinearGradient(colors: [Color(red: 0.12, green: 0.65, blue: 0.61), Color(red: 0.03, green: 0.42, blue: 0.46)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 80, height: 80).shadow(color: Color.ocean.opacity(0.18), radius: 14, y: 6)
                Image(systemName: "key.fill").font(.system(size: 35, weight: .medium)).foregroundStyle(.white)
            }
            Text("密码库已锁定").font(.system(size: 23, weight: .semibold)).padding(.top, 12)
            Text("用触控 ID 或 Mac 登录密码解锁。密码保存在本机钥匙串中。").font(.system(size: 13.5))
                .foregroundStyle(Color.quiet).padding(.top, 10)
            Button { Task { _ = await model.unlock() } } label: { Label("解锁密码库", systemImage: "touchid") }
                .buttonStyle(.primary).padding(.top, 22).disabled(model.busy)
            Spacer()
            Hint(text: model.fill == nil
                 ? "这里管理的是双栖的本机副本。可导入浏览器导出的 CSV，导出前双栖会先备份目标浏览器。"
                 : "解锁后仅列出这个网站的账号。选择账号并再次验证后，才会向请求的浏览器填入密码。",
                 icon: "lock.shield", color: .ocean)
                .frame(maxWidth: 620).padding(.horizontal, 20).padding(.bottom, 29)
        }.frame(maxWidth: .infinity).background(Color.surface, in: RoundedRectangle(cornerRadius: 19))
            .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Color.line))
            .padding(.horizontal, 28).padding(.bottom, 28)
    }
    private func inspect(_ item: VaultItem) {
        guard model.canPresent, model.unlocked, model.page == .vault, model.fill == nil,
              model.visibleCredentials.contains(where: { $0.id == item.id }) else { return }
        model.touch()
        model.panel = .inspectPassword(item, UUID())
    }
    private func edit(_ item: VaultItem) {
        guard model.canPresent, model.page == .vault, model.visibleCredentials.contains(where: { $0.id == item.id }) else { return }
        model.touch()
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
                        subtitle: "账号和密码只保存在双栖的本机钥匙串条目中。", tint: .ocean)
            VStack(alignment: .leading, spacing: 7) {
                Text("网站").captionLabel()
                TextField("https://example.com", text: $origin).field().onChange(of: origin) { _, _ in hideAndTouch() }
                if let normalized = try? Vault.normalizedOrigin(for: origin) {
                    Text("保存为 \(normalized)" + (normalized.hasPrefix("http://") ? "  ·  HTTP 站点不能使用扩展填入" : "")).note()
                } else { Text("请包含协议，保存时会去掉路径和查询参数。").note() }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("账号").captionLabel()
                TextField("用户名或邮箱，可留空", text: $username).field().onChange(of: username) { _, _ in hideAndTouch() }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("密码").captionLabel()
                HStack(spacing: 5) {
                    Group {
                        if let revealed {
                            ProtectedPasswordText(secret: revealed).frame(height: 18)
                        } else if visible { TextField("密码", text: $password).privacySensitive() }
                        else { SecureField(old == nil ? "输入新密码" : "留空沿用原密码", text: $password) }
                    }.field().onChange(of: password) { _, _ in model.touch() }
                    IconButton(title: visible || revealed != nil ? "隐藏" : "显示",
                               symbol: visible || revealed != nil ? "eye.slash" : "eye") { showSecret() }
                    Button("随机生成") {
                        do {
                            password = try Vault.generatePassword()
                            peek.hide()
                            visible = true
                            revealID = UUID()
                            model.touch()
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
                Button("验证并保存") {
                    peek.hide()
                    visible = false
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
            .disabled(model.busy || reading || !model.unlocked || model.fill != nil)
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
        peek.hide()
        visible = false
        confirmSite = false
    }

    private func hideAndTouch() {
        peek.hide()
        visible = false
        model.touch()
    }

    private func showSecret() {
        guard let epoch = editorEpoch, epoch == model.lockEpoch, !reading, !model.busy,
              model.unlocked, model.fill == nil else { return }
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
        guard let epoch = editorEpoch, epoch == model.lockEpoch, !reading, !model.busy,
              model.unlocked, model.fill == nil else { return }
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
