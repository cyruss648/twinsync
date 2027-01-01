import SwiftUI
import SyncCore

struct StatLabel: View {
    var label: String
    var count: Int
    var color: Color = .strong
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(count)").font(.system(size: 22, weight: .semibold, design: .rounded)).foregroundStyle(color)
            Text(label).font(.system(size: 11.5)).foregroundStyle(Color.quiet)
        }.padding(.horizontal, 13).frame(maxWidth: .infinity, minHeight: 66, alignment: .leading)
            .background(color.opacity(0.065), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Keep only counts and source record numbers once the import has finished.
/// The vault may have changed since preview. Use its commit receipt, including
/// the exact conflict rows it confirmed, instead of assuming all choices won.
private struct ImportReceipt {
    struct Issue: Identifiable {
        let id: String
        let rows: [Int]
        let guidance: String
    }

    let title: String
    let summary: String
    let incomplete: Bool
    let issues: [Issue]

    static func canApply(_ report: VaultImportReport, choices: [String: Int]) -> Bool {
        // An identical record can still acquire a new browser association.
        if report.added > 0 || report.duplicates > 0 { return true }
        guard !choices.isEmpty else { return false }
        return report.rows.contains { row in
            row.canResolve && row.sourceKey.flatMap { choices[$0] } == row.id
        }
    }

    init(passwords report: VaultImportReport, selected: Set<Int>, resolved: Set<Int>, upgraded: Bool) {
        // A chosen conflict may have become an ordinary insert, a match, or
        // a failed insert before commit. Each row gets its final status once.
        let unconfirmed = report.rows.compactMap { row in
            row.canResolve && selected.contains(row.id) && !resolved.contains(row.id) ? row.id : nil
        }
        let resolvedAccounts = Set(report.rows.compactMap { resolved.contains($0.id) ? $0.sourceKey : nil })
        let unselected = report.rows.compactMap { row in
            row.status == .conflict && !selected.contains(row.id) &&
                row.sourceKey.map(resolvedAccounts.contains) != true ? row.id : nil
        }
        let alternatives = report.rows.filter { row in
            row.status == .conflict && !selected.contains(row.id) &&
                row.sourceKey.map(resolvedAccounts.contains) == true
        }.count
        func ids(_ status: VaultImportStatus) -> [Int] {
            report.rows.compactMap { $0.status == status ? $0.id : nil }
        }
        let groups = [
            Issue(id: "写入未完成", rows: ids(.failed), guidance: "写入失败或已中止。请在密码库核对后再试。"),
            Issue(id: "已选冲突未确认采用", rows: unconfirmed,
                  guidance: "相关账号可能已变化。请用原文件重新预览，并核对密码库现状。"),
            Issue(id: "未采用的冲突", rows: unselected, guidance: "没有采用这些记录里的密码。请回到来源浏览器核对要保留的版本。"),
            Issue(id: "暂缓", rows: ids(.held), guidance: "请先核对回写清单中的修改和删除。"),
            Issue(id: "跳过", rows: ids(.invalid), guidance: "格式或字段不受支持。请在来源浏览器中检查这些记录。")
        ].filter { !$0.rows.isEmpty }
        issues = groups
        incomplete = !groups.isEmpty
        let changed = report.added + resolved.count > 0
        if upgraded { title = "新版加密库已建立" }
        else if incomplete { title = changed ? "密码导入部分完成" : "未导入新密码" }
        else { title = changed ? "密码导入完成" : "已核对现有密码" }
        let pending = groups.reduce(0) { $0 + $1.rows.count }
        let kept = report.rows.filter { $0.status == .existing && !resolved.contains($0.id) }.count
        summary = (upgraded
            ? "新版库共 \(report.added + resolved.count) 个账号。旧库与原清单已保留，浏览器未改动。"
            : "新增 \(report.added) 个账号，采用 \(resolved.count) 条指定记录，\(report.duplicates) 条记录相同。")
            + (alternatives > 0 ? "同一账号的另外 \(alternatives) 条候选已跳过。" : "")
            + (kept > 0 ? "未采用 \(kept) 条已有账号记录。" : "")
            + (pending > 0 ? "另有 \(pending) 条记录未采用。" : "")
    }

    init(books report: BookImport) {
        issues = []
        incomplete = report.held + report.skipped > 0
        if incomplete { title = report.added.isEmpty ? "未导入新书签或文件夹" : "书签导入部分完成" }
        else { title = report.added.isEmpty ? "已核对现有书签" : "书签导入完成" }
        summary = "新增 \(report.links) 条书签和 \(report.added.count - report.links) 个文件夹，合并 \(report.duplicates) 个重复项。"
            + (incomplete ? "暂缓 \(report.held) 项，跳过 \(report.skipped) 项。" : "")
    }
}

struct ImportRowContext: Equatable {
    let preview: UUID
    let epoch: UUID
    let source: VaultBrowser
    let row: Int
}

typealias ImportPasswordPeek = PasswordPeek<ImportRowContext>

extension PasswordPeek where Key == ImportRowContext {
    var row: Int? { focus?.row }
}

struct ImportSheet: View {
    @ObservedObject var model: AppModel
    let asset: Asset
    @State var source: VaultBrowser
    let initialURL: URL?
    @StateObject private var form = Receiving()
    @StateObject private var peek = ImportPasswordPeek()
    @State private var previewID = UUID()
    @State private var imported: BookImport?
    @State private var passwordReport: VaultImportReport?
    @State private var previewExclusions = Set<String>()
    @State private var migration: VaultUpgrade?
    @State private var result: ImportReceipt?
    @State private var receivedInitialURL = false
    @State private var problem: String?
    @State private var chosen: [String: Int] = [:]
    @State private var confirmReplacements = false
    @State private var selectedIssue = "冲突"
    @Environment(\.dismiss) private var dismiss

    var previewing: Bool { imported != nil || passwordReport != nil }
    var heldKeys: Set<String> { form.includeRemoved ? [] : model.reminders.excluded(for: source) }
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if let result {
                receipt(result)
            } else {
                SheetHeader(icon: asset.icon,
                            title: previewing ? "核对 \(source.title) 的\(asset.title)" : "导入\(asset.title)",
                            subtitle: previewing ? "确认前不会改动资料库。" : "将浏览器导出的 \(asset.fileFormat) 文件合并到本机资料库。",
                            tint: asset == .book ? .iris : .ocean)
            }
            if let imported {
                bookmarkReport(imported)
            } else if let passwordReport {
                secretReport(passwordReport)
            } else if result == nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        Text("文件来自").captionLabel()
                        BrowserChoice(selection: Binding(get: { source }, set: changeSource))
                            .disabled(form.opening)
                        ReceiveRow(form: form, asset: asset, allowEmpty: false)
                        if form.url(asset) != nil {
                            Toggle("我已确认文件来自 \(source.title) 中的正确配置", isOn: $form.approved)
                                .toggleStyle(.checkbox).font(.system(size: 13, weight: .medium))
                        }
                        Text(source.instructions(what: asset, importing: true)).note()
                        ReceiveTools(form: form, model: model, browser: source, kinds: [asset])
                        if asset == .password {
                            Hint(text: "只导入网站、用户名和密码。HTTP 与 HTTPS 分开保存，忽略路径、备注、验证码和通行密钥。密码 CSV 是明文，请勿放到云盘。", icon: "lock.shield", color: .ember)
                            if !model.reminders.excluded(for: source).isEmpty {
                                Toggle("重新纳入回写清单中的旧账号", isOn: $form.includeRemoved)
                                    .toggleStyle(.checkbox).disabled(form.passURL == nil || form.opening)
                            }
                        } else {
                            Hint(text: "同一目录下标题和网址都相同的书签会合并。其他目录中的相同网址会保留。导入不会删除已有项目。")
                        }
                    }.padding(.vertical, 3).padding(.trailing, 4)
                }.scrollBounceBehavior(.basedOnSize)
            }
            if let problem { Hint(text: problem, color: .rust) }
            else if !form.problem.isEmpty { Hint(text: form.problem, color: .rust) }
            DividerLine()
            HStack {
                if result == nil {
                    Button(previewing ? "返回" : "取消") {
                        if previewing { clearPreview() } else { dismiss() }
                    }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                }
                Spacer()
                if form.busy { ProgressView().controlSize(.small) }
                if let result {
                    Button(result.incomplete ? "关闭" : "完成") { dismiss() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
                } else if previewing {
                    Button(migration != nil ? "建立新版加密库…" : onlyMatches ? "核对已有记录" : "确认导入") {
                        peek.hide()
                        if migration != nil || !chosen.isEmpty { confirmReplacements = true } else { save() }
                    }.buttonStyle(.primary).disabled(!canCommit)
                } else {
                    Button("预览导入") { preview() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
                        .disabled(!canPreview)
                }
            }
        }.padding(25).frame(width: 634, height: 601)
            .disabled(form.busy || peek.pending)
            .interactiveDismissDisabled(form.busy)
            .onAppear {
                guard !receivedInitialURL else { return }
                receivedInitialURL = true
                if let initialURL { form.set(asset, url: initialURL) }
            }
            .onDisappear { clearPreview(); form.finish(model) }
            .onChange(of: form.url(asset)) { _, url in
                peek.hide()
                if url != nil { problem = nil }
            }
            .onChange(of: selectedIssue) { _, _ in peek.hide() }
            .onChange(of: model.lockEpoch) { _, _ in peek.hide() }
            .onChange(of: model.passwordDeadline) { old, next in
                guard asset == .password, old != nil, next == nil else { return }
                peek.hide()
                confirmReplacements = false
                if passwordReport?.accountsOnly == false {
                    clearPreview()
                    problem = "密码授权已结束，请重新预览。"
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                peek.lostFocus()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                peek.lostFocus()
            }
            .alert(migration != nil ? "用 \(source.title) 文件建立新版加密库？" : "采用文件中选定的 \(chosen.count) 条密码？",
                   isPresented: $confirmReplacements) {
                Button("继续核对", role: .cancel) {}
                if migration != nil {
                    Button("建立新版加密库") { save() }
                } else {
                    Button("采用选中记录", role: .destructive) { save() }
                }
            } message: {
                if let migration {
                    Text("旧库的 \(migration.covered) 个账号均已覆盖。采用文件内没有歧义的密码和已勾选的冲突行，重新建立来源清单。旧钥匙串记录和原清单保留供回退。不会写入浏览器。")
                } else {
                    Text("已有的同站同账号密码会被替换。文件内相互冲突的新账号只会采用你勾选的那一行。")
                }
            }
    }
    private func changeSource(_ next: VaultBrowser) {
        guard next != source, !form.busy, !form.opening else { return }
        clearPreview()
        let hadFile = form.url(asset) != nil || form.inbox != nil
        form.clearForNewSource(model)
        if hadFile { form.status = "来源已切换，请重新选择或接收 \(next.title) 导出的文件。" }
        source = next
    }
    private var canPreview: Bool {
        form.approved && form.url(asset) != nil && !form.opening && !form.busy && !model.busy
    }
    private var onlyMatches: Bool {
        if let imported { return imported.added.isEmpty && !imported.matched.isEmpty }
        if let report = passwordReport { return report.added == 0 && report.duplicates > 0 && chosen.isEmpty }
        return false
    }
    var canCommit: Bool {
        guard canPreview else { return false }
        if let imported { return !imported.added.isEmpty || !imported.matched.isEmpty }
        if let report = passwordReport, model.accountsReady {
            if let migration { return model.legacyVault && migration.canInstall(choices: chosen) }
            return !model.legacyVault && ImportReceipt.canApply(report, choices: chosen)
        }
        return false
    }
    @ViewBuilder private func receipt(_ value: ImportReceipt) -> some View {
        let icon = value.incomplete ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        SheetHeader(icon: icon, title: value.title, subtitle: "\(source.title)  ·  \(asset.fileFormat) 导入结果",
                    tint: value.incomplete ? .ember : .ocean)
        Hint(text: value.summary, icon: icon, color: value.incomplete ? .ember : .ocean)
        if asset == .password {
            if !value.issues.isEmpty {
                Text("编号按 CSV 记录计算，表头为 #1。空行不计，字段内换行不会另占编号。").note()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(value.issues) { issue in
                            SectionTitle("\(issue.id) · \(issue.rows.count) 条")
                            Text(issue.guidance).note()
                            // Do not lay out a single very long text node for a large CSV.
                            ForEach(0..<((issue.rows.count + 9) / 10), id: \.self) { part in
                                let start = part * 10
                                let rows = issue.rows[start..<min(start + 10, issue.rows.count)]
                                Text(verbatim: rows.map { "#\($0)" }.joined(separator: "  "))
                                    .font(.system(size: 12, design: .monospaced))
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            DividerLine().padding(.vertical, 3)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                }
            } else {
                Spacer()
            }
            Hint(text: value.incomplete
                 ? "CSV 仍是明文。请先确认来源浏览器仍有未导入的记录，或另有可用的安全备份，再清理明文副本。请勿删除唯一副本。"
                 : "CSV 仍是明文。请先在密码库和来源浏览器中核对，确认所需信息已妥善保存后，再清理明文副本。",
                 icon: "lock.shield", color: .ember)
        } else {
            Hint(text: "暂缓项可能与最近删除或回写清单中的旧版本重合。跳过项含不支持或无效的网址。HTML 导入只提供这些项目的数量，请保留原文件并回到来源浏览器核对。", color: .ember)
            Spacer()
        }
        if let url = form.url(asset) {
            Button("在访达显示原 \(asset.fileFormat) 文件") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }.buttonStyle(.smallAction)
        }
    }
    @ViewBuilder func bookmarkReport(_ report: BookImport) -> some View {
        HStack {
            StatLabel(label: "新增书签", count: report.links, color: .iris)
            StatLabel(label: "文件夹", count: report.added.count - report.links, color: .ocean)
            StatLabel(label: "已存在", count: report.duplicates)
            StatLabel(label: "暂缓", count: report.held, color: .ember)
            StatLabel(label: "跳过", count: report.skipped, color: .quiet)
        }
        if report.held + report.skipped > 0 {
            Hint(text: "暂缓项目与最近删除或尚未核对的旧版本重合。跳过项含不支持或无效的网址。请保留原文件，核对未导入的项目。", color: .ember)
        }
        if report.added.isEmpty && report.matched.isEmpty {
            EmptyNote(icon: "doc.text.magnifyingglass", title: "没有可导入的项目", message: "请核对来源文件及回写清单，再重新预览。")
        } else if report.added.isEmpty {
            EmptyNote(icon: "doc.on.doc", title: "没有需要新增的项目", message: "已存在的记录可以补充导入来源，不会创建副本。")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(report.added) { mark in
                        HStack(spacing: 11) {
                            Glyph(name: mark.folder ? "folder.fill" : "bookmark.fill", tint: mark.folder ? .iris : .ocean, size: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(mark.displayTitle).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                if let url = mark.url { Text(url).font(.system(size: 11.5)).foregroundStyle(Color.quiet).lineLimit(1) }
                            }
                            Spacer()
                        }.frame(height: 43).padding(.horizontal, 6)
                    }
                }
            }
        }
    }
    @ViewBuilder func secretReport(_ report: VaultImportReport) -> some View {
        HStack(spacing: 8) {
            StatLabel(label: "新增", count: report.added, color: .ocean)
            if report.accountsOnly { StatLabel(label: "本机已有", count: report.existing) }
            StatLabel(label: report.accountsOnly ? "文件重复" : "相同", count: report.duplicates)
            StatLabel(label: "冲突", count: report.conflicts, color: .ember)
            StatLabel(label: "暂缓", count: report.held, color: .ember)
            StatLabel(label: "跳过", count: report.invalid, color: .quiet)
        }
        if let migration {
            let required = migration.requiredChoices.subtracting(chosen.keys).count
            if !migration.missing.isEmpty {
                Hint(text: "旧库有 \(migration.missing.count) 个账号未覆盖。请在「缺项」查看。建库需一份完整文件，不能分次补齐。旧库可继续查阅。", color: .rust)
            } else if required > 0 {
                Hint(text: "还有 \(required) 个旧账号在文件里有不同密码。请为每个账号选择一行后再建立新版库。", color: .ember)
            } else {
                Hint(text: "已覆盖全部 \(migration.covered) 个旧账号，未读取旧密码。建立新版库会采用文件内无冲突的密码，未勾选的冲突行会跳过。旧库保留。", color: .ocean)
            }
        } else if report.accountsOnly {
            Text("只核对网站和用户名，本机已有的账号默认保留。每个账号最多采用一行。确认时还会检查回写清单。").note()
        } else {
            Text("已比对密码。只会替换勾选的记录。暂缓和跳过的记录不会导入。").note()
        }
        HStack {
            Picker("范围", selection: $selectedIssue) {
                Text("冲突").tag("冲突")
                if report.accountsOnly { Text("本机已有").tag("本机已有") }
                Text("其他").tag("其他")
                if let migration, !migration.missing.isEmpty { Text("缺项").tag("缺项") }
            }.pickerStyle(.segmented).labelsHidden().frame(width: migration != nil ? 303 : 251)
            Spacer()
            if migration == nil, report.accountsOnly, report.existing + report.conflicts > 0 {
                Button("比对本机密码…") { comparePasswords() }.buttonStyle(.smallAction)
                    .help("验证后比对具体密码，重新生成预览并清空当前选择。")
            }
        }
        if selectedIssue == "缺项", let migration {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(migration.missing) { item in
                        Text(verbatim: item.origin + " · " + item.label).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            let listed = report.rows.filter { issue(for: $0) == selectedIssue }
            if listed.isEmpty {
                EmptyNote(icon: "checkmark.shield", title: "此分类没有记录", message: "可切换分类查看其余项目。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) { ForEach(listed) { row in passwordRow(row) } }
                }
            }
        }
    }
    private func issue(for row: VaultImportRow) -> String {
        row.status == .conflict ? "冲突" : row.status == .existing ? "本机已有" : "其他"
    }
    private func peekContext(_ row: VaultImportRow) -> ImportPasswordPeek.Context {
        .init(preview: previewID, epoch: model.lockEpoch, source: source, row: row.id)
    }
    private func passwordRow(_ row: VaultImportRow) -> some View {
        let context = peekContext(row)
        let showing = model.unlocked && peek.password(for: context) != nil
        return VStack(spacing: 3) {
            HStack {
                Text("#\(row.id)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Color.quiet).frame(width: 49)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.origin.isEmpty ? "字段不受支持或格式不正确" : row.origin).lineLimit(1)
                    if !row.origin.isEmpty {
                        Text(row.username.isEmpty ? "无用户名" : row.username)
                            .font(.system(size: 11.5)).foregroundStyle(Color.quiet).lineLimit(1)
                    }
                }
                Spacer()
                if row.canResolve, let key = row.sourceKey {
                    Button(showing ? "隐藏" : "查看此行密码") {
                        if showing { peek.hide() } else { viewConflict(row) }
                    }.buttonStyle(.lightAction).fixedSize()
                        .help("验证后 10 分钟内可重复查看。单条密码显示 15 秒，离开窗口即隐藏。")
                    if migration != nil && row.status == .existing {
                        Tag(text: "建库时采用")
                    } else {
                        Toggle("采用此行", isOn: Binding(get: { chosen[key] == row.id }, set: {
                            peek.hide()
                            chosen[key] = $0 ? row.id : nil
                        })).toggleStyle(.checkbox).fixedSize()
                    }
                } else {
                    Tag(text: row.status == .added ? "新增" : row.status == .duplicate ? "相同" :
                        row.status == .held ? "暂缓" : row.status == .conflict ? "需重新预览" : "跳过")
                }
            }.frame(height: 41)
            if showing, let value = peek.password(for: context) {
                HStack(spacing: 10) {
                    ProtectedPasswordText(secret: value).frame(maxWidth: .infinity).frame(height: 42)
                    Text("15 秒后隐藏").note().fixedSize()
                }.padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.iris.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }.padding(.horizontal, 6)
            .onDisappear { if peek.row == row.id { peek.hide() } }
    }
    private func viewConflict(_ row: VaultImportRow) {
        guard !peek.pending else { return }
        peek.hide()
        guard row.canResolve, let report = passwordReport, report.rows.contains(row),
              let file = form.passURL, let original = verifiedSelection(),
              let window = NSApp.keyWindow else { return }
        problem = nil
        let context = peekContext(row), vault = model.vault, excluded = previewExclusions
        Task { @MainActor in
            let failure = await peek.show(context, current: {
                guard context == peekContext(row), model.accountsReady, model.page == .vault,
                      case .inbound(.password, _, _) = model.panel, canPreview, !confirmReplacements,
                      selectedIssue == issue(for: row), passwordReport != nil,
                      excluded == previewExclusions, file == form.passURL, model.fill == nil else { return false }
                guard NSApp.isActive, window.isSheet, window.isKeyWindow, window === NSApp.keyWindow else {
                    problem = "窗口未处于前台。请回到此窗口重新查看。"
                    return false
                }
                return verifiedSelection() == original
            }, authorize: {
                try await model.authorizePasswords("查看 \(context.source.title) 导入文件第 \(row.id) 行的密码", storage: false)
            }, read: {
                guard model.unlocked else { throw VaultError.invalidConflict }
                let value = try await Task.detached(priority: .userInitiated) {
                    let data = try TransferFiles.read(file, limit: Vault.maxCSVBytes, expected: original)
                    return try vault.previewConflictPassword(row, from: data, confirming: report, excluding: excluded)
                }.value
                guard model.unlocked, context == peekContext(row) else { throw VaultError.invalidConflict }
                return value
            })
            guard let failure, context == peekContext(row) else { return }
            switch failure {
            case .authorization:
                problem = "未完成身份验证，没有显示密码。"
            case .invalidated:
                clearPreview()
                form.approved = false
                problem = "无法核对此行，请确认原文件并重新预览。"
            }
        }
    }
    private func clearPreview() {
        peek.hide()
        previewID = UUID()
        imported = nil
        passwordReport = nil
        migration = nil
        previewExclusions = []
        chosen = [:]
        confirmReplacements = false
        problem = nil
    }
    private func verifiedSelection() -> TransferIdentity? {
        do {
            try form.validateSelection(asset)
            guard let identity = form.identities[asset] else { throw Problem("请重新选择来源文件。") }
            return identity
        } catch {
            clearPreview()
            form.set(asset, url: nil)
            problem = "来源文件或接收内容已变化。请重新选择文件并预览。"
            return nil
        }
    }
    private func preview() {
        guard canPreview, let url = form.url(asset), let expected = verifiedSelection() else { return }
        form.busy = true
        problem = nil
        Task {
            defer { form.busy = false }
            do {
                if asset == .book {
                    let books = model.state.catalogue, source = source
                    imported = try await Task.detached {
                        let content = try TransferFiles.read(url, limit: BookmarkHTML.maxBytes, expected: expected)
                        let report = try BookmarkHTML.parse(content)
                        return try books.preview(report.snapshot, source: source, skipped: report.skipped)
                    }.value
                } else {
                    guard model.accountsReady else { throw Problem("请先刷新账号列表。") }
                    let epoch = model.lockEpoch, vault = model.vault, blocked = heldKeys, id = previewID
                    let report = try await Task.detached {
                        let data = try TransferFiles.read(url, limit: Vault.maxCSVBytes, expected: expected)
                        return try vault.previewAccountsCSV(data, excluding: blocked)
                    }.value
                    guard epoch == model.lockEpoch, id == previewID, form.passURL == url,
                          case .inbound(.password, _, _) = model.panel, verifiedSelection() == expected else { return }
                    previewID = UUID()
                    previewExclusions = blocked
                    passwordReport = report
                    migration = model.legacyVault ? VaultUpgrade(legacy: model.credentials ?? [], preview: report) : nil
                    selectedIssue = migration?.missing.isEmpty == false ? "缺项" :
                        report.conflicts > 0 ? "冲突" : report.existing > 0 ? "本机已有" : "其他"
                }
            } catch { problem = error.localizedDescription }
        }
    }

    private func comparePasswords() {
        guard canPreview, !model.legacyVault, let url = form.passURL,
              let expected = verifiedSelection(), passwordReport?.accountsOnly == true else { return }
        let id = previewID, epoch = model.lockEpoch
        peek.hide()
        form.busy = true
        problem = nil
        Task {
            defer { form.busy = false }
            do {
                try await model.authorizePasswords("比对所选文件与本机密码")
                try model.requireVault(epoch)
                guard id == previewID, verifiedSelection() == expected else { return }
                let blocked = heldKeys, vault = model.vault
                let report = try await Task.detached {
                    let data = try TransferFiles.read(url, limit: Vault.maxCSVBytes, expected: expected)
                    return try vault.previewCSV(data, excluding: blocked)
                }.value
                try model.requireVault(epoch)
                guard id == previewID, verifiedSelection() == expected else { return }
                previewID = UUID()
                previewExclusions = blocked
                passwordReport = report
                chosen = [:]
                selectedIssue = report.conflicts > 0 ? "冲突" : "其他"
            } catch { problem = error.localizedDescription }
        }
    }
    private func save() {
        peek.hide()
        guard canCommit, let expected = verifiedSelection() else { return }
        form.busy = true
        problem = nil
        Task {
            defer { form.busy = false }
            do {
                model.recentBrowser = source
                if let imported {
                    let receipt = ImportReceipt(books: imported)
                    try model.change(.inbound, "\(source.title) 书签 · " + receipt.summary) {
                        try $0.merge(imported)
                    }
                    model.go(.books)
                    if receipt.incomplete {
                        result = receipt
                        clearPreview()
                    } else {
                        model.notice(receipt.summary)
                        dismiss()
                    }
                } else if let passwordReport, let url = form.passURL {
                    let upgrading = migration != nil
                    let summary = try await model.importPasswords(file: url, expected: expected, preview: passwordReport,
                        source: source, skipped: previewExclusions, includeRemoved: form.includeRemoved,
                        choices: chosen, upgrade: upgrading)
                    result = ImportReceipt(passwords: summary.report, selected: Set(chosen.values),
                                           resolved: summary.resolvedIDs, upgraded: upgrading)
                    clearPreview()
                }
            } catch { problem = error.localizedDescription }
        }
    }
}
