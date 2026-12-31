import SwiftUI
import SyncCore
import AppKit

private struct CopyReceipt: Identifiable {
    let id = UUID()
    let text: String
}

struct ConnectPage: View {
    @ObservedObject var model: AppModel
    @State private var copied: CopyReceipt?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                Hint(text: "可选功能。可直接核对资料库与一个浏览器的书签，在你确认后写入。密码只按请求填入当前 HTTPS 页面，内置密码库仍使用 CSV。", icon: "puzzlepiece.extension", color: .iris)
                ForEach(Side.allCases) { side in
                    ConnectionCard(model: model, manager: model.extensions, side: side, copied: $copied)
                }
                HStack(alignment: .top, spacing: 12) {
                    Glyph(name: "shield.lefthalf.filled", tint: .ocean)
                    Text("扩展只连接本机。仅在你点击操作时访问当前标签页，不申请所有网站权限。写回书签前先备份。若开启浏览器自带的云同步，改动也可能出现在其他设备上。").note()
                }.padding(.horizontal, 4)
                if !model.installed.isEmpty && model.server == nil {
                    Button("重新启动本机连接") { model.startServerIfNeeded() }.buttonStyle(.smallAction)
                }
            }.padding(.horizontal, 28).padding(.bottom, 25)
        }.disabled(model.busy)
            .onAppear {
                guard !model.demo else { return }
                model.updateRegistration()
                model.startServerIfNeeded()
                model.extensions.request(Set(Side.allCases))
            }
            .task(id: copied?.id) {
                guard let id = copied?.id else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if copied?.id == id { copied = nil }
            }
    }
}

