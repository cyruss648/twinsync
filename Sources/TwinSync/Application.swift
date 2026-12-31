import SwiftUI
import AppKit
import Combine
import SyncCore

@main
struct TwinSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel(demo: LaunchCheck.requested)
    var body: some Scene {
        Window("双栖 · TwinSync", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 970, minHeight: 670)
                .onAppear {
                    delegate.model = model
                    if LaunchCheck.requested { LaunchCheck.finish(model) }
                    else if model.fatal == nil { model.updates.start(model: model) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 754)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { model.updates.checkForUpdates() }
                    .disabled(!model.canPresent)
            }
            CommandGroup(replacing: .appSettings) {
                Button("软件更新设置…") { model.go(.updates) }
                    .keyboardShortcut(",").disabled(!model.canPresent)
            }
            CommandGroup(replacing: .newItem) {
                Button(model.page == .vault ? "新增密码" : "新增书签") { model.newItem() }
                    .keyboardShortcut("n").disabled(!model.canPresent || (model.page == .vault && !model.unlocked))
                Button("新建文件夹") { model.newItem(folder: true) }.keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.page != .books || !model.canPresent)
                Divider()
                Button("导入…") { model.inbound(model.current) }.keyboardShortcut("i")
                    .disabled(!model.canPresent)
                Button("导出到浏览器…") { model.outbound(model.current) }.keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(!model.canPresent || (model.page != .books && model.page != .vault)
                              || !model.hasExportableItems)
            }
            CommandMenu("资料库") {
                Button("全部书签") { model.go(.books) }.keyboardShortcut("1").disabled(!model.canNavigate)
                Button("密码库") { model.go(.vault) }.keyboardShortcut("2").disabled(!model.canNavigate)
                Button("回写清单") { model.go(.review) }.keyboardShortcut("3").disabled(!model.canNavigate)
                Divider()
                Button("锁定密码库") { model.lock() }.keyboardShortcut("l").disabled(!model.unlocked)
            }
            CommandGroup(replacing: .help) {
                Button("双栖使用指南") { model.panel = .guide }.keyboardShortcut("/", modifiers: .command).disabled(!model.canPresent)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var terminateAfterWork: AnyCancellable?
    func applicationWillFinishLaunching(_ notification: Notification) {
        if LaunchCheck.requested { LaunchCheck.stage("will-finish") }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if LaunchCheck.requested { LaunchCheck.didLaunch() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let model, model.updates.shouldDelayUpdateQuit {
            model.updates.terminationCancelled()
            return .terminateCancel
        }
        if let model, model.busy {
            if !sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                if terminateAfterWork == nil {
                    terminateAfterWork = model.$busy.filter { !$0 }.first().receive(on: RunLoop.main).sink { _ in
                        NSApp.reply(toApplicationShouldTerminate: true)
                    }
                }
                return .terminateLater
            }
            model.notice("请等待当前操作完成后退出。")
            model.updates.terminationCancelled()
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        model?.lock()
        model?.server = nil
    }
}

struct MainWindow: View {
    @ObservedObject var model: AppModel
    @State private var example: AppModel?
    var body: some View {
        Group {
            if let example {
                Shell(model: example) {
                    self.example = nil
                    model.openExample = false
                }
            } else {
                Shell(model: model) {
                    model.lock()
                    model.openExample = true
                    example = AppModel(demo: true)
                }
            }
        }
        .tint(Color.iris)
        .environment(\.locale, Locale(identifier: "zh_CN"))
        .onReceive(Timer.publish(every: 4, on: .main, in: .common).autoconnect()) { _ in
            model.checkTimeout()
            model.extensions.tick()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if model.page == .vault { model.touch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let window = notification.object as? NSWindow, window.contentView?.window?.canBecomeMain == true,
               window.title.contains("TwinSync") { model.lock() }
        }
    }
}

struct Shell: View {
    @ObservedObject var model: AppModel
    var toggleExample: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            SideRail(model: model, toggleExample: toggleExample)
                .frame(width: 201)
            Rectangle().fill(Color.line).frame(width: 1)
            VStack(spacing: 0) {
                if let fatal = model.fatal {
                    EmptyNote(icon: "exclamationmark.triangle", title: "资料库未打开", message: fatal)
                } else {
                    if model.demo {
                        HStack {
                            Label("示例资料库  ·  所有更改仅在此处生效", systemImage: "sparkles")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.iris)
                            Spacer()
                            Button("结束体验", action: toggleExample).buttonStyle(.smallAction)
                        }.padding(.horizontal, 26).padding(.vertical, 8).background(Color.selected)
                    }
                    WorkspaceHeader(model: model)
                    switch model.page {
                    case .books: BooksPage(model: model, sample: toggleExample)
                    case .vault: VaultPage(model: model)
                    case .review: ReviewPage(model: model)
                    case .trash: TrashPage(model: model)
                    case .connections: ConnectPage(model: model)
                    case .history: HistoryPage(model: model)
                    case .updates: UpdateSettings(model: model, updates: model.updates)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.canvas)
        }
        .background(Color.canvas)
        .foregroundStyle(Color.strong)
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill").foregroundStyle(Color.iris)
                    Text(toast).font(.system(size: 13, weight: .medium)).lineLimit(3)
                    IconButton(title: "关闭", symbol: "xmark") { model.toast = nil }
                }.padding(.leading, 14).padding(.trailing, 7).padding(.vertical, 7)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.line))
                    .shadow(color: .black.opacity(0.09), radius: 14, y: 4)
                    .padding(.bottom, 18).padding(.leading, 200).padding(.horizontal, 20)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.toast)
        .sheet(item: $model.panel) { panel in
            Group {
                switch panel {
                case let .book(item, folder, parent): BookEditor(model: model, old: item, folder: folder, parent: parent)
                case let .password(item, origin): PasswordEditor(model: model, old: item, origin: origin)
                case let .inspectPassword(item, request): SavedPasswordSheet(model: model, item: item, request: request)
                case let .inbound(asset, source, url): ImportSheet(model: model, asset: asset, source: source, initialURL: url)
                case let .outbound(asset, ids, filtered):
                    ExportSheet(model: model, asset: asset, selection: ids, filtered: filtered)
                case let .pair(id): PairSheet(model: model, id: id)
                case let .compare(side, backup, source): CompareSheet(model: model, side: side, backup: backup, source: source)
                case .guide: GuideSheet()
                case let .restoreBackup(ref): RestoreSheet(model: model, ref: ref)
                }
            }.foregroundStyle(Color.strong).background(Color.canvas)
        }
        .alert(item: $model.confirmation) { item in
            Alert(title: Text(item.title), message: Text(item.message),
                  primaryButton: item.destructive ? .destructive(Text(item.action), action: item.perform)
                    : .default(Text(item.action), action: item.perform), secondaryButton: .cancel(Text("取消")))
        }
        .alert("未完成操作", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("知道了") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

struct SideRail: View {
    @ObservedObject var model: AppModel
    var toggleExample: () -> Void
    @State private var hover: Area?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                AppLogo(size: 46)
                VStack(alignment: .leading, spacing: 1) {
                    Text("双栖").font(.system(size: 18, weight: .bold))
                    Text("TwinSync").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundStyle(Color.quiet)
                }
            }.padding(.leading, 12).padding(.top, 21).padding(.bottom, 27)
            section("资料库", [.books, .vault, .trash])
            section("管理", [.review, .history, .connections, .updates]).padding(.top, 25)
            Spacer(minLength: 20)
            if model.demo {
                Button(action: toggleExample) { Label("返回我的资料库", systemImage: "arrow.backward") }.buttonStyle(.lightAction).padding(.leading, 9)
            } else {
                Button { model.panel = .guide } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "questionmark.circle").font(.system(size: 15))
                        Text("使用指南").font(.system(size: 13))
                        Spacer()
                        Text("⌘ /").font(.system(size: 11))
                    }.foregroundStyle(Color.quiet).padding(.horizontal, 23).frame(height: 35).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!model.canPresent)
            }
            DividerLine().padding(.horizontal, 16).padding(.vertical, 12)
            HStack(spacing: 10) {
                Glyph(name: model.unlocked ? "lock.open.fill" : "lock.shield.fill", tint: .ocean, size: 31)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.demo ? "仅示例数据" : "本机存储").font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(model.unlocked ? "密码库已解锁" : "密码库已锁定").font(.system(size: 11)).foregroundStyle(Color.quiet)
                }
                Spacer()
                if model.unlocked { IconButton(title: "锁定密码库", symbol: "lock.fill") { model.lock() } }
            }.padding(.horizontal, 17).padding(.bottom, 19)
        }.frame(maxHeight: .infinity).background(Color.rail.ignoresSafeArea())
    }
    @ViewBuilder
    private func section(_ name: String, _ areas: [Area]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.muted).padding(.leading, 13).padding(.bottom, 4)
            ForEach(areas) { page in
                let active = model.page == page
                Button { model.go(page) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page.icon).font(.system(size: 14, weight: .medium)).frame(width: 18)
                        Text(page.title).font(.system(size: 13.5, weight: active ? .semibold : .regular))
                        Spacer()
                        if let n = count(page) {
                            Text("\(n)").font(.system(size: 11.5, weight: .medium, design: .rounded))
                                .foregroundStyle(active ? Color.iris : .quiet)
                        }
                        if page == .connections && !model.sessions.isEmpty {
                            Circle().fill(Color.ocean).frame(width: 7, height: 7)
                        }
                    }.padding(.horizontal, 12).frame(height: 38).foregroundStyle(active ? Color.iris : .strong)
                        .background(active ? Color.selected : hover == page ? Color.strong.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).onHover { hover = $0 ? page : nil }
                    .accessibilityAddTraits(active ? .isSelected : []).disabled(!model.canNavigate || (model.demo && [.vault, .connections, .updates].contains(page)))
            }
        }.padding(.horizontal, 10)
    }
    private func count(_ area: Area) -> Int? {
        switch area {
        case .books: return model.index.links
        case .vault: return model.credentials?.count
        case .review: return model.reviewCount > 0 ? model.reviewCount : nil
        case .trash: return model.state.catalogue.trash.isEmpty ? nil : model.state.catalogue.trash.count
        default: return nil
        }
    }
}

