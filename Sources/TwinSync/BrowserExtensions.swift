import AppKit
import SyncCore

/// The only source of new executable files is the installed app. Sparkle
/// verifies the app update; ExtensionFiles verifies each side and its history.
@MainActor
final class BrowserExtensions: ObservableObject {
    struct Row {
        var automatic: Bool
        var inventory: ExtensionInventory?
        var lastCheck: Date?
        var problem: String?
        var reload = BrowserReload()
    }

    enum Action: Equatable, Sendable {
        case automatic, check, install, backup, rollback(String), locate, reload
        case locateInstaller(ZenInstaller), openInstaller(ZenInstaller)
    }

    enum ZenPackage: Equatable, Sendable {
        case checking, absent, ready(ZenInstaller), invalid(String)

        init(_ store: ExtensionFiles) {
            do { self = try store.zenInstaller().map(Self.ready) ?? .absent }
            catch { self = .invalid(error.localizedDescription) }
        }

        var installer: ZenInstaller? {
            if case .ready(let result) = self { return result }
            return nil
        }
    }

    typealias ZenOpener = @MainActor (ZenInstaller, () async throws -> Void) async throws -> Void
    private let openZen: ZenOpener
    private let files: ExtensionFiles
    private let defaults: UserDefaults
    private weak var model: AppModel?
    private var queued = Set<Side>()
    private var observed = [Side: UUID]()
    private var nextCheck = ProcessInfo.processInfo.systemUptime + 1800
    private var scheduled = false
    @Published private var rows: [Side: Row]
    @Published private(set) var working: Side?
    @Published private(set) var zenPackage = ZenPackage.checking

    init(files: ExtensionFiles = ExtensionFiles(resources: Bundle.main.resourceURL),
         defaults: UserDefaults = .standard, openZen: ZenOpener? = nil) {
        self.files = files
        self.defaults = defaults
        self.openZen = openZen ?? BrowserEntry.openZenInstaller
        self.rows = Dictionary(uniqueKeysWithValues: Side.allCases.map {
            ($0, Row(automatic: !defaults.bool(forKey: Self.pauseKey($0))))
        })
    }

    private static func pauseKey(_ side: Side) -> String { "TwinSync.extensionUpdatesPaused." + side.rawValue }
    subscript(side: Side) -> Row { rows[side]! }
    func reloading(_ side: Side) -> Bool { self[side].reload.waiting != nil }
    var waiting: Bool { rows.values.contains { $0.reload.waiting != nil } }

    // Unpaired connections only indicate that the next step is pairing.
    // Their version and installation claims are deliberately ignored.
    var zenStatus: ZenInstallationStatus {
        if let peer = model?.pairedSession(.zen), peer.paired {
            return .init(build: peer.build, packageVersion: zenPackage.installer?.version)
        }
        return model?.sessions.contains(where: { !$0.closed && $0.side == .zen }) == true
            ? .awaitingPairing : .disconnected
    }

    // A normal add-on is managed by Zen. Never route its actions into the
    // unpacked directory, even if old backups remain after a migration.
    private func permitsDirectory(_ side: Side) -> Bool {
        guard side == .zen, let model else { return true }
        return model.pairedSession(.zen)?.build.installation != .normal
    }

    private var automaticZenDirectory: Bool {
        guard let model else { return false }
        if let session = model.pairedSession(.zen) { return session.paired && session.build.managed }
        // A packaged release waits for a paired development build to opt in.
        // A development app can still prepare its first unpacked copy offline.
        return zenPackage == .absent && model.state.links[.zen] == nil &&
            !model.sessions.contains(where: { $0.side == .zen })
    }

    func start(_ model: AppModel) {
        guard self.model == nil, !model.demo, model.fatal == nil, model.store != nil else { return }
        self.model = model
        request(model.installed)
    }

    func setAutomatic(_ value: Bool, for side: Side) {
        guard let model, model.canPresent, !reloading(side), permitsDirectory(side),
              model.installed.contains(side) else { return }
        setPreference(value, for: side)
        if value { request([side]) }
    }

    private func setPreference(_ value: Bool, for side: Side) {
        defaults.set(!value, forKey: Self.pauseKey(side))
        rows[side]?.automatic = value
    }

    func registrationChanged(from old: Set<Side>, to current: Set<Side>) {
        for side in old.subtracting(current) {
            queued.remove(side)
            observed.removeValue(forKey: side)
            rows[side] = Row(automatic: self[side].automatic)
        }
        request(current.subtracting(old))
    }