private struct ConnectionCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var manager: BrowserExtensions
    var side: Side
    @Binding var copied: CopyReceipt?
    @State private var location: Location?
    @State private var instructionsVisible = false
    @State private var zenInstructions = false
    @State private var debugging = false
    private struct Location {
        let url: URL
        let installer: Bool
        let message: String
        let warning: Bool
    }

    private enum FileAction { case reveal, copy }
    private var targetName: String { side == .chrome ? "chrome 文件夹" : "manifest.json 文件" }
    private var internalPage: String { side == .chrome ? "chrome://extensions/" : "about:debugging#/runtime/this-firefox" }

    private func copyText(_ text: String) -> Bool {
        let board = NSPasteboard.general
        board.clearContents()
        let ok = board.setString(text, forType: .string)
        copied = ok ? CopyReceipt(text: text) : nil
        return ok
    }

    private func locate(_ action: FileAction, package: ZenInstaller? = nil) {
        guard !model.demo, model.canPresent else { return }
        if package != nil { zenInstructions = true }
        else { instructionsVisible = true }
        copied = nil
        location = nil
        let name = package == nil ? targetName : "TwinSync-Zen.xpi"
        let operation = package.map(BrowserExtensions.Action.locateInstaller) ?? .locate
        manager.perform(operation, side: side) { url in
            func report(_ message: String, warning: Bool = false) {
                location = Location(url: url, installer: package != nil, message: message, warning: warning)
            }
            switch action {
            case .copy:
                let ok = copyText(url.path)
                report(ok ? (package == nil ? "加载路径" : "XPI 文件路径") : "未能复制，请选中下方路径手动复制", warning: !ok)
            case .reveal:
                let parent = url.deletingLastPathComponent()
                let workspace = NSWorkspace.shared
                // Reveal the resource without launching a file or installing an add-on.
                if workspace.selectFile(url.path, inFileViewerRootedAtPath: parent.path) {
                    report("已请求访达选中 \(name)")
                } else if workspace.open(parent) {
                    report("已请求打开所在目录，请选择 \(name)")
                } else {
                    report("无法打开访达，请复制下方路径。", warning: true)
                }
            }
        }
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(side == .chrome ?
                 "1. 登记连接后，在 Chrome 打开下方地址，开启并保持“开发者模式”。\n2. 点“加载未打包的扩展程序”，选择整个 current/chrome 文件夹。从旧版切换时，无需先移除扩展。" :
                 "1. 登记连接后，在 Zen 打开下方地址，点“临时加载附加组件”。\n2. 选择 current/zen 中的 manifest.json。重启 Zen 后需重新加载。")
                .note()
            Text("请直接加载原件并保留固定目录。加载副本无法随应用更新。若从旧路径切换后配置编号变化，需重新配对。").note()
            HStack(spacing: 8) {
                Text(internalPage).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                IconButton(title: "复制浏览器页面地址", symbol: copied?.text == internalPage ? "checkmark" : "doc.on.doc", color: .iris) {
                    guard copyText(internalPage) else {
                        model.error = "未能复制页面地址，请选中地址手动复制。"
                        return
                    }
                }
                Spacer(minLength: 4)
                Button("复制加载路径") { locate(.copy) }
                    .buttonStyle(.smallAction).help("复制 \(targetName)的完整路径，在浏览器文件选择窗口按 ⇧⌘G 粘贴。")
                Button(side == .chrome ? "定位扩展文件夹" : "定位 manifest.json") { locate(.reveal) }
                    .buttonStyle(.smallAction).help("在访达中显示 \(targetName)，不更改剪贴板。")
            }
            if let location, !location.installer, manager[side].problem == nil { receipt(location) }
        }.padding(12).background(Color.soft, in: RoundedRectangle(cornerRadius: 10))
    }

    private func receipt(_ location: Location) -> some View {
        let didCopy = copied?.text == location.url.path
        let name = location.installer ? "XPI 文件" : targetName
        let hint = location.installer ? "选择文件后，请在 Zen 中确认安装权限。" : "加载后请保留此目录。"
        return VStack(alignment: .leading, spacing: 7) {
            DividerLine()
            Label(didCopy ? "已复制 \(name)的路径" : location.message,
                  systemImage: didCopy ? "checkmark.circle" : location.warning ? "exclamationmark.circle" : "folder")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(location.warning ? Color.ember : Color.ocean)
            Text(verbatim: location.url.path).font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !location.installer || (manager.zenStatus != .awaitingPairing && manager.zenStatus != .newer) {
                Text((didCopy ? "" : "复制上方路径后，") + "在浏览器的文件选择窗口按 ⇧⌘G，粘贴并回车。" + hint).note()
            }
        }
    }

    private var usesDirectory: Bool {
        side == .chrome || (manager.zenPackage == .absent && manager.zenStatus != .awaitingPairing &&
                            manager.zenStatus != .installed)
    }

    @ViewBuilder private func extensionSection(ready: Bool, linked: BrowserSession?, waiting: Bool) -> some View {
        let directory = ExtensionControls(manager: manager, side: side, registered: ready, session: linked,
                                          instructionsVisible: $instructionsVisible, reveal: { locate(.reveal) })
        if usesDirectory {
            directory
            if (linked == nil && !waiting) || instructionsVisible { installation.disabled(waiting) }
        } else if manager.zenPackage == .checking {
            Text("正在检查随附的 Zen 安装包…").note()
        } else {
            ZenInstallation(package: manager.zenPackage, status: manager.zenStatus, build: linked?.build, registered: ready,
                            instructionsVisible: $zenInstructions, addressCopied: copied?.text == "about:addons",
                            copyAddress: {
                                if !copyText("about:addons") { model.error = "未能复制，请在 Zen 地址栏输入 about:addons。" }
                            }, copy: { locate(.copy, package: $0) }, reveal: { locate(.reveal, package: $0) },
                            open: { manager.perform(.openInstaller($0), side: .zen) })
                .disabled(waiting || manager.working != nil)
            if let location, location.installer, location.url == manager.zenPackage.installer?.url {
                receipt(location)
            }
            if linked?.build.installation != .normal && manager.zenStatus != .awaitingPairing {
                DisclosureGroup(isExpanded: $debugging) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("下方仅管理临时加载的文件。备份和回滚只作用于固定目录，不会更改 Zen 安装的 XPI。").note()
                        directory
                        installation.disabled(waiting)
                    }.padding(.top, 9)
                } label: {
                    Text("临时调试与目录备份").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.quiet)
                }
            }
        }
    }

    var body: some View {
        let ready = model.installed.contains(side)
        let peers = model.sessions.filter { $0.side == side }
        let linked = model.pairedSession(side)
        let singlePair = linked != nil && peers.count == 1
        let waiting = manager.reloading(side)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                BrowserIcon(browser: side.browser, size: 43)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(side.title).font(.system(size: 16, weight: .semibold))
                        Tag(text: linked != nil ? "已配对" : peers.isEmpty ? ready ? "等待扩展" : "未连接" : "待核对",
                            color: linked != nil ? .ocean : ready ? .ember : .quiet)
                        if model.dirty.contains(side) { Tag(text: "书签有变化", color: .iris) }
                    }
                    if singlePair, let linked {
                        let detail = model.state.lastSync[side.rawValue].map { "上次核验 \($0.shortLabel)" } ?? "范围已确认"
                        Text("配置 \(linked.instance.prefix(8))  ·  \(detail)").note()
                    } else if let last = model.state.lastSync[side.rawValue] {
                        Text("上次核验  \(last.shortLabel)").note()
                    } else if let link = model.state.links[side] {
                        Text("已记住配置 \(link.instance.prefix(8))").note()
                    } else { Text(side.browser.app == nil ? "未找到此浏览器" : "未建立书签对照记录").note() }
                }
                Spacer()
                if singlePair, let linked {
                    Button("设置范围") { model.panel = .pair(linked.id) }.buttonStyle(.smallAction)
                }
                if linked != nil {
                    Button { model.panel = .compare(side, nil, nil) } label: { Label("核对书签", systemImage: "arrow.triangle.2.circlepath") }.buttonStyle(.primary)
                }
                if !ready {
                    Button("登记本机连接") { model.toggleRegistration(side) }.buttonStyle(.secondaryAction)
                } else {
                    Menu {
                        if side == .zen, let package = manager.zenPackage.installer {
                            Button("在访达中显示 XPI") { locate(.reveal, package: package) }
                            Button("复制 XPI 路径") { locate(.copy, package: package) }
                        } else if usesDirectory {
                            Button("打开扩展所在位置") { locate(.reveal) }
                            Button("复制加载路径") { locate(.copy) }
                        }
                        if model.state.links[side] != nil {
                            Button("解除配对", role: .destructive) {
                                model.confirmation = Confirmation(title: "解除 \(side.title) 配对？", message: "浏览器和资料库的原件会保留。下次连接从只补缺的首次合并开始。", action: "解除配对") {
                                    do { try model.unpair(side) } catch { model.error = error.localizedDescription }
                                }
                            }
                        }
                        Button("移除本机连接", role: .destructive) { model.toggleRegistration(side) }
                    } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)) }.menuStyle(.borderlessButton).fixedSize()
                }
            }.disabled(waiting)
            if !peers.isEmpty && !singlePair {
                DividerLine()
                ForEach(peers) { session in
                    HStack {
                        Text("配置 \(session.instance.prefix(8))").font(.system(size: 12, weight: .medium, design: .monospaced))
                        Text(session.paired ? "范围已确认" : "与扩展弹窗中的编号核对").note()
                        Spacer()
                        Button(session.paired ? "设置范围" : "选择并配对") { model.panel = .pair(session.id) }.buttonStyle(.smallAction)
                    }.disabled(waiting)
                }
            }
            DividerLine()
            extensionSection(ready: ready, linked: linked, waiting: waiting)
        }.card()
    }
}

