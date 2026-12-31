import AppKit
import ApplicationServices
import Security
import SyncCore

/// Only call these entry points directly from a user action. There is no background
/// polling, permission prompt, AppleScript, synthetic input or access to profiles.
@MainActor
enum BrowserEntry {
    private static var busy = false

    static func openPasswords(_ browser: VaultBrowser) async throws -> String {
        try await open(browser, requestExport: false)
    }

    static func beginPasswordExport(_ browser: VaultBrowser) async throws -> String {
        try await open(browser, requestExport: true)
    }

    /// Forward exactly one bundled XPI to the verified Zen application. The
    /// browser owns all prompts, signature checks, installation and updates.
    static func openZenInstaller(_ installer: ZenInstaller, validate: () async throws -> Void) async throws {
        guard !busy else { throw Problem("正在打开浏览器，请稍后再试。") }
        busy = true
        defer { busy = false }
        let target = PasswordManagerTarget(.zen)
        let workspace = NSWorkspace.shared
        let manual = "可复制 XPI 路径，在 Zen 打开 about:addons，点齿轮并从文件安装。"
        guard let app = workspace.urlForApplication(withBundleIdentifier: target.identifier),
              await Task.detached(operation: { target.isOfficial(at: app) }).value else {
            throw Problem("未找到签名匹配的 Zen，已停止打开。\(manual)")
        }
        try await validate()
        try Task.checkCancellation()
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        options.addsToRecentItems = false
        options.promptsUserIfNeeded = false
        options.allowsRunningApplicationSubstitution = false
        guard let running = try? await workspace.open([installer.url], withApplicationAt: app, configuration: options),
              running.bundleIdentifier == target.identifier, !running.isTerminated else {
            throw Problem("未能确认 Zen 已打开安装包。请先查看浏览器提示。\(manual)")
        }
    }

    private static func managerPath(_ browser: VaultBrowser) -> String {
        switch browser {
        case .chrome, .zen, .firefox, .brave:
            guard let address = PasswordManagerTarget(browser).page else { return "请打开密码管理页。" }
            return "在 \(browser.title) 地址栏打开 \(address.absoluteString)。"
        case .edge: return "打开 Edge 的「…」菜单，选择「密码」。"
        case .safari:
            if #available(macOS 15, *) { return "打开系统「密码」应用。" }
            return "打开 Safari 的「设置」→「密码」。"
        }
    }

    static func instructions(_ browser: VaultBrowser) -> String {
        let path = managerPath(browser)
        switch browser {
        case .chrome, .brave: return path + "在「导出密码」旁点「下载文件」。"
        case .zen, .firefox: return path + "点页面右上角的「…」，选择「导出密码」或「导出登录信息」。"
        case .edge: return path + "从密码页的「…」菜单选择「导出密码」。"
        case .safari:
            if #available(macOS 15, *) { return path + "选择「文件」→「将所有密码导出到文件」。" }
            return path + "从「…」菜单选择「导出所有密码」。"
        }
    }