    func sessionsChanged() {
        guard let model else { return }
        for side in model.installed {
            guard let session = model.pairedSession(side), session.paired else {
                observed.removeValue(forKey: side)
                continue
            }
            guard observed[side] != session.id else { continue }
            observed[side] = session.id
            if session.build.installation == .normal {
                // A switch to a browser installation isn't a successful
                // acknowledgement of any earlier temporary-folder reload.
                rows[side] = Row(automatic: self[side].automatic)
                request([side])
                continue
            }
            var state = self[side].reload
            let verified = state.connected(session: session.id, instance: session.instance, peer: session.build)
            if state != self[side].reload { rows[side]?.reload = state }
            if verified { model.notice("\(side.title) 已确认加载扩展 \(session.build.version ?? "")。") }
            request([side])
        }
    }

    func acknowledged(_ message: FromExtension, by session: BrowserSession) {
        guard let key = message.request, let active = self[session.side].reload.waiting,
              active.session == session.id, active.id == key else { return }
        rows[session.side]?.reload.reply(session: session.id, request: key, accepted: message.ok == true)
    }

    func resetConnection(_ side: Side) {
        observed.removeValue(forKey: side)
        rows[side]?.reload = BrowserReload()
    }

    /// Coalesce startup, registration, browser handshakes and navigation.
    func request(_ sides: Set<Side>) {
        guard model != nil, !sides.isEmpty else { return }
        queued.formUnion(sides)
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            scheduled = false
            self.tick()
        }
    }

    func tick() {
        guard let model else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for side in Side.allCases where reloading(side) {
            var state = self[side].reload
            state.expire(now: now)
            if state != self[side].reload { rows[side]?.reload = state }
        }
        if now >= nextCheck {
            queued.formUnion(model.installed)
            nextCheck = now + 1800
        }
        guard !queued.isEmpty, model.canPresent, model.error == nil, working == nil,
              !model.updates.installingApplication,
              let side = Side.allCases.first(where: { queued.contains($0) && !reloading($0) }) else { return }
        queued.remove(side)
        perform(.automatic, side: side)
    }

    func confirmRollback(_ side: Side, to version: String) {
        guard let model, model.canPresent, !reloading(side), permitsDirectory(side),
              let inventory = self[side].inventory,
              let current = inventory.current, inventory.backups.contains(version) else { return }
        let target = side == .zen ? "Zen 临时扩展" : "Chrome 扩展"
        model.confirmation = Confirmation(
            title: "将 \(target)切换到 \(version)？",
            message: "先备份固定目录中的 \(current)，再从已校验的备份恢复。\(side == .zen ? "此目录" : "此浏览器")的自动更新会暂停。书签、密码和配对保持不变。" +
                (side == .zen ? "此操作不会更改 Zen 安装的 XPI。" : ""),
            action: "恢复 \(version)", destructive: false
        ) { [weak self] in
            Task { @MainActor in
                self?.perform(.rollback(version), side: side, expecting: inventory)
            }
        }
    }

    func perform(_ action: Action, side: Side, expecting snapshot: ExtensionInventory? = nil,
                 onLocated: ((URL) -> Void)? = nil) {
        guard let model, model.canPresent, !model.demo, working == nil, !reloading(side),
              !model.updates.installingApplication else {
            if action != .automatic { model?.notice("请等当前操作结束后重试。") }
            return
        }
        switch action {
        case .openInstaller(let installer):
            guard side == .zen, zenPackage.installer == installer, zenStatus.mayOfferInstallation else { return }
            guard model.installed.contains(.zen) else {
                model.notice("请先为 Zen 登记本机连接。仍可复制 XPI 路径在 Zen 中手动安装。")
                return
            }
        case .locateInstaller:
            guard side == .zen else { return }
        case .automatic: break
        default:
            guard permitsDirectory(side) else {
                model.notice("此扩展由 Zen 管理。请在 about:addons 中检查更新。")
                return
            }
        }
        let before = snapshot ?? self[side].inventory
        let automatic = self[side].automatic
        let store = files
        if case .rollback = action { setPreference(false, for: side) }
        // A periodic read must not interfere with a user's request in either
        // browser. Take the app-wide lock only at a write or an explicit action.
        working = side
        if action != .automatic { model.busy = true }
        Task { @MainActor in
            var ownsBusy = action != .automatic
            defer {
                working = nil
                if ownsBusy { model.busy = false }
                if !queued.isEmpty { self.request(queued) }
            }
            do {
                if side == .zen {
                    switch action {
                    case .openInstaller(let installer):
                        do {
                            try await openZen(installer) {
                                let package = await Task.detached { ZenPackage(store) }.value
                                zenPackage = package
                                guard model.installed.contains(.zen), package.installer == installer,
                                      zenStatus.mayOfferInstallation else {
                                    throw Problem("Zen 连接或安装包已变化，请重新核对。")
                                }
                            }
                            model.notice("已请求 Zen 打开 XPI。请确认权限，连接后再核对运行版本。")
                        } catch { model.error = error.localizedDescription }
                        return
                    case .automatic, .locateInstaller:
                        let package = await Task.detached { ZenPackage(store) }.value
                        zenPackage = package
                        if case .locateInstaller(let expected) = action {
                            guard package.installer == expected else {
                                model.error = "随应用提供的 Zen 安装包已变化或不可用，请核对版本后重试。"
                                return
                            }
                            onLocated?(expected.url)
                            return
                        }
                        // Do not inspect backups when the browser manages the
                        // add-on. A broken debug directory must be irrelevant.
                        if !permitsDirectory(side) || (package != .absent && !automaticZenDirectory) { return }
                    default: break
                    }
                }
                let old = try await Task.detached(priority: .userInitiated) { try store.inspect(side) }.value
                guard permitsDirectory(side) else { return }
                let inventory: ExtensionInventory
                if action == .automatic {
                    let allowed = side == .chrome || automaticZenDirectory
                    let decision = BrowserUpdatePolicy.next(registered: allowed && model.installed.contains(side),
                                                            automatic: self[side].automatic, current: old.current,
                                                            bundled: old.bundled, peer: model.pairedSession(side)?.build)
                    if decision == .install {
                        guard model.canPresent, model.error == nil, !model.updates.installingApplication else {
                            queued.insert(side)
                            return
                        }
                        ownsBusy = true
                        model.busy = true
                        inventory = try await Task.detached { try store.install(side, expecting: old) }.value
                    } else { inventory = old }
                } else {
                    inventory = try await Task.detached(priority: .userInitiated) {
                        if action == .locate {
                            return old.current == nil ? try store.install(side, expecting: old) : old
                        }
                        if action == .check { return old }
                        guard before == old else { throw Problem("扩展文件已变化，请重新检查版本。") }
                        switch action {
                        case .install: return try store.install(side, expecting: old)
                        case .backup: return try store.backup(side, expecting: old)
                        case .rollback(let version): return try store.rollback(side, to: version, expecting: old)
                        case .automatic, .locate, .locateInstaller, .openInstaller, .reload, .check: return old
                        }
                    }.value
                }
                guard permitsDirectory(side) else { return }
                var row = self[side]
                if old.current != inventory.current || before?.current != inventory.current {
                    row.reload = BrowserReload()
                }
                row.lastCheck = Date()
                row.inventory = inventory
                row.problem = nil
                rows[side] = row
                if action == .locate { onLocated?(inventory.target) }
                if action == .check { model.notice("\(side.title) 扩展版本和本地文件已核对。") }
                if action == .backup { model.notice("已校验并备份 \(side.title) 扩展 \(inventory.current ?? "")。") }
                if action == .install { model.notice("\(side.title) 固定目录已更新至 \(inventory.current ?? "")。") }
                if case .rollback = action { model.notice("\(side.title) 已恢复至 \(inventory.current ?? "")，自动更新已暂停。") }
                let manual: Bool
                switch action {
                case .automatic: manual = false
                case .install, .rollback, .reload: manual = true
                case .check, .backup, .locate, .locateInstaller, .openInstaller: return
                }
                if !ownsBusy && model.busy { queued.insert(side); return }
                requestReloadIfNeeded(side, inventory: inventory, manual: manual)
            } catch {
                guard permitsDirectory(side) else { return }
                var message = error.localizedDescription
                var recovered: ExtensionInventory?
                if case .rollback = action {
                    // A post-swap read can fail even when the original files were
                    // already replaced. Do not silently undo a possible rollback.
                    recovered = await Task.detached { try? store.inspect(side) }.value
                    if let before, recovered?.current == before.current, before.current != nil {
                        setPreference(automatic, for: side)
                    } else {
                        message += " 自动更新已暂停，请重新检查固定目录中的版本。"
                    }
                }
                rows[side]?.inventory = recovered
                rows[side]?.problem = message
                if action != .automatic { model.error = message }
            }
        }
    }

    private func requestReloadIfNeeded(_ side: Side, inventory: ExtensionInventory, manual: Bool) {
        guard let model, let target = inventory.current, let session = model.pairedSession(side),
              session.canReload, session.build.version != target else { return }
        if !manual {
            guard BrowserUpdatePolicy.next(registered: model.installed.contains(side), automatic: self[side].automatic,
                                           current: target, bundled: inventory.bundled, peer: session.build) == .reload else { return }
        }
        let idle = model.panel == nil && model.confirmation == nil && model.context == nil &&
            model.fill == nil && !model.openExample && model.error == nil && !model.updates.installingApplication
        if !idle && !manual { queued.insert(side); return }
        guard let request = rows[side]?.reload.begin(session: session.id, instance: session.instance, peer: session.build,
                                                     target: target, manual: manual, idle: idle,
                                                     now: ProcessInfo.processInfo.systemUptime) else { return }
        do { try session.reload(request) }
        catch { rows[side]?.reload.reply(session: session.id, request: request.id, accepted: false) }
    }
}