struct PairSheet: View {
    @ObservedObject var model: AppModel
    let id: UUID
    @State private var bar: RootRef?
    @State private var other: RootRef?
    @State private var approved: BrowserLink?
    @State private var problem: String?
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if let session = model.sessions.first(where: { $0.id == id }) {
                let link = BrowserLink(instance: session.instance, bar: bar, other: other)
                let valid = link.rebound(instance: session.instance, roots: session.roots) == link
                SheetHeader(icon: "link", title: "配对 \(session.side.title)", subtitle: "与扩展中显示的配置编号核对，再选择对应的资料库目录。")
                Text(String(session.instance.prefix(8))).font(.system(size: 24, weight: .semibold, design: .monospaced)).foregroundStyle(Color.iris)
                rootPicker("书签栏", kind: .bar, choices: session.roots, selection: $bar)
                rootPicker("其他书签", kind: .other, choices: session.roots, selection: $other)
                Hint(text: "仅处理所选目录中的普通 HTTP(S) 书签和文件夹。不包括分隔线、受管理项目和内部页面。更换配置或范围后，会重新合并并建立对照记录。")
                Toggle("我确认配置编号和目录，允许该扩展请求书签核对及当前站点密码填入。",
                       isOn: Binding(get: { approved == link }, set: { approved = $0 ? link : nil }))
                    .toggleStyle(.checkbox).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                    .disabled(!valid)
                if let problem { Hint(text: problem, color: .rust) }
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                    Button("保存配对") {
                        guard !model.busy, valid, approved == link else { return }
                        do { try model.bind(session, link: link); dismiss() }
                        catch { problem = error.localizedDescription }
                    }.buttonStyle(.primary).disabled(!valid || approved != link)
                }.onChange(of: session.roots, initial: true) { _, roots in
                    approved = nil
                    if let current = model.state.links[session.side]?.rebound(instance: session.instance, roots: roots) {
                        bar = current.bar
                        other = current.other
                    } else {
                        let bars = roots.filter { $0.kind == .bar }
                        let rest = roots.filter { $0.kind == .other }
                        bar = bars.count == 1 ? bars.first : nil
                        other = rest.count == 1 ? rest.first : nil
                    }
                }
            } else {
                Text("浏览器已断开，请回到扩展重新连接。")
                Button("关闭") { dismiss() }.buttonStyle(.primary)
            }
        }.padding(26).frame(width: 526).disabled(model.busy)
    }

    private func rootPicker(_ label: String, kind: RootRef.Kind, choices: [RootRef], selection: Binding<RootRef?>) -> some View {
        let choice = Binding<RootRef?>(get: { selection.wrappedValue }, set: { value in
            guard !model.busy, selection.wrappedValue != value else { return }
            approved = nil
            problem = nil
            selection.wrappedValue = value
        })
        return Picker(label, selection: choice) {
            Text("不参与").tag(nil as RootRef?)
            ForEach(choices.filter { $0.kind == kind }) { root in
                Text("\(root.display) · \(root.syncing ? "账号同步" : "当前配置") · \(root.id)").tag(Optional(root))
            }
        }.controlSize(.large)
    }
}