struct WorkspaceHeader: View {
    @ObservedObject var model: AppModel
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 10) {
            Text(model.page.title).font(.system(size: 25, weight: .bold)).foregroundStyle(Color.strong)
            if model.busy { ProgressView().controlSize(.small) }
            Spacer(minLength: 4)
            if (model.page == .books || model.page == .vault) && model.fill == nil {
                if model.page == .books || model.unlocked {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Color.quiet)
                        TextField(model.page == .books ? "搜索书签或网址" : "搜索网站或账号", text: $model.search)
                            .textFieldStyle(.plain).font(.system(size: 13)).focused($focused)
                            .onChange(of: model.search) { _, _ in model.selection = []; model.touch() }
                        if !model.search.isEmpty {
                            Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.quiet) }.buttonStyle(.plain)
                        } else {
                            Button("⌘F") { focused = true }.keyboardShortcut("f").buttonStyle(.plain)
                                .font(.system(size: 11)).foregroundStyle(Color.muted)
                        }
                    }.padding(.horizontal, 11).frame(minWidth: 155, idealWidth: 220, maxWidth: 258).frame(height: 34)
                        .background(Color.soft, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? Color.iris : Color.line))
                        .padding(.trailing, 3)
                }
                Button { model.inbound(model.current) } label: { Label("导入", systemImage: "square.and.arrow.down") }
                    .buttonStyle(.secondaryAction).disabled(model.demo || !model.canPresent)
                Button { model.outbound(model.current) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.secondaryAction).disabled(model.demo || !model.canPresent || !model.hasExportableItems)
                    .help("送到浏览器前会先备份目标书签与密码")
                Button { model.newItem() } label: { Label(model.page == .books ? "新建书签" : "添加密码", systemImage: "plus") }
                    .buttonStyle(.primary).disabled(!model.canPresent || model.page == .vault && !model.unlocked)
            } else if model.page == .updates {
                Text("当前版本 \(model.updates.currentVersion)").note()
            } else if model.page == .history {
                Button { model.go(.review) } label: { Label("回写清单", systemImage: "checklist") }.buttonStyle(.secondaryAction)
            }
        }
        .padding(.horizontal, 28).padding(.top, 23).padding(.bottom, 20)
    }
}
