import AppKit
import Combine
import CoreGraphics
import Sparkle
import SyncCore

/// Sparkle owns network access, verification, download, the standard dialogs and
/// installation. TwinSync supplies the user's cadence and gates work on its UI.
@MainActor
final class UpdateCenter: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var policy = UpdatePolicy()
    @Published private(set) var configurable = false
    @Published private(set) var canDownload = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var canInstall = false
    @Published private(set) var inProgress = false
    @Published private(set) var status = "尚未检查更新"
    @Published private(set) var issue: String?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var preparedVersion: String?
    @Published private(set) var waiting: String?

    private static let idleKey = "TwinSync.restartWhenIdle"
    private static let checkedKey = "TwinSync.lastAcceptedCheck"
    private static let delayed = "app.twinsync.update.deferred"

    private weak var model: AppModel?
    private var controller: SPUStandardUpdaterController?
    private var observers = Set<AnyCancellable>()
    private var startPending = false
    private var wakeQueued = false
    private var screenLocked = false
    private var screenAsleep = false
    private var historyOpen = false
    private var checks = UpdatePolicy.Checks()
    private var installation = UpdatePolicy.Installation()
    private var installNow: (() -> Void)?
    private var resumeRelaunch: (() -> Void)?
    private var automaticRequest = false
    private var relaunchPending = false
    private var shortInterval: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    var installingApplication: Bool { relaunchPending || installation.phase == .requested }

    var currentVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }

    func start(model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        guard !model.demo else { status = "示例模式不运行更新服务"; return }
        let info = Bundle.main.infoDictionary ?? [:]
        guard Bundle.main.bundleURL.pathExtension == "app",
              info["SUFeedURL"] as? String == UpdatePolicy.feed.absoluteString,
              let verifier = info["SUPublicEDKey"] as? String, Data(base64Encoded: verifier)?.count == 32,
              ["SURequireSignedFeed", "SUVerifyUpdateBeforeExtraction", "SURequireFeedBundleIdentifier"]
                .allSatisfy({ info[$0] as? Bool == true }) else {
            status = "当前版本未启用应用内更新"
            issue = "更新源或签名验证配置不完整。可前往 GitHub 发布页面查看正式版本。"
            return
        }
        let control = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        controller = control
        control.updater.sendsSystemProfile = false
        lastCheck = UserDefaults.standard.object(forKey: Self.checkedKey) as? Date
        if lastCheck != nil { status = "可检查新版本" }
        startPending = true
        observe(model, control.updater)
        wake()
    }

    func checkForUpdates() {
        guard let model, !model.demo else { return }
        guard let controller, configurable, activity.mayCheck, controller.updater.canCheckForUpdates,
              installNow == nil, resumeRelaunch == nil else {
            model.notice(waiting ?? issue ?? (preparedVersion == nil ? "更新服务正在处理中，请稍后再试。" : "新版本已就绪，请到软件更新页面安装。"))
            return
        }
        checks.clear()
        shortInterval?.cancel()
        controller.checkForUpdates(nil)
    }

    func setChecks(_ value: Bool) {
        guard configurable, let updater = controller?.updater else { return }
        if !value { shortInterval?.cancel(); checks.clear() }
        updater.automaticallyChecksForUpdates = value
        refresh()
        wake()
    }

    func setInterval(_ minutes: Int) {
        guard configurable, policy.checks, UpdatePolicy.intervals.contains(minutes) else { return }
        shortInterval?.cancel()
        checks.clear()
        controller?.updater.updateCheckInterval = TimeInterval(minutes * 60)
        refresh()
        wake()
    }

    func setDownloads(_ value: Bool) {
        guard configurable, canDownload, policy.checks else { return }
        controller?.updater.automaticallyDownloadsUpdates = value
        refresh()
        wake()
    }

    func setIdleRestart(_ value: Bool) {
        guard configurable, !value || (policy.checks && policy.downloads) else { return }
        UserDefaults.standard.set(value, forKey: Self.idleKey)
        refresh()
        wake()
    }

    func setHistoryOpen(_ visible: Bool) {
        historyOpen = visible
        wake()
    }

    func installPrepared() {
        guard let installNow, installation.requestManually(activity: activity) else { return }
        let handler = resumeRelaunch ?? installNow
        resumeRelaunch = nil
        automaticRequest = false
        requestRelaunch(handler)
    }

    /// Final check when the installer's asynchronous quit reaches AppKit.
    /// A normal user-initiated quit has no installation request.
    var shouldDelayUpdateQuit: Bool {
        relaunchPending && !policy.allowsRestart(automatic: automaticRequest, activity: activity)
    }

    func terminationCancelled() {
        guard relaunchPending || installation.phase == .requested else { return }
        relaunchPending = false
        installation.pause()
        automaticRequest = false
        status = "已暂停安装"
        issue = "双栖暂时无法退出。请结束当前操作后手动安装。"
        wake()
    }

    private var activity: UpdatePolicy.Activity {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let unlocked = !screenLocked && !screenAsleep && session?[kCGSessionOnConsoleKey as String] as? Bool == true &&
            session?["CGSSessionScreenIsLocked"] as? Bool != true
        let occupied = model?.canPresent != true || model?.error != nil || model?.copiedChangeCount != nil ||
            historyOpen || model?.extensions.waiting == true || NSApp.modalWindow != nil ||
            NSApp.windows.contains(where: { $0.attachedSheet != nil })
        return .init(occupied: occupied, screenUnlocked: unlocked,
                     vaultLocked: model?.unlocked == false, inBackground: !NSApp.isActive)
    }

    private func observe(_ model: AppModel, _ updater: SPUUpdater) {
        model.extensions.objectWillChange.sink { [weak self] _ in self?.wake() }.store(in: &observers)
        model.objectWillChange.sink { [weak self] _ in
            self?.installation.interruptQuietPeriod()
            self?.wake()
        }.store(in: &observers)
        func monitor<T>(_ key: KeyPath<SPUUpdater, T>) {
            updater.publisher(for: key, options: [.new]).sink { [weak self] _ in self?.wake() }.store(in: &observers)
        }
        monitor(\.automaticallyChecksForUpdates)
        monitor(\.automaticallyDownloadsUpdates)
        monitor(\.allowsAutomaticUpdates)
        monitor(\.updateCheckInterval)
        monitor(\.sessionInProgress)
        monitor(\.canCheckForUpdates)
        let workspace = NSWorkspace.shared.notificationCenter
        func listen(_ center: NotificationCenter, _ name: Notification.Name, change: @escaping (UpdateCenter) -> Void) {
            center.publisher(for: name).receive(on: RunLoop.main).sink { [weak self] _ in
                guard let self else { return }
                change(self)
                self.installation.interruptQuietPeriod()
                self.wake()
            }.store(in: &observers)
        }
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            listen(workspace, event) { $0.screenAsleep = true }
        }
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            listen(workspace, event) { $0.screenAsleep = false }
        }
        for event in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                      NSWindow.didEndSheetNotification] {
            listen(.default, event) { _ in }
        }
        for event in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification] {
            listen(workspace, event) { _ in }
        }
        listen(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")) { $0.screenLocked = true }
        listen(DistributedNotificationCenter.default(), .init("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
    }

    // KVO and objectWillChange can run inside Sparkle's state transitions. Wait
    // for the next main-actor turn and coalesce these notifications.
    private func wake() {
        guard !wakeQueued else { return }
        wakeQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.wakeQueued = false
            self.process()
        }
    }

    private func refresh() {
        guard let updater = controller?.updater else { return }
        let options = UpdatePolicy(checks: updater.automaticallyChecksForUpdates,
                                   downloads: updater.automaticallyDownloadsUpdates,
                                   idleRestart: UserDefaults.standard.bool(forKey: Self.idleKey),
                                   seconds: updater.updateCheckInterval)
        if options != policy { policy = options }
        if !policy.checks { checks.clear(); shortInterval?.cancel() }
        let state = activity
        let installing = installation.phase == .requested
        let message: String?
        if !state.screenUnlocked { message = "请解锁屏幕后继续。" }
        else if state.occupied { message = "当前操作结束后继续检查或安装。" }
        else if !state.vaultLocked && (preparedVersion != nil || resumeRelaunch != nil) { message = "请先结束密码授权再安装。" }
        else if checks.pending { message = "当前更新任务结束后会再检查。" }
        else { message = nil }
        if waiting != message { waiting = message }
        let check = configurable && state.mayCheck && updater.canCheckForUpdates && installNow == nil && resumeRelaunch == nil
        let install = installNow != nil && !installing && state.mayRestart
        let session = installing || (updater.sessionInProgress && installNow == nil && resumeRelaunch == nil)
        if canCheckForUpdates != check { canCheckForUpdates = check }
        if canInstall != install { canInstall = install }
        if inProgress != session { inProgress = session }
        if canDownload != updater.allowsAutomaticUpdates { canDownload = updater.allowsAutomaticUpdates }
    }

    private func process() {
        guard let updater = controller?.updater, model != nil else { return }
        let state = activity
        if startPending && state.mayCheck {
            startPending = false
            do {
                try updater.start()
                configurable = true
            } catch {
                status = "更新服务无法启动"
                issue = error.localizedDescription
            }
        }
        refresh()
        guard configurable else {
            if startPending && state.screenUnlocked { scheduleRecheck() }
            return
        }
        if let resume = resumeRelaunch, !automaticRequest, state.mayRestart {
            resumeRelaunch = nil
            requestRelaunch(resume)
            return
        }
        if let installNow,
           installation.requestIfIdle(policy: policy, activity: state,
                                      uptime: ProcessInfo.processInfo.systemUptime) {
            let handler = resumeRelaunch ?? installNow
            resumeRelaunch = nil
            automaticRequest = true
            requestRelaunch(handler)
            return
        }
        let ready = canCheckForUpdates && !updater.sessionInProgress
        if checks.take(enabled: policy.checks, ready: ready) {
            updater.checkForUpdatesInBackground()
            return
        }
        // Clipboard cleanup and the end of a system authentication prompt do
        // not publish model changes. Re-enable the controls when either ends.
        let watching = (resumeRelaunch != nil && !automaticRequest) || checks.pending ||
            model?.copiedChangeCount != nil || model?.context != nil ||
            (installation.phase == .prepared && policy.automaticInstall && state.inBackground)
        if watching && state.screenUnlocked { scheduleRecheck() }
    }

    private func scheduleRecheck() {
        guard recheck == nil else { return }
        recheck = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.recheck = nil
            self?.wake()
        }
    }

    private func requestRelaunch(_ handler: () -> Void) {
        relaunchPending = true
        issue = nil
        status = "正在准备安装并重新打开双栖…"
        refresh()
        handler()
    }

    // MARK: Sparkle 2.11

    func feedURLString(for updater: SPUUpdater) -> String? { UpdatePolicy.feed.absoluteString }

    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        shortInterval?.cancel()
        let current = UpdatePolicy(checks: updater.automaticallyChecksForUpdates, seconds: updater.updateCheckInterval)
        guard let interval = current.earlierCheck(sparkleDelay: delay, last: updater.lastUpdateCheckDate,
                                                 now: Date()) else { return }
        shortInterval = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            guard let self, let updater = self.controller?.updater else { return }
            self.checks.deferCheck(enabled: updater.automaticallyChecksForUpdates)
            self.wake()
        }
    }

    func updaterWillNotScheduleUpdateCheck(_ updater: SPUUpdater) {
        shortInterval?.cancel()
        checks.clear()
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let background = updateCheck == .updatesInBackground
        guard activity.mayCheck, resumeRelaunch == nil, installNow == nil,
              !background || updater.automaticallyChecksForUpdates else {
            if background { checks.deferCheck(enabled: updater.automaticallyChecksForUpdates) }
            wake()
            throw NSError(domain: Self.delayed, code: 1, userInfo: [NSLocalizedDescriptionKey: "当前操作结束后再检查更新。"])
        }
        shortInterval?.cancel()
        checks.clear()
        issue = nil
        status = "正在检查新版本…"
        lastCheck = Date()
        UserDefaults.standard.set(lastCheck, forKey: Self.checkedKey)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        status = "发现新版本 \(item.displayVersionString)"
        issue = nil
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        status = "当前没有可安装的更新"
        issue = nil
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        status = "正在下载 \(item.displayVersionString)…"
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        status = "正在验证 \(item.displayVersionString)…"
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        status = "已取消下载"
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock handler: @escaping () -> Void) -> Bool {
        refresh()
        status = "\(item.displayVersionString) 已就绪，将在退出时安装"
        // Returning false keeps the normal install-on-quit behavior. Retain the
        // immediate handler only for users who explicitly requested idle restart.
        guard policy.automaticInstall else { return false }
        preparedVersion = item.displayVersionString
        installNow = handler
        installation.prepare()
        wake()
        return true
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock handler: @escaping () -> Void) -> Bool {
        let state = activity
        if automaticRequest {
            guard !state.idle || !policy.automaticInstall else { return false }
            // Preferences or foreground state changed during the installer handoff.
            // Start a fresh quiet period, and keep an explicit install available.
            installation.prepare()
        } else if state.mayRestart { return false }
        relaunchPending = false
        resumeRelaunch = handler
        status = "等待安全安装 \(item.displayVersionString)"
        wake()
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        relaunchPending = true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        preparedVersion = nil
        installNow = nil
        resumeRelaunch = nil
        automaticRequest = false
        relaunchPending = false
        installation = .init()
        if let error = error as NSError? {
            if error.domain == Self.delayed {
                status = checks.pending ? "检查已顺延" : "当前操作结束后可手动检查"
                issue = nil
            } else if error.domain == SUSparkleErrorDomain, error.code == SUError.noUpdateError.rawValue {
                status = "当前没有可用的新版本"
                issue = nil
            } else if error.domain == SUSparkleErrorDomain, error.code == SUError.installationCanceledError.rawValue {
                status = "已取消安装"
                issue = nil
            } else {
                status = "更新未完成"
                issue = error.localizedDescription
            }
        } else if status == "正在检查新版本…" { status = "本次检查已结束" }
        wake()
    }

    deinit {
        shortInterval?.cancel()
        recheck?.cancel()
    }
}
