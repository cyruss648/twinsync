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
    }

    private let files: ExtensionFiles
    private let defaults: UserDefaults
    private weak var model: AppModel?
    private var queued = Set<Side>()
    private var observed = [Side: UUID]()
    private var nextCheck = ProcessInfo.processInfo.systemUptime + 1800
    private var scheduled = false
    @Published private var rows: [Side: Row]
    @Published private(set) var working: Side?

    init(files: ExtensionFiles = ExtensionFiles(resources: Bundle.main.resourceURL),
         defaults: UserDefaults = .standard) {
        self.files = files
        self.defaults = defaults
        self.rows = Dictionary(uniqueKeysWithValues: Side.allCases.map {
            ($0, Row(automatic: !defaults.bool(forKey: Self.pauseKey($0))))
        })
    }

    private static func pauseKey(_ side: Side) -> String { "TwinSync.extensionUpdatesPaused." + side.rawValue }
    subscript(side: Side) -> Row { rows[side]! }
    func reloading(_ side: Side) -> Bool { self[side].reload.waiting != nil }
    var waiting: Bool { rows.values.contains { $0.reload.waiting != nil } }

    func start(_ model: AppModel) {
        guard self.model == nil, !model.demo, model.fatal == nil, model.store != nil else { return }
        self.model = model
        request(model.installed)
    }

    func setAutomatic(_ value: Bool, for side: Side) {
        guard let model, model.canPresent, !reloading(side), model.installed.contains(side) else { return }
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
        guard let model, model.canPresent, !reloading(side), let inventory = self[side].inventory,
              let current = inventory.current, inventory.backups.contains(version) else { return }
        model.confirmation = Confirmation(
            title: "将 \(side.title) 扩展切换到 \(version)？",
            message: "先备份固定目录中的 \(current)，再从已校验的备份恢复。此浏览器的自动更新会暂停。书签、密码和配对保持不变。",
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
                let old = try await Task.detached(priority: .userInitiated) { try store.inspect(side) }.value
                let inventory: ExtensionInventory
                if action == .automatic {
                    let decision = BrowserUpdatePolicy.next(registered: model.installed.contains(side),
                                                            automatic: self[side].automatic, current: old.current,
                                                            bundled: old.bundled, peer: nil)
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
                        case .automatic, .locate, .reload, .check: return old
                        }
                    }.value
                }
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
                case .check, .backup, .locate: return
                }
                if !ownsBusy && model.busy { queued.insert(side); return }
                requestReloadIfNeeded(side, inventory: inventory, manual: manual)
            } catch {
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
