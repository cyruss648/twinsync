import SwiftUI
import SyncCore

/// A new file on disk and a new session in the browser are distinct events.
struct ExtensionControls: View {
    @ObservedObject var manager: BrowserExtensions
    let side: Side
    let registered: Bool
    let session: BrowserSession?
    @Binding var instructionsVisible: Bool
    let reveal: () -> Void

    private var row: BrowserExtensions.Row { manager[side] }
    private var inventory: ExtensionInventory? { row.inventory }
    private var waiting: Bool { row.reload.waiting != nil }
    private var running: String { session.map { $0.build.version ?? "未报告" } ?? "未连接" }
    private var matches: Bool {
        guard let current = inventory?.current, let session, session.build.managed else { return false }
        return session.build.version == current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                version("浏览器运行", running, color: matches ? .ocean : session == nil ? .quiet : .ember)
                rule
                HStack(spacing: 5) {
                    version("固定目录", inventory == nil ? "—" : inventory?.current ?? "未准备",
                            color: inventory?.updateAvailable == true ? .ember : .strong)
                    if inventory?.current != nil {
                        IconButton(title: side == .chrome ? "在访达中显示 Chrome 扩展文件夹" : "在访达中显示 Zen 的 manifest.json",
                                   symbol: "folder", color: .iris, run: reveal)
                            .disabled(waiting || manager.working != nil)
                    }
                }.frame(maxWidth: .infinity)
                rule
                version("随应用提供", inventory?.bundled ?? "—", color: .strong)
                Spacer(minLength: 0)
                Toggle("随应用更新", isOn: Binding(get: { row.automatic },
                                                   set: { manager.setAutomatic($0, for: side) }))
                    .toggleStyle(.switch).controlSize(.small).captionLabel().fixedSize()
                    .disabled(!registered || waiting)
                    .help(registered ? "启动、连接和每 30 分钟核对一次随应用提供的版本。更新前自动备份，空闲时请求重载。" :
                          "登记本机连接后可自动更新此扩展。")
            }.padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color.soft, in: RoundedRectangle(cornerRadius: 10))
            status
            HStack(spacing: 8) {
                Button("检查更新") { manager.perform(.check, side: side) }
                    .buttonStyle(.smallAction).help("核验本地扩展文件，并与本次应用内附的版本比较。")
                if let inventory {
                    if inventory.updateAvailable || inventory.current == nil {
                        Button(inventory.current == nil ? "准备扩展" : "更新扩展") {
                            manager.perform(.install, side: side, expecting: inventory)
                        }.buttonStyle(.smallAction)
                    }
                    if let current = inventory.current {
                        if let session, session.build.managed, session.build.version != current {
                            Button("请求重载") { manager.perform(.reload, side: side, expecting: inventory) }
                                .buttonStyle(.smallAction).disabled(!session.canReload)
                        }
                        Button(inventory.currentBackedUp ? "当前版已备份" : "备份当前版") {
                            manager.perform(.backup, side: side, expecting: inventory)
                        }.buttonStyle(.smallAction).disabled(inventory.currentBackedUp)
                            .help("只备份固定目录中的扩展代码。书签和密码备份单独保存。")
                        Menu {
                            ForEach(inventory.backups, id: \.self) { version in
                                Button("恢复 \(version)") { manager.confirmRollback(side, to: version) }
                            }
                        } label: { Label("回滚", systemImage: "clock.arrow.circlepath") }
                            .menuStyle(.borderlessButton).fixedSize().padding(.leading, 3)
                            .disabled(inventory.backups.isEmpty)
                            .help(inventory.backups.isEmpty ? "还没有其他版本的备份。" : "从已校验的备份恢复，随后暂停自动更新。")
                    }
                }
                Spacer(minLength: 0)
                if let session, side == .chrome || manager.zenPackage == .absent {
                    Button(instructionsVisible ? "收起安装步骤" : session.build.managed ? "查看安装步骤" : "切换到固定目录") {
                        instructionsVisible.toggle()
                    }.buttonStyle(.lightAction)
                }
            }.disabled(waiting || manager.working != nil)
        }
    }

    private var rule: some View { Rectangle().fill(Color.line).frame(width: 1, height: 28) }

    private func version(_ label: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(Color.quiet)
            Text(verbatim: value).font(.system(size: 14, weight: .semibold, design: .monospaced)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        if let problem = row.problem {
            Hint(text: problem, icon: "exclamationmark.triangle", color: .rust)
        } else if let pending = row.reload.waiting {
            message("等待浏览器重新连接，确认是否已加载 \(pending.target)…", icon: "arrow.triangle.2.circlepath", color: .iris)
        } else if let inventory {
            if let current = inventory.current, BrowserBuild.older(current, than: "1.0.3"),
               session != nil, session?.build.version == nil {
                message("此旧版不支持版本上报或自动重载。双栖无法确认结果，请在浏览器中手动核对版本。", color: .ember)
            } else if let failure = row.reload.failure, !matches {
                let reason = failure == .refused ? "浏览器暂未接受重载。" :
                    failure == .timedOut ? "重连超时。" : "重连后未能确认目标版本。"
                let advice = side == .chrome ? "请确认开发者模式和扩展仍已开启，再重试或从固定目录重新加载。" :
                    "请在 Zen 空闲时重试。若已重启 Zen，需从固定目录重新临时载入。"
                message(reason + advice, color: .ember)
            } else if let session, side == .zen, !session.build.managed, session.build.installation == .unknown {
                message("尚未确认是从固定目录加载的临时扩展。请在 Zen 中核对安装方式。", color: .ember)
            } else if let session, !session.build.managed {
                message(session.build.version == nil ?
                        "旧扩展未报告版本。请从固定目录加载一次。已使用该目录时，在浏览器中点「\(side == .chrome ? "重新加载" : "重载")」。" :
                        "未检测到固定目录标记。请先在扩展中重新连接，仍无标记时从固定目录加载。", color: .ember)
            } else if inventory.current == nil {
                message(registered ? "准备扩展后，在浏览器中从固定目录加载一次。" : "登记本机连接后，双栖可自动准备并更新此扩展。")
            } else if inventory.updateAvailable {
                message("可更新到 \(inventory.bundled)。更新前会自动备份固定目录中的扩展。", color: .iris)
            } else if session != nil && !matches {
                message("浏览器仍在运行其他版本。可请求重载，或在浏览器中手动重新加载。", color: .ember)
            } else if !row.automatic && registered {
                message("自动更新已暂停。可手动检查，或开启「随应用更新」。")
            } else if matches {
                message("已检测到托管标记，浏览器运行版本与固定目录一致。", icon: "checkmark.circle", color: .ocean)
            } else if registered {
                message("文件已就绪。等待已配对的扩展连接并报告运行版本。")
            }
        } else if manager.working == side {
            message("正在核验扩展文件…")
        }
    }

    private func message(_ value: String, icon: String = "info.circle", color: Color = .quiet) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: icon)
            Text(value).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let date = row.lastCheck, !waiting, row.problem == nil {
                Text("检查于 \(date.formatted(date: .omitted, time: .shortened))")
                    .foregroundStyle(Color.quiet).font(.system(size: 11.5)).fixedSize().help(date.formatted())
            }
        }.font(.system(size: 12.5)).foregroundStyle(color)
    }
}