    private static func open(_ browser: VaultBrowser, requestExport: Bool) async throws -> String {
        guard !busy else { throw Problem("正在打开密码管理页，请勿重复发起。") }
        busy = true
        defer { busy = false }
        let target = PasswordManagerTarget(browser)
        let manual = requestExport
            ? instructions(browser) + "请自行完成验证并选择保存位置。CSV 含明文密码。"
            : managerPath(browser) + "请核对当前账户并手动完成操作。CSV 含明文密码。"
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: target.identifier),
              await Task.detached(operation: { target.isOfficial(at: app) }).value else {
            throw Problem("未找到签名匹配的应用，已停止打开。\(manual)")
        }
        try Task.checkCancellation()
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        options.addsToRecentItems = false
        options.promptsUserIfNeeded = false
        options.allowsRunningApplicationSubstitution = false
        // Direct the fixed internal URL to this app only. Launch Services acceptance
        // alone does not prove that the browser has navigated to the page.
        guard let page = target.page,
              let running = try? await workspace.open([page], withApplicationAt: app, configuration: options) else {
            try Task.checkCancellation()
            guard (try? await workspace.openApplication(at: app, configuration: options)) != nil else {
                throw Problem("无法自动打开应用。\(manual)")
            }
            return "已请求打开应用，请手动操作。\(manual)"
        }
        let opened = "已请求打开 \(browser.title) 密码管理页。"
        guard requestExport else { return opened + "如果页面未显示，请" + manual }
        guard browser == .chrome else { return opened + "仍需手动导出。" + manual }
        guard AXIsProcessTrusted() else {
            return opened + "当前没有辅助功能授权，请手动操作。" + manual
        }
        let pid = running.processIdentifier
        let fallback = opened + "未能确认导出入口，未自动点击。" + manual
        guard running.bundleIdentifier == target.identifier, pid > 1 else { return fallback }
        // Give the new page one chance to render. Never poll or retry a press.
        try await Task.sleep(for: .milliseconds(500))
        guard running.isActive, !running.isTerminated else { return fallback }
        let attempt = Task.detached { ChromeExportEntry(pid: pid).start() }
        let result = await withTaskCancellationHandler(operation: { await attempt.value },
                                                       onCancel: { attempt.cancel() })
        switch result {
        case .unavailable: return fallback
        case .requested:
            return "已触发 Chrome 的「下载文件」入口。请检查 Chrome 提示，自行完成验证并选择保存位置。CSV 含明文密码。"
        case .uncertain:
            return "已向 Chrome 发送一次请求，结果未知。请先检查是否已出现验证或保存窗口，避免重复导出。"
        }
    }
}

private struct PasswordManagerTarget: Sendable {
    static let chromePage = "chrome://password-manager/settings"
    let identifier: String
    let team: String?
    let page: URL?

    init(_ browser: VaultBrowser) {
        switch browser {
        case .chrome:
            identifier = "com.google.Chrome"; team = "EQHXZ8M8AV"; page = URL(string: Self.chromePage)
        case .zen:
            identifier = "app.zen-browser.zen"; team = "9V5K9TP787"; page = URL(string: "about:logins")
        case .firefox:
            identifier = "org.mozilla.firefox"; team = "43AQ936H96"; page = URL(string: "about:logins")
        case .brave:
            identifier = "com.brave.Browser"; team = "KL8N8XSYF4"; page = URL(string: "brave://password-manager/settings")
        case .edge:
            identifier = "com.microsoft.edgemac"; team = "UBF8T346G9"; page = nil
        case .safari:
            if #available(macOS 15, *) { identifier = "com.apple.Passwords" }
            else { identifier = "com.apple.Safari" }
            team = nil; page = nil
        }
    }

    // Do not launch an arbitrary application which merely claims the same bundle ID.
    func isOfficial(at url: URL) -> Bool {
        let anchor = team.map { "anchor apple generic and certificate leaf[subject.OU] = \"\($0)\"" }
                     ?? "anchor apple"
        let expression = "\(anchor) and identifier \"\(identifier)\""
        let flags: SecCSFlags = [SecCSFlags(rawValue: kSecCSDoNotValidateResources), .noNetworkAccess]
        var app: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &app) == errSecSuccess, let app,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(app, flags, requirement) == errSecSuccess
    }
}

/// A single, narrowly scoped action on Chrome's *initial* export button. Never
/// inspect other tabs, text fields, login rows, sheets, save or authentication UI.
private struct ChromeExportEntry {
    enum Outcome: Sendable { case unavailable, requested, uncertain }
    let pid: pid_t
    private let deadline = ContinuousClock.now + .seconds(1.25)