private struct ReviewLocation: View {
    let label: String
    let location: OperationDetails.Location?
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Text(label).captionLabel().frame(width: 58, alignment: .leading)
            if let location {
                let item = location.item
                let long = item.title.count > 24 || location.path.count > 32 || (item.url?.count ?? 0) > 52 ||
                    item.title.contains(where: \.isNewline) || location.path.contains(where: \.isNewline)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: item.folder ? "folder" : "bookmark").font(.system(size: 11)).foregroundStyle(Color.quiet)
                        Text(verbatim: item.title.isEmpty ? "（空标题）" : item.title)
                            .font(.system(size: 13, weight: .semibold)).lineLimit(expanded ? nil : 2)
                            .truncationMode(.middle).help(item.title)
                        Spacer(minLength: 2)
                        if long {
                            Button(expanded ? "收起" : "展开") { expanded.toggle() }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.iris).fixedSize()
                        }
                    }
                    Text(verbatim: location.path)
                        .font(.system(size: 12)).foregroundStyle(Color.strong)
                        .lineLimit(expanded ? nil : 2).truncationMode(.middle).help(location.path)
                    if let url = item.url {
                        Text(verbatim: url).font(.system(size: 11.5)).foregroundStyle(Color.quiet)
                            .lineLimit(expanded ? nil : 2).truncationMode(.middle).help(url)
                    }
                    Text(verbatim: location.identifier)
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Color.quiet)
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("已删除").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.rust)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

private struct ReviewChange: View {
    let side: Side
    let operation: BookmarkOperation
    let details: OperationDetails

