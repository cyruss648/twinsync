import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SyncCore
import LocalAuthentication

enum Area: String, CaseIterable, Identifiable {
    case books, vault, review, trash, connections, history, updates
    var id: String { rawValue }
    var title: String {
        switch self {
        case .books: return "书签"
        case .vault: return "密码库"
        case .review: return "回写清单"
        case .trash: return "最近删除"
        case .connections: return "浏览器连接"
        case .history: return "活动与备份"
        case .updates: return "软件更新"
        }
    }
    var icon: String {
        switch self {
        case .books: return "bookmark.fill"
        case .vault: return "key.fill"
        case .review: return "checklist"
        case .trash: return "trash"
        case .connections: return "arrow.triangle.2.circlepath"
        case .history: return "clock.arrow.circlepath"
        case .updates: return "arrow.down.circle"
        }
    }
}
enum Asset: String, Identifiable {
    case book, password
    var id: String { rawValue }
    var title: String { self == .book ? "书签" : "密码" }
    var fileFormat: String { self == .book ? "HTML" : "CSV" }
    var fileType: UTType { self == .book ? .html : .commaSeparatedText }
    var icon: String { self == .book ? "bookmark.fill" : "key.fill" }
}

enum Panel: Identifiable {
    case book(Mark?, folder: Bool, parent: String)
    case password(VaultItem?, origin: String)
    case inspectPassword(VaultItem, UUID)
    case inbound(Asset, VaultBrowser, URL?)
    case outbound(Asset, Set<String>?, filtered: Bool)
    case pair(UUID)
    case compare(Side, BackupRef?, Side?)
    case guide
    case restoreBackup(BrowserBackup)
    var id: String {
        switch self {
        case .book: return "book"
        case .password: return "password"
        case let .inspectPassword(_, session): return "inspect-" + session.uuidString
        case .inbound: return "inbound"
        case .outbound: return "outbound"
        case .pair: return "pair"
        case .compare: return "compare"
        case .guide: return "guide"
        case .restoreBackup: return "restore"
        }
    }
    var sensitive: Bool {
        switch self {
        case .password, .inspectPassword, .inbound(.password, _, _), .outbound, .compare, .restoreBackup: return true
        default: return false
        }
    }
}

struct Confirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let action: String
    var destructive = true
    let perform: () -> Void
}

struct CredentialRequest {
    let session: BrowserSession
    let request: String
    let origin: String
    let expires: Date
}

