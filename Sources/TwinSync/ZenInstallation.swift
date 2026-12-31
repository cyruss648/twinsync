import SwiftUI
import SyncCore

/// The comparison is local. Zen may already have installed a newer version
/// than the one shipped with this copy of the Mac app.
enum ZenInstallationStatus: Equatable {
    case disconnected, awaitingPairing, unknown, temporary, installed, matches, updateAvailable, newer

    init(build: BrowserBuild?, packageVersion: String?) {
        guard let build else { self = .disconnected; return }
        guard build.installation == .normal, let version = build.version else {
            self = build.managed || build.installation == .development ? .temporary : .unknown
            return
        }
        guard let packageVersion else { self = .installed; return }
        if version == packageVersion { self = .matches }
        else if BrowserBuild.older(version, than: packageVersion) { self = .updateAvailable }
        else { self = .newer }
    }

    var label: String {
        switch self {
        case .disconnected, .awaitingPairing: return "待确认"
        case .unknown: return "未报告"
        case .temporary: return "临时加载"
        default: return "浏览器安装"
        }
    }

    var mayOfferInstallation: Bool {
        switch self {
        case .disconnected, .temporary, .unknown, .updateAvailable: return true
        case .awaitingPairing, .matches, .installed, .newer: return false
        }
    }

    var detail: String {
        switch self {
        case .disconnected: return "首次使用请登记本机连接并安装扩展。若已安装，请在 Zen 中启用扩展并点「重新连接」，无需重复安装。"
        case .awaitingPairing: return "扩展已连接。请核对配置编号，配对后再确认版本和安装方式。若只临时加载过扩展，可先保存网页并重启 Zen，再安装 XPI，无需先配对临时版。"
        case .unknown: return "尚未确认安装方式。请在 Zen 的附加组件管理器中核对，或在扩展中点「重新连接」。"
        case .temporary: return "当前为临时加载。安装 XPI 后，重启 Zen 也能保留扩展。"
        case .installed: return "当前扩展由 Zen 管理，重启后保留。"
        case .matches: return "运行版本与随附 XPI 一致。重启后保留，更新由 Zen 管理。"
        case .updateAvailable: return "随附 XPI 版本较新。可在 Zen 检查更新，或从随附文件更新。"
        case .newer: return "Zen 中的版本比随附 XPI 更新。请保留浏览器中的版本。"
        }
    }
}

struct ZenInstallation: View {
    let package: BrowserExtensions.ZenPackage
    let status: ZenInstallationStatus
    let build: BrowserBuild?
    let registered: Bool
    @Binding var instructionsVisible: Bool
    let addressCopied: Bool
    let copyAddress: () -> Void
    let copy: (ZenInstaller) -> Void
    let reveal: (ZenInstaller) -> Void
    let open: (ZenInstaller) -> Void

    private var installed: Bool { build?.installation == .normal }
    private var runningVersion: String {
        if status == .awaitingPairing { return "待配对" }
        if let build { return build.version ?? "未报告" }
        return registered ? "未连接" : "未登记"
    }
    private var highlight: Color {
        if status == .disconnected { return .quiet }
        return installed && status != .updateAvailable ? .ocean : .ember
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 14) {
                value("浏览器运行", runningVersion, highlight)
                Divider().frame(height: 28)
                value("随附 XPI", package.installer?.version ?? "未提供", .strong)
                Divider().frame(height: 28)
                value("安装方式", status.label, highlight)
                    .help("安装方式由已配对的扩展报告。安装时由 Zen 核验附加组件签名。")
                Link(destination: UpdatePolicy.project.appendingPathComponent("releases")) {
                    Label("历史版本", systemImage: "arrow.up.right.square")
                        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.iris)
                }.fixedSize().help("在 GitHub 查看各次发布的扩展安装包和说明")
            }.padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color.soft, in: RoundedRectangle(cornerRadius: 10))
            Label(registered ? status.detail : "请先点上方「登记本机连接」，以便 Zen 安装扩展后连接双栖。若已安装，只需登记并重新连接。",
                  systemImage: installed && status != .updateAvailable ? "checkmark.circle" : "info.circle")
                .font(.system(size: 12.5)).foregroundStyle(highlight).fixedSize(horizontal: false, vertical: true)
            if case .invalid(let issue) = package {
                Hint(text: issue, icon: "exclamationmark.triangle", color: .rust)
            }
            HStack(spacing: 8) {
                Text(verbatim: "about:addons").font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                IconButton(title: "复制 Zen 附加组件管理器地址", symbol: addressCopied ? "checkmark" : "doc.on.doc",
                           color: .iris, run: copyAddress)
                Spacer(minLength: 4)
                if let installer = package.installer {
                    Button("复制 XPI 路径") { copy(installer) }.buttonStyle(.smallAction)
                        .help("在文件选择窗口按 ⇧⌘G，粘贴路径并确认。")
                    Button("定位 XPI 文件") { reveal(installer) }.buttonStyle(.smallAction)
                        .help("在访达中显示随应用提供的 TwinSync-Zen.xpi")
                    if status.mayOfferInstallation {
                        Button(status == .updateAvailable ? "在 Zen 中更新…" : "在 Zen 中安装…") { open(installer) }
                            .buttonStyle(.primary).fixedSize()
                            .disabled(!registered)
                            .help(registered ? "仅请求 Zen 打开安装包。请核对浏览器配置并在 Zen 中确认权限。" : "先点上方「登记本机连接」。")
                    } else if status == .matches {
                        Button(instructionsVisible ? "收起安装步骤" : "查看安装步骤") { instructionsVisible.toggle() }
                            .buttonStyle(.lightAction)
                    }
                }
            }
            if package.installer != nil && (status.mayOfferInstallation || (status == .matches && instructionsVisible)) {
                Text("请在 Zen 中确认权限，无需先移除旧扩展。若未出现安装提示，请在 about:addons 点齿轮 →「从文件安装附加组件…」，选择 TwinSync-Zen.xpi。").note()
                if !installed {
                    Text("打开文件不代表已安装。连接后请核对运行版本。若仍显示临时版，重启 Zen 后再看。配置编号变化时需重新配对。").note()
                }
            }
            Text("正式版由 Zen 从 GitHub 检查更新。可在 about:addons 点齿轮 →「检查更新」，或在扩展详情中管理自动更新。").note()
        }
    }

    private func value(_ label: String, _ text: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(Color.quiet)
            Text(verbatim: text).font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}