    private var action: String {
        switch operation.kind {
        case .create: return "新增"
        case .delete: return "删除"
        case .move: return "移动"
        case .update:
            let renamed = operation.before?.title != operation.after?.title
            let changedURL = operation.before?.url != operation.after?.url
            return renamed ? (changedURL ? "改名及更改网址" : "改名") : "更改网址"
        }
    }

    var body: some View {
        let kind = operation.kind
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Tag(text: action, color: kind == .create ? .ocean : kind == .delete ? .rust : .iris)
                Text("→ " + side.label(for: operation.side)).captionLabel()
            }
            if let before = details.before(operation) {
                ReviewLocation(label: kind == .delete ? "将移除" : "原来", location: before)
            }
            if let after = details.after(operation) {
                ReviewLocation(label: kind == .create ? "将添加" : kind == .move ? "移至" : "改为", location: after)
            }
        }.padding(.vertical, 12).padding(.horizontal, 4)
        DividerLine()
    }
}

private struct DirectReview {
    let id = UUID()
    let value: DirectPlan
    let details: OperationDetails
    let reappearing: Int
    let modifiesBrowser: Bool
    let transfer: FirstTransfer?
}

/// A sheet owns one round of work at a time. Reserve the transition before
/// starting a Task, including the interval before the model becomes busy.
private struct ReviewFlow {
    enum Stage { case idle, reading, resolving, backingUp, applying }
    private(set) var stage = Stage.idle
    private var started = false

    mutating func begin(_ next: Stage, automatic: Bool = false) -> Bool {
        guard stage == .idle, next != .idle, !automatic || !started else { return false }
        if next == .reading { started = true }
        stage = next
        return true
    }

    mutating func finish(_ expected: Stage) {
        if stage == expected { stage = .idle }
    }
}

struct CompareSheet: View {
    @ObservedObject var model: AppModel
    let side: Side
    let backup: BackupRef?
    let source: Side?
    @State private var review: DirectReview?
    @State private var ticket: BackupTicket?
    @State private var problem: String?
    @State private var flow = ReviewFlow()
    @State private var pendingDeletion: UUID?
    @State private var acknowledge = false
    @State private var confirmHistoricalMerge = false
    @State private var mode: DirectMode = .merge
    @Environment(\.dismiss) var dismiss

    private var busy: Bool { model.busy || flow.stage != .idle }