    func start() -> Outcome {
        guard AXIsProcessTrusted(), Identity.isBrowser(.chrome, pid: pid) else { return .unavailable }
        let app = AXUIElementCreateApplication(pid)
        guard let page = focusedPage(app), let button = exportButton(on: page),
              visible(button, in: app), let current = focusedPage(app), CFEqual(page, current),
              matchesExportButton(button), AXIsProcessTrusted(),
              value(app, kAXFrontmostAttribute) as? Bool == true,
              !Task.isCancelled, ContinuousClock.now < deadline else { return .unavailable }
        // A timeout may mean the browser opened a modal. Never repeat this action.
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success ? .requested : .uncertain
    }

    private func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var owner: pid_t = 0
        var result: CFTypeRef?
        guard !Task.isCancelled, ContinuousClock.now < deadline,
              AXUIElementGetPid(element, &owner) == .success, owner == pid,
              AXUIElementSetMessagingTimeout(element, 0.15) == .success,
              AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let item = value(node, key), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }

    private func focusedPage(_ app: AXUIElement) -> AXUIElement? {
        guard value(app, kAXFrontmostAttribute) as? Bool == true,
              let window = element(app, kAXFocusedWindowAttribute),
              var node = element(app, kAXFocusedUIElementAttribute) else { return nil }
        for _ in 0..<20 {
            guard let role = value(node, kAXRoleAttribute) as? String else { return nil }
            if role == "AXWebArea" {
                guard let owner = element(node, kAXWindowAttribute), CFEqual(window, owner),
                      let url = value(node, kAXURLAttribute) as? URL,
                      url.absoluteString == PasswordManagerTarget.chromePage else { return nil }
                return node
            }
            guard role != kAXWindowRole, role != kAXSheetRole,
                  let parent = element(node, kAXParentAttribute) else { return nil }
            node = parent
        }
        return nil
    }

    private func exportButton(on page: AXUIElement) -> AXUIElement? {
        var parents = [page]
        var remaining = 192
        var match: AXUIElement?
        while let parent = parents.popLast() {
            guard let children = value(parent, kAXChildrenAttribute) as? [AXUIElement],
                  children.count <= remaining else { return nil }
            remaining -= children.count
            for child in children {
                guard let role = value(child, kAXRoleAttribute) as? String else { return nil }
                switch role {
                case kAXGroupRole, kAXScrollAreaRole:
                    parents.append(child)
                case kAXButtonRole:
                    if value(child, kAXDOMIdentifierAttribute) as? String == "exportPasswordsButton" {
                        guard match == nil, matchesExportButton(child) else { return nil }
                        match = child
                    }
                default: break
                }
            }
        }
        return match
    }

    private func matchesExportButton(_ button: AXUIElement) -> Bool {
        guard value(button, kAXRoleAttribute) as? String == kAXButtonRole,
              value(button, kAXDOMIdentifierAttribute) as? String == "exportPasswordsButton",
              value(button, kAXEnabledAttribute) as? Bool == true else { return false }
        let title = value(button, kAXTitleAttribute) as? String ?? ""
        let name = title.isEmpty ? value(button, kAXDescriptionAttribute) as? String : title
        guard let name else { return false }
        return ["下载文件", "下載檔案", "Download file"].contains(name)
    }

    private func visible(_ button: AXUIElement, in app: AXUIElement) -> Bool {
        var point = CGPoint.zero
        var size = CGSize.zero
        var hit: AXUIElement?
        guard let position = value(button, kAXPositionAttribute),
              let dimensions = value(button, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return false }
        let frame = CGRect(origin: point, size: size)
        let x = Float(frame.midX), y = Float(frame.midY)
        // Accessibility hit testing checks clipping/occlusion only. No pointer events.
        guard x.isFinite, y.isFinite,
              AXUIElementCopyElementAtPosition(app, x, y, &hit) == .success, let hit else { return false }
        if CFEqual(hit, button) { return true }
        guard value(hit, kAXRoleAttribute) as? String == kAXStaticTextRole,
              let parent = element(hit, kAXParentAttribute) else { return false }
        return CFEqual(parent, button)
    }
}