extension VaultBrowser {
    static let choices: [VaultBrowser] = [.chrome, .zen, .firefox, .safari, .edge, .brave]
    var bundleID: String {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .zen: return "app.zen-browser.zen"
        case .firefox: return "org.mozilla.firefox"
        case .safari: return "com.apple.Safari"
        case .edge: return "com.microsoft.edgemac"
        case .brave: return "com.brave.Browser"
        }
    }
    var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    var isFirefox: Bool { self == .zen || self == .firefox }
    func instructions(what: Asset, importing: Bool) -> String {
        switch (what, self) {
        case (.book, .chrome), (.book, .brave):
            return "打开书签管理器（⌥⌘B），点右上角 ⋮，选择“\(importing ? "导出" : "导入")书签”。"
        case (.book, .edge):
            return "打开收藏夹，在“更多选项”中\(importing ? "导出为 HTML" : "从收藏夹或书签 HTML 文件导入")。"
        case (.book, .zen), (.book, .firefox):
            return "打开“管理书签”（⇧⌘O），在“导入和备份”中选择“\(importing ? "导出书签到 HTML" : "从 HTML 导入书签")”。"
        case (.book, .safari):
            return importing ? "在 Safari 的“文件”菜单导出浏览数据。若得到 ZIP，请先解压并选其中的书签 HTML。" : "在 Safari 的“文件”菜单中选择从文件导入浏览数据或书签 HTML。"
        case (.password, .chrome), (.password, .brave):
            return "打开浏览器的密码管理工具 → 设置 → \(importing ? "导出密码，下载 CSV" : "导入密码，选择 CSV 文件")。"
        case (.password, .zen), (.password, .firefox):
            return "在地址栏输入 about:logins，点右上角 ⋯，选择“\(importing ? "导出密码" : "从文件导入")”。"
        case (.password, .edge):
            return "打开 Microsoft 密码管理器，在密码设置中选择\(importing ? "导出" : "从 CSV 导入")。"
        case (.password, .safari):
            if #unavailable(macOS 15) {
                return "打开 Safari 设置中的“密码”，验证身份后从更多菜单选择\(importing ? "导出密码" : "导入密码")。"
            }
            return "打开 Mac 的“密码”应用，在“文件”菜单选择“\(importing ? "导出所有密码" : "从文件导入密码")”。"
        }
    }
    func open(for asset: Asset) {
        let location: URL?
        if self == .safari && asset == .password {
            location = URL(fileURLWithPath: "/System/Applications/Passwords.app")
        } else { location = app }
        if let location { NSWorkspace.shared.openApplication(at: location, configuration: .init()) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var state = LibraryState()
    @Published var index = BookIndex([])
    @Published var page: Area = .books
    @Published var selectedFolder: String?
    @Published var bookBrowserFilter: VaultBrowser?
    @Published var sameAddress = false
    @Published var search = ""
    @Published var selection: Set<String> = []
    @Published var panel: Panel?
    @Published var confirmation: Confirmation?
    @Published var error: String?
    @Published var toast: String?
    @Published var fatal: String?
    @Published var busy = false
    @Published var sessions: [BrowserSession] = []
    @Published var installed: Set<Side> = []
    @Published var dirty: Set<Side> = []
    @Published var credentials: [VaultItem]?
    @Published var reminders = PrivateIndex()
    @Published var fill: CredentialRequest?
    @Published var originFilter = ""
    @Published var vaultBrowserFilter: VaultBrowser?
    @Published var openExample = false

    let demo: Bool
    var vault: Vault
    let legacySource: Vault
    let localPasswords: LocalVaultStore
    let passwordDirectory: URL
    @Published var legacyVault = false
    @Published var accountLoadError: String?
    @Published var indexReady = false
    var loadingAccounts: Task<(Vault, [VaultItem], Bool), Error>?
    let passwordAccess = PasswordAccess()
    #if DEBUG
    var passwordAuthenticatorForTesting: (() async throws -> Void)?
    #endif
    @Published var passwordDeadline: ContinuousClock.Instant?
    var preparingVault: Task<PrivateIndex, Error>?
    var expiryTask: Task<Void, Never>?
    var passwordPublication = PublicationGuard()
    var store: LibraryStore?
    var server: BridgeServer?
    lazy var updates = UpdateCenter()
    let extensions: BrowserExtensions
    var context: LAContext?
    @Published var lockEpoch = UUID()
    var publication = PublicationGuard()
    var authenticationStarted: ContinuousClock.Instant?
    var copiedChangeCount: Int?
    private var noticeID = UUID()
    private var tokens: [NSObjectProtocol] = []
    var bridgePath: URL { Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("TwinBridge") }
    var registration: Registration { Registration(executable: bridgePath) }
    var accountsReady: Bool { credentials != nil && accountLoadError == nil }
    var unlocked: Bool { passwordDeadline != nil && passwordAccess.isActive }
    var current: Asset { page == .vault ? .password : .book }
    var reviewCount: Int { state.catalogue.reviews.count + reminders.tasks.count }
    var writable: Bool { fatal == nil && !busy }
    var canNavigate: Bool { !busy && panel == nil && confirmation == nil && !openExample && context == nil }
    var hasExportableItems: Bool {
        if page == .vault { return accountsReady && !legacyVault && fill == nil && !visibleCredentials.isEmpty }
        guard page == .books, !index.order.isEmpty else { return false }
        if bookBrowserFilter == nil && selectedFolder == nil && !sameAddress && search.isEmpty { return true }
        return !visibleBooks.isEmpty
    }
    var canPresent: Bool { writable && panel == nil && confirmation == nil && fill == nil && !openExample && context == nil }
    var recentBrowser: VaultBrowser = .chrome

    init(demo: Bool = false, directory: URL = Identity.directory, listen: Bool = true,
         extensions: BrowserExtensions? = nil, legacy: Vault? = nil, passwordStore: LocalVaultStore? = nil) {
        self.demo = demo
        self.extensions = extensions ?? BrowserExtensions()
        self.passwordDirectory = directory
        self.legacySource = legacy ?? (demo ? .inMemory() : Vault())
        self.localPasswords = passwordStore ?? LocalVaultStore(directory: directory)
        self.vault = legacySource
        if demo {
            do { try populateExample() } catch { self.fatal = error.localizedDescription }
            return
        }
        do {
            let store = try LibraryStore(directory: directory)
            self.store = store
            state = try store.load()
            index = BookIndex(state.catalogue.items)
            if listen {
                updateRegistration()
                startServerIfNeeded()
            }
            if listen || extensions != nil { self.extensions.start(self) }
        } catch { fatal = error.localizedDescription }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.lock() }
            })
        }
        tokens.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.lock() } })
    }

    func go(_ area: Area, folder: String? = nil, duplicates: Bool = false) {
        cancelFill()
        search = ""
        originFilter = ""
        vaultBrowserFilter = nil
        selection = []
        sameAddress = duplicates
        selectedFolder = folder
        bookBrowserFilter = nil
        page = area
    }
    func notice(_ message: String) {
        toast = message
        let id = UUID()
        noticeID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            if self?.noticeID == id { self?.toast = nil }
        }
    }
    func persist(_ next: LibraryState) throws {
        guard fatal == nil else { throw Problem("本机状态不可用，未执行操作。") }
        if let store { try store.save(next) }
        else if !demo { throw Problem("资料库未就绪。") }
        if state.catalogue.revision != next.catalogue.revision {
            index = BookIndex(next.catalogue.items)
            selection.formIntersection(Set(index.byID.keys))
            if let selectedFolder, !selectedFolder.hasPrefix("@"), index.byID[selectedFolder] == nil {
                self.selectedFolder = nil
            }
        }
        state = next
    }
    func change(_ kind: Event.Category, _ text: String, block: (inout Catalogue) throws -> Void) throws {
        var next = state
        try block(&next.catalogue)
        next.log(kind, text)
        try persist(next)
    }
    func log(_ kind: Event.Category, _ text: String) {
        do { try change(kind, text) { _ in } }
        catch { self.error = "操作已执行，但未能记录活动。\(error.localizedDescription)" }
    }

    func removeBooks(_ ids: Set<String>) {
        guard canPresent else { return }
        let count = index.includingChildren(ids).count
        guard count > 0 else { return }
        confirmation = Confirmation(title: "将 \(count) 项移到最近删除？",
            message: "包含所选文件夹内的书签。浏览器中的原件会保留，可在回写清单中核对。", action: "移到最近删除") { [weak self] in
                guard let self, self.writable else { return }
                do {
                    try self.change(.change, "已移除 \(count) 个书签或文件夹") { try $0.remove(ids) }
                    self.selection = []
                    self.notice("已移到最近删除，可随时恢复。")
                } catch { self.error = error.localizedDescription }
            }
    }
    func restore(_ entry: TrashEntry) {
        guard canPresent else { return }
        do {
            try change(.restore, "已恢复 \(entry.items.count) 项") { try $0.restore(entry.id) }
            notice("已恢复到资料库。原上级目录不存在的项目会放在其他书签中。")
        } catch { self.error = error.localizedDescription }
    }
    func forget(_ entry: TrashEntry) {
        guard canPresent else { return }
        confirmation = Confirmation(title: "永久移除这组书签？", message: "无法再从最近删除恢复。回写清单和既有快照会保留。", action: "永久移除") { [weak self] in
            guard let self, self.writable else { return }
            do { try self.change(.change, "已清理一组删除记录") { $0.forget(entry.id) } }
            catch { self.error = error.localizedDescription }
        }
    }

    func newItem(folder: Bool = false) {
        guard canPresent else { return }
        if page == .vault {
            guard accountsReady, !legacyVault, !demo else { return }
            panel = .password(nil, origin: originFilter)
        } else {
            if page != .books { go(.books) }
            panel = .book(nil, folder: folder, parent: selectedFolder ?? "@bar")
        }
    }
    func inbound(_ asset: Asset, source: VaultBrowser? = nil, url: URL? = nil) {
        guard canPresent, !demo else { return }
        go(asset == .book ? .books : .vault)
        if asset == .password && !accountsReady {
            Task {
                guard self.canPresent, self.page == .vault, await self.loadAccountList(),
                      self.canPresent, self.accountsReady, self.page == .vault else { return }
                self.panel = .inbound(asset, source ?? self.recentBrowser, url)
            }
        } else { panel = .inbound(asset, source ?? recentBrowser, url) }
    }
    func outbound(_ asset: Asset) {
        guard canPresent, !demo, current == asset else { return }
        if asset == .password {
            guard accountsReady, !legacyVault, page == .vault else { return }
            let visible = Set(visibleCredentials.map(\.id))
            let ids = selection.isEmpty ? visible : selection.intersection(visible)
            guard !ids.isEmpty else { notice("当前没有可导出的账号。"); return }
            panel = .outbound(asset, ids.count == credentials?.count ? nil : ids, filtered: selection.isEmpty)
        } else {
            guard page == .books, !index.order.isEmpty else { return }
            let visible = Set(visibleBooks.map(\.id))
            let ids = selection.isEmpty ? visible : selection.intersection(visible)
            guard !ids.isEmpty else { notice("当前没有可导出的书签。"); return }
            let filtering = bookBrowserFilter != nil || sameAddress ||
                !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            panel = .outbound(asset, ids.count == index.order.count ? nil : ids,
                              filtered: selection.isEmpty && filtering)
        }
    }
    func openLink(_ mark: Mark) {
        if mark.folder { go(.books, folder: mark.id) }
        else if let raw = mark.url, BookmarkHTML.isSafeURL(raw), let url = URL(string: raw) { NSWorkspace.shared.open(url) }
    }

    private func populateExample() throws {
        let a = [
            Mark(id: "1", parent: "@bar", title: "设计灵感"),
            Mark(id: "2", parent: "1", title: "Design Resources", url: "https://developer.apple.com/design/resources/"),
            Mark(id: "3", parent: "1", title: "Fonts", url: "https://fonts.google.com/"),
            Mark(id: "4", parent: "@bar", title: "开发"),
            Mark(id: "5", parent: "4", title: "Swift 文档", url: "https://www.swift.org/documentation/"),
            Mark(id: "6", parent: "4", title: "MDN Web Docs", url: "https://developer.mozilla.org/"),
            Mark(id: "7", parent: "@bar", title: "Apple 开发者", url: "https://developer.apple.com/"),
            Mark(id: "8", parent: "@other", title: "The Swift Programming Language", url: "https://docs.swift.org/swift-book/"),
            Mark(id: "9", parent: "1", title: "SF Symbols", url: "https://developer.apple.com/sf-symbols/")
        ]
        let b = [
            Mark(id: "a", parent: "@bar", title: "开发"),
            Mark(id: "b", parent: "a", title: "MDN Web Docs", url: "https://developer.mozilla.org/"),
            Mark(id: "c", parent: "@bar", title: "阅读清单"),
            Mark(id: "d", parent: "c", title: "Internet Archive", url: "https://archive.org/"),
            Mark(id: "e", parent: "c", title: "Project Gutenberg", url: "https://www.gutenberg.org/"),
            Mark(id: "f", parent: "@other", title: "Web 技术参考", url: "https://developer.mozilla.org/"),
            Mark(id: "g", parent: "@other", title: "Zen Browser", url: "https://zen-browser.app/")
        ]
        var next = state
        for (values, origin) in [(a, VaultBrowser.chrome), (b, VaultBrowser.zen)] {
            let preview = try next.catalogue.preview(Snapshot(items: values), source: origin)
            try next.catalogue.merge(preview)
            next.log(.inbound, "从 \(origin.title) 导入 \(preview.links) 条示例书签")
        }
        try persist(next)
    }
}