    var body: some View {
        // A stable container owns the initial read. Returning from the backup
        // step must retain the exact review, choices and single-use ticket.
        VStack(alignment: .leading, spacing: 14) {
            if flow.stage == .backingUp, let review {
                BackupStep(model: model, target: side.browser, purpose: .direct,
                           initialAlias: model.state.links[side]?.instance ?? "",
                           directSnapshot: review.value.initial[side]) {
                    flow.finish(.backingUp)
                } complete: { value in
                    guard flow.stage == .backingUp, self.review?.id == review.id else { return }
                    ticket = value
                    flow.finish(.backingUp)
                }.disabled(model.busy)
            } else {
                comparison.disabled(busy)
            }
        }.padding(25).frame(width: 678, height: 640)
            .interactiveDismissDisabled(busy)
            .onAppear { read(automatic: true) }
            .alert(review?.value.plan.isBulkDeletion == true ? "确认大批量删除？" : "确认同步删除？",
                   isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                   presenting: pendingDeletion) { id in
                Button("回到预览", role: .cancel) {}
                Button("确认删除 \(review?.value.plan.deletions ?? 0) 项", role: .destructive) {
                    if let review, review.id == id { commit(review) }
                }
            } message: { _ in
                Text("请核对每条操作的目标和文件夹。浏览器自己的同步可能把删除传播到其他设备。")
            }
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: mode == .toBrowser ? "arrow.right.circle" : "arrow.triangle.2.circlepath",
                        title: "\(side.title) 与资料库 · \(review?.value.label ?? "核对书签")",
                        subtitle: mode == .toBrowser ? "包含所选目录的全部资料库书签。仅新增 \(side.title) 缺少的书签和文件夹，资料库保持不变。" :
                            "每项显示将改动的一端。只有浏览器与资料库回读一致后，才更新对照记录。")
            if let problem { Hint(text: problem, color: .rust) }
            if let review { changes(review) }
            else {
                Spacer()
                if flow.stage == .reading { HStack { Spacer(); ProgressView("正在读取两端书签…"); Spacer() } }
                Spacer()
            }
            DividerLine()
            HStack {
                Button("关闭") { if !busy { dismiss() } }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button("重新核对") { read() }.buttonStyle(.lightAction)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let review, review.value.plan.conflicts.isEmpty,
                   mode == .merge || review.transfer?.canWrite == true {
                    let need = review.modifiesBrowser && ticket?.available != true
                    let title = mode == .toBrowser ? "向 \(side.title) 补齐 \(review.transfer?.additions.count ?? 0) 项" :
                        review.value.plan.operations.isEmpty ? "确认对照记录" : "应用所列变更"
                    Button(need ? "下一步 · 备份目标" : title) {
                        guard ready(review) else { return }
                        if need { _ = flow.begin(.backingUp) }
                        else if review.value.plan.deletions > 0 { pendingDeletion = review.id }
                        else { commit(review) }
                    }.buttonStyle(.primary).disabled(!ready(review))
                }
            }
        }
    }

    @ViewBuilder private func changes(_ review: DirectReview) -> some View {
        let value = review.value
        let plan = value.plan
        if review.transfer != nil {
            Picker("同步方式", selection: $mode) {
                Text("双向补齐").tag(DirectMode.merge)
                Text("仅向 \(side.title) 补齐").tag(DirectMode.toBrowser)
            }.pickerStyle(.segmented).disabled(ticket != nil)
                .help(ticket == nil ? "单向补齐保留浏览器独有项目，不会把它们导入资料库。" : "更改同步方式前，请重新核对。")
                .onChange(of: mode) { _, _ in acknowledge = false }
        }
        if backup?.isFirstTransfer == true {
            Toggle("我确认从单向补齐前的快照恢复时将双向合并，\(side.title) 独有项目可能进入资料库。",
                   isOn: $confirmHistoricalMerge)
                .toggleStyle(.checkbox).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
        }
        if let ticket, flow.stage == .idle, ticket.available { BackupSummary(ticket: ticket) }
        else if mode == .toBrowser, let issue = review.transfer?.problem {
            Hint(text: issue, color: .ember)
        }
        else if mode == .toBrowser {
            Hint(text: "本次不建立双向对照。下次核对仍可选择单向补齐。", color: .ocean)
        }
        else if value.backup != nil || value.recovery || plan.isFirstSync {
            Hint(text: value.backup != nil ? "恢复会合并资料库、当前浏览器和选定的旧快照。仅补回缺少的项目，保留现有内容。" :
                "本次只补齐缺少的书签，保留两端原有内容。后续核对才会识别改名、移动和删除。", color: .ocean)
        }
        if !plan.conflicts.isEmpty {
            Hint(text: "有 \(plan.conflicts.count) 个冲突。逐项选择保留哪一端，再确认新的预览。", color: .ember)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(plan.conflicts) { conflict in
                        conflictRow(conflict, review: review)
                    }
                }.padding(.trailing, 5)
            }
        } else if mode == .toBrowser, let transfer = review.transfer {
            HStack {
                StatLabel(label: "向 \(side.title) 新增", count: transfer.additions.count, color: .ocean)
                StatLabel(label: "\(side.title) 独有 · 不入库", count: transfer.browserOnly, color: .iris)
            }
            if transfer.additions.isEmpty {
                EmptyNote(icon: "checkmark.circle", title: "\(side.title) 已补齐",
                          message: "所选范围内没有缺少的书签或文件夹。本次无需写入，可直接关闭。")
            } else {
                operationList(transfer.additions, review: review)
            }
        } else {
            HStack {
                StatLabel(label: "新增", count: plan.creations, color: .ocean)
                StatLabel(label: "修改或移动", count: plan.modifications, color: .iris)
                StatLabel(label: "删除", count: plan.deletions, color: .rust)
            }
            if review.reappearing > 0 {
                Toggle("允许重新合并 \(review.reappearing) 个曾删除或还在核对的项目", isOn: $acknowledge).toggleStyle(.checkbox)
            }
            if plan.operations.isEmpty {
                EmptyNote(icon: "checkmark.circle", title: "两端内容一致", message: "确认后记录本次对应关系，不写入浏览器。")
            } else {
                operationList(plan.operations, review: review)
            }
        }
    }

    private func operationList(_ operations: [BookmarkOperation], review: DirectReview) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(operations) { operation in
                    ReviewChange(side: side, operation: operation, details: review.details)
                }
            }.padding(.trailing, 5)
        }
    }

    private func conflictRow(_ conflict: BookmarkConflict, review: DirectReview) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(side.relabel(conflict.reason)).note()
            ReviewLocation(label: "上次一致", location: review.details.original(conflict))
            DividerLine()
            ForEach(Side.allCases) { candidate in
                let item = review.details.candidate(candidate, for: conflict)
                HStack(alignment: .top, spacing: 8) {
                    ReviewLocation(label: side.label(for: candidate), location: item)
                    Button(item == nil ? "采用删除" : "采用此项") {
                        resolve(review, key: conflict.id, prefer: candidate)
                    }.buttonStyle(.smallAction).fixedSize()
                }
            }
        }.card(padding: 14)
    }

    private func ready(_ current: DirectReview) -> Bool {
        guard !busy, review?.id == current.id, current.value.plan.conflicts.isEmpty else { return false }
        if backup?.isFirstTransfer == true, !confirmHistoricalMerge { return false }
        if mode == .toBrowser { return current.transfer?.canWrite == true }
        return current.reappearing == 0 || acknowledge
    }

    private func show(_ value: DirectPlan) async throws {
        let initial = value.initial, plan = value.plan, catalogue = model.state.catalogue
        let browser = side.browser, projected = value.projectedLibrary
        let checkHeld = plan.conflicts.isEmpty
        let (details, held, transfer) = await Task.detached(priority: .userInitiated) {
            let index = OperationDetails(initial: initial, plan: plan)
            let count = checkHeld ? catalogue.heldReimports(in: projected, source: browser) : 0
            return (index, count, FirstTransfer(value))
        }.value
        guard model.state.catalogue.revision == value.revision, model.lockEpoch == value.authorization,
              model.pairedSession(side)?.id == value.session else {
            throw Problem("授权、配置或资料库已变化，请重新核对。")
        }
        guard mode == .merge || transfer != nil else {
            throw Problem("当前状态已无法单向补齐。请关闭窗口后重新核对。")
        }
        review = DirectReview(value: value, details: details, reappearing: held, modifiesBrowser: value.modifiesBrowser,
                              transfer: transfer)
        ticket = nil
        acknowledge = false
        confirmHistoricalMerge = false
        problem = nil
    }

    private func issue(_ error: Error) -> String {
        FirstTransfer.interruptionGuide(model.state) ?? side.relabel(error.localizedDescription)
    }

    private func read(automatic: Bool = false) {
        guard !model.busy, flow.begin(.reading, automatic: automatic) else { return }
        problem = nil
        review = nil
        ticket = nil
        acknowledge = false
        pendingDeletion = nil
        Task {
            defer { flow.finish(.reading) }
            do {
                let value = try await model.makeDirectPlan(side, backup: backup, source: source)
                try await show(value)
            } catch { problem = issue(error) }
        }
    }

    private func resolve(_ current: DirectReview, key: String, prefer: Side) {
        guard !model.busy, review?.id == current.id, flow.begin(.resolving) else { return }
        Task {
            defer { flow.finish(.resolving) }
            do {
                let value = try model.resolve(current.value, key: key, prefer: prefer)
                try await show(value)
            } catch { problem = issue(error) }
        }
    }

    private func commit(_ current: DirectReview) {
        guard ready(current), !current.modifiesBrowser || ticket?.available == true,
              flow.begin(.applying) else { return }
        let approval = ticket, selectedMode = mode
        Task {
            defer { review = nil; ticket = nil; flow.finish(.applying) }
            do {
                try await model.commitDirect(current.value, ticket: approval, mode: selectedMode)
                dismiss()
            } catch { problem = issue(error) }
        }
    }
}
