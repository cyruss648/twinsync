import SwiftUI
import SyncCore

/// The workspace header provides the page title and installed version.
struct UpdateSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updates: UpdateCenter
    @State private var history = false
    @State private var showDetails = false

    private var policy: UpdatePolicy { updates.policy }
    private var lastChecked: String {
        guard let date = updates.lastCheck else { return "尚无检查记录" }
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Locale(identifier: "zh_CN"))
        return "最近检查  " + date.formatted(style)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                VStack(spacing: 0) {
                    option("自动检查更新", detail: "默认每 30 分钟检查一次。配对、导入和写回期间会顺延。关闭后仍可手动检查。") {
                        HStack(spacing: 12) {
                            Picker("检查间隔", selection: Binding(get: { policy.minutes }, set: updates.setInterval)) {
                                ForEach(UpdatePolicy.intervals, id: \.self) { value in
                                    Text(value < 60 ? "每 \(value) 分钟" : "每 \(value / 60) 小时").tag(value)
                                }
                            }.labelsHidden().pickerStyle(.menu).frame(width: 116)
                                .disabled(!updates.configurable || !policy.checks)
                            setting("自动检查更新", value: policy.checks, action: updates.setChecks)
                        }
                    }
                    DividerLine()
                    option("自动下载并在退出时安装", detail: policy.checks
                           ? "开启后，双栖会在后台下载并验证新版本，等你退出时安装。默认关闭。"
                           : "先开启自动检查。重新开启后会沿用之前的下载选择。") {
                        setting("自动下载并在退出时安装", value: policy.checks && policy.downloads, action: updates.setDownloads)
                            .disabled(!policy.checks || !updates.canDownload)
                    }
                    DividerLine()
                    option("空闲时自动安装并重新打开", detail: idleExplanation) {
                        setting("空闲时自动安装并重新打开", value: policy.idleRestart, action: updates.setIdleRestart)
                            .disabled(!policy.canChangeIdle)
                    }
                    if let version = updates.preparedVersion {
                        DividerLine()
                        option("\(version) 已准备好", detail: "结束密码授权后可立即安装。已下载的更新也会在退出双栖时安装。") {
                            Button("安装并重新打开") { updates.installPrepared() }
                                .buttonStyle(.smallAction).disabled(!updates.canInstall)
                        }
                    }
                    DividerLine()
                    statusRow
                    DividerLine()
                    HStack(spacing: 18) {
                        Button { history = true } label: {
                            Label("更新记录", systemImage: "clock.arrow.circlepath").foregroundStyle(Color.ocean)
                        }.buttonStyle(.smallAction).help("查看安装包内附的更新记录，无需联网。")
                        Spacer(minLength: 8)
                        projectLink("GitHub 发布", path: "releases")
                        projectLink("反馈问题", path: "issues")
                    }.padding(.vertical, 15)
                }
                .padding(.horizontal, 18).card(padding: 0)
                .tint(Color.ocean)
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "lock.shield").font(.system(size: 12)).foregroundStyle(Color.quiet)
                    Text("检查和下载会连接 GitHub 发布服务。双栖不会上传你的书签、密码、备份或系统概况。")
                        .font(.system(size: 11.5)).foregroundStyle(Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, 4)
            }.padding(.horizontal, 28).padding(.bottom, 25)
        }
        .disabled(model.demo)
        .sheet(isPresented: $history) { OfflineUpdateHistory(version: updates.currentVersion) }
        .onChange(of: history) { _, visible in updates.setHistoryOpen(visible) }
        .onDisappear { updates.setHistoryOpen(false) }
    }

    private var idleExplanation: String {
        if policy.idleRestart && !policy.automaticInstall {
            return "此偏好已保留。开启自动检查和下载后才会生效，也可以单独关闭。"
        }
        return "需开启自动检查和下载。新版本就绪后，屏幕解锁、密码授权已结束且双栖退到后台空闲 30 秒时才会重启。默认关闭。"
    }

    private func option<Control: View>(_ title: String, detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.strong)
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.quiet)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            control().fixedSize()
        }.padding(.vertical, 15)
    }

    private func setting(_ label: String, value: Bool, action: @escaping (Bool) -> Void) -> some View {
        Toggle(label, isOn: Binding(get: { value }, set: action))
            .labelsHidden().toggleStyle(.switch).accessibilityLabel(label)
            .disabled(!updates.configurable)
    }

    private func projectLink(_ title: String, path: String) -> some View {
        Link(destination: UpdatePolicy.project.appendingPathComponent(path)) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .medium))
            }.foregroundStyle(Color.blue)
        }.font(.system(size: 12.5, weight: .medium)).tint(.blue)
    }

    private var statusRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(updates.status).font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(updates.issue == nil ? Color.strong : Color.ember)
                let secondary = updates.issue ?? updates.waiting ?? lastChecked
                Text(secondary).font(.system(size: 12))
                    .foregroundStyle(updates.issue == nil ? Color.quiet : Color.ember).help(secondary)
            }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if updates.inProgress { ProgressView().controlSize(.small).accessibilityLabel("正在处理软件更新") }
            IconButton(title: "查看更新状态详情", symbol: updates.issue == nil ? "info.circle" : "exclamationmark.triangle",
                       color: updates.issue == nil ? .quiet : .ember) { showDetails = true }
                .popover(isPresented: $showDetails, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("双栖 \(updates.currentVersion)").font(.headline)
                        Text(updates.status)
                        Text(lastChecked).foregroundStyle(.secondary)
                        if let waiting = updates.waiting { Text(waiting).foregroundStyle(.secondary) }
                        if let issue = updates.issue {
                            Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(Color.ember)
                        }
                        Text("更新来源  GitHub Releases").font(.caption).foregroundStyle(.secondary)
                    }.font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled).padding(17).frame(width: 345, alignment: .leading)
                }
            Button { updates.checkForUpdates() } label: {
                Text("检查更新…").foregroundStyle(Color.ocean)
            }.buttonStyle(.smallAction).disabled(!updates.canCheckForUpdates)
        }.padding(.vertical, 15)
    }
}

/// Display only local, bundled text. No web view or external Markdown resources.
private struct OfflineUpdateHistory: View {
    let version: String
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "clock.arrow.circlepath", title: "更新记录",
                        subtitle: "当前版本 \(version)  ·  随应用附带，可离线阅读", tint: .ocean)
            DividerLine()
            if lines.isEmpty {
                EmptyNote(icon: "doc.text", title: "暂无离线记录", message: "当前安装包没有附带更新记录。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(lines.indices, id: \.self) { index in
                            historyLine(lines[index])
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 10)
                }.textSelection(.enabled)
            }
            DividerLine()
            HStack {
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.primary).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 620, height: 520)
            .onAppear {
                guard let file = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
                      let notes = try? String(contentsOf: file, encoding: .utf8) else { return }
                lines = notes.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty && $0 != "---" && $0 != "# 更新记录" }
            }
    }

    @ViewBuilder private func historyLine(_ line: String) -> some View {
        if line.hasPrefix("#") {
            Text(verbatim: String(line.drop(while: { $0 == "#" || $0 == " " })))
                .font(.system(size: line.hasPrefix("###") ? 13 : 16, weight: .semibold))
                .foregroundStyle(Color.strong).padding(.top, 6)
        } else {
            let bullet = line.hasPrefix("- ") || line.hasPrefix("* ")
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if bullet { Text("•").foregroundStyle(Color.ocean) }
                Text(verbatim: bullet ? String(line.dropFirst(2)) : line)
                    .font(.system(size: 13)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
