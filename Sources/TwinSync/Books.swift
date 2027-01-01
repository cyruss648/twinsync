import SwiftUI
import AppKit
import SyncCore

@MainActor
extension AppModel {
    var visibleBooks: [Mark] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var values: [Mark]
        if sameAddress {
            values = index.order.filter { $0.url.map(index.sameURL.contains) ?? false }
        } else if let folder = selectedFolder {
            if query.isEmpty { values = index.children[folder] ?? [] }
            else {
                let ids = index.includingChildren([folder])
                values = index.order.filter { ids.contains($0.id) && $0.id != folder }
            }
        } else { values = index.order }
        if let source = bookBrowserFilter {
            values = values.filter { state.catalogue.sources[$0.id, default: []].contains(source) }
        }
        if !query.isEmpty {
            values = values.filter { $0.displayTitle.localizedCaseInsensitiveContains(query)
                || ($0.url ?? "").localizedCaseInsensitiveContains(query) }
        }
        return values
    }
}

struct BooksPage: View {
    @ObservedObject var model: AppModel
    var sample: () -> Void
    @State private var sortName = false
    @State private var target = false

    private var rows: [Mark] {
        var values = model.visibleBooks
        if sortName {
            values.sort { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        } else if model.sameAddress {
            values.sort { $0.url ?? "" < $1.url ?? "" }
        } else { values = values.filter(\.folder) + values.filter { !$0.folder } }
        return values
    }
    var body: some View {
        let records = rows
        VStack(spacing: 0) {
            if model.index.order.isEmpty {
                Welcome(model: model, sample: sample)
            } else {
                controls
                if let folder = model.selectedFolder {
                    HStack(spacing: 8) {
                        Button {
                            model.go(.books, folder: model.index.byID[folder]?.parent)
                        } label: { Label("返回", systemImage: "chevron.left") }.buttonStyle(.lightAction)
                        Text(model.index.path(folder)).lineLimit(1).truncationMode(.head).captionLabel()
                        Spacer()
                    }.padding(.horizontal, 22).padding(.bottom, 10)
                }
                if records.isEmpty {
                    EmptyNote(icon: "magnifyingglass", title: "没有符合条件的项目", message: "试试其他关键词，或清除筛选条件。")
                    Button("查看全部书签") { model.go(.books) }.buttonStyle(.secondaryAction)
                    Spacer(minLength: 48)
                } else {
                    Table(records, selection: $model.selection) {
                        TableColumn("名称与网址") { item in
                            HStack(spacing: 10) {
                                if item.folder { Glyph(name: "folder.fill", tint: .iris, size: 32) }
                                else { Monogram(title: item.displayTitle, site: item.url ?? "") }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayTitle).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                                    if let url = item.url { Text(url).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                                    else { Text("\(model.index.children[item.id]?.count ?? 0) 个项目").font(.system(size: 11.5)).foregroundStyle(.secondary) }
                                }
                            }.frame(height: 52).help(item.url ?? "双击进入文件夹")
                        }.width(min: 208, ideal: 286)
                        TableColumn("位置") { item in
                            let path = model.index.path(item.parent)
                            Text(path).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle).help(path)
                        }.width(min: 104, ideal: 135)
                        TableColumn("关联浏览器") { item in
                            Origins(targets: model.state.catalogue.sources[item.id] ?? [])
                        }.width(min: 84, ideal: 105, max: 134)
                        TableColumn("操作") { item in
                            HStack(spacing: 1) {
                                IconButton(title: "编辑", symbol: "pencil") { edit(item) }
                                IconButton(title: "移到最近删除", symbol: "trash", color: .rust) { model.removeBooks([item.id]) }
                            }
                        }.width(64)
                    }
                    .tableStyle(.inset(alternatesRowBackgrounds: false))
                    .contextMenu(forSelectionType: String.self) { ids in
                        if ids.count == 1, let id = ids.first, let item = model.index.byID[id] {
                            Button(item.folder ? "打开文件夹" : "在默认浏览器打开") { model.openLink(item) }
                            Button("编辑或移动") { edit(item) }
                            if let url = item.url {
                                Button("复制网址") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(url, forType: .string)
                                }
                            }
                            Divider()
                        }
                        if !ids.isEmpty {
                            Button("导出所选项目…") { model.selection = ids; model.outbound(.book) }.disabled(model.demo)
                            Button("移到最近删除", role: .destructive) { model.removeBooks(ids) }
                        } else { Button("新建文件夹") { model.newItem(folder: true) } }
                    } primaryAction: { ids in
                        if ids.count == 1, let id = ids.first, let item = model.index.byID[id] { model.openLink(item) }
                    }
                    .onDeleteCommand { model.removeBooks(model.selection) }
                    .padding(.horizontal, 14)
                }
                DividerLine()
                HStack(spacing: 15) {
                    Text(model.selection.isEmpty ? "显示 \(records.count) 项" : "已选 \(model.selection.count) 项").font(.system(size: 12, weight: .medium))
                    if model.sameAddress { Text("网址相同的书签可能属于不同目录，请核对后再移除。").note() }
                    Spacer()
                    if !model.selection.isEmpty {
                        Button("移到最近删除") { model.removeBooks(model.selection) }.buttonStyle(.smallAction)
                        Button("清除选择") { model.selection = [] }.buttonStyle(.lightAction)
                    } else { Text("双击打开  ·  按住 ⌘ 多选").note() }
                }.padding(.horizontal, 26).frame(height: 45)
            }
        }
        .disabled(model.busy)
        .overlay {
            if target { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.iris, style: StrokeStyle(lineWidth: 2, dash: [7, 4])).padding(16) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.canPresent, !model.demo, urls.count == 1, let url = urls.first, url.isFileURL else { return false }
            switch url.pathExtension.lowercased() {
            case "html", "htm": model.inbound(.book, url: url)
            case "csv": model.inbound(.password, url: url)
            default: model.error = "请选择浏览器导出的书签 HTML 或密码 CSV。"; return false
            }
            return true
        } isTargeted: { target = $0 && !model.demo }
    }

    var controls: some View {
        HStack(spacing: 6) {
            filterButton("全部", key: nil)
            filterButton("书签栏", key: "@bar")
            filterButton("其他书签", key: "@other")
            Button { model.go(.books, duplicates: true) } label: {
                Text("相同网址").font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(model.sameAddress ? Color.iris : .quiet)
                    .padding(.horizontal, 11).frame(height: 30)
                    .background(model.sameAddress ? Color.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain)
            Spacer(minLength: 4)
            Menu {
                Button("全部来源") { model.bookBrowserFilter = nil; model.selection = [] }
                ForEach(VaultBrowser.choices) { browser in
                    Button(browser.title) { model.bookBrowserFilter = browser; model.selection = [] }
                }
            } label: { Label(model.bookBrowserFilter?.title ?? "浏览器", systemImage: "line.3.horizontal.decrease") }
                .menuStyle(.borderlessButton).fixedSize().frame(minWidth: 84)
            IconButton(title: sortName ? "按导入顺序" : "按名称排序", symbol: "arrow.up.arrow.down", color: sortName ? .iris : .quiet) { sortName.toggle() }
            Button { model.newItem(folder: true) } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }.buttonStyle(.smallAction)
        }.padding(.horizontal, 25).padding(.bottom, 14)
    }
    func filterButton(_ title: String, key: String?) -> some View {
        let active = !model.sameAddress && model.selectedFolder == key
        return Button { model.go(.books, folder: key) } label: {
            Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(active ? Color.iris : .quiet)
                .padding(.horizontal, 12).frame(height: 30).background(active ? Color.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }
    func edit(_ item: Mark) {
        guard model.canPresent else { return }
        model.panel = .book(item, folder: item.folder, parent: item.parent)
    }
}

struct Origins: View {
    var targets: Set<VaultBrowser>
    var body: some View {
        let names = VaultBrowser.choices.filter(targets.contains)
        HStack(spacing: 3) {
            if names.isEmpty { Text("本机").font(.system(size: 12)).foregroundStyle(.secondary) }
            ForEach(Array(names.prefix(3))) { browser in BrowserIcon(browser: browser, size: 20) }
            if names.count == 1, let name = names.first?.title { Text(name).font(.system(size: 12)).lineLimit(1) }
            if names.count > 3 { Text("+\(names.count - 3)").font(.system(size: 11)) }
        }.help(names.map(\.title).joined(separator: "、") + " · 导入来源或导出目标")
    }
}

struct Monogram: View {
    var title: String
    var site: String
    private static let colors: [Color] = [.iris, .ocean, .ember, .ink(0x3067BA, 0x88BAFF), .ink(0xB94675, 0xF19BBC)]
    var body: some View {
        let host = URL(string: site)?.host ?? title
        let code = host.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        let index = Int(code) % Self.colors.count
        let tint = Self.colors[index]
        Text(String(title.first ?? "•").uppercased()).font(.system(size: 14, weight: .semibold, design: .rounded))
            .foregroundStyle(tint).frame(width: 32, height: 32)
            .background(tint.opacity(0.105), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct Welcome: View {
    @ObservedObject var model: AppModel
    var sample: () -> Void
    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 0) {
                Spacer(minLength: 4)
                TransferArt()
                Text("把常用书签放在一起").font(.system(size: 23, weight: .semibold))
                    .padding(.top, 7).padding(.bottom, 10)
                Text("拖入浏览器导出的 HTML 文件，或选择来源开始整理。")
                    .font(.system(size: 13.5)).foregroundStyle(Color.quiet).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button { model.inbound(.book) } label: { Label("导入书签", systemImage: "tray.and.arrow.down") }
                        .buttonStyle(.primary).disabled(model.demo)
                    Button("体验示例", action: sample).buttonStyle(.secondaryAction).disabled(model.demo)
                }.padding(.top, 22)
                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                LinearGradient(colors: [Color.iris.opacity(0.042), Color.surface], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: 19))
            .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Color.iris.opacity(0.12)))
            HStack(spacing: 15) {
                action(icon: "key.fill", color: .ocean, title: "导入已有密码", subtitle: "在本机加密保管，按网站和账号整理。") {
                    if !model.demo { model.go(.vault) }
                }.disabled(model.demo)
                action(icon: "externaldrive.badge.checkmark", color: .iris, title: "写回浏览器前先备份", subtitle: "书签和密码一起加密保存，可按次找回。") {
                    model.go(.history)
                }
            }
            HStack(spacing: 7) {
                Image(systemName: "lock").foregroundStyle(Color.muted)
                Text("文件导入无需安装扩展。双栖不会主动读取浏览器密码库。").note()
                Spacer()
                Button("查看使用指南") { model.panel = .guide }.buttonStyle(.lightAction)
            }.padding(.horizontal, 2)
        }.padding(.horizontal, 28).padding(.bottom, 20)
    }
    func action(icon: String, color: Color, title: String, subtitle: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 12) {
                Glyph(name: icon, tint: color, size: 38)
                VStack(alignment: .leading, spacing: 7) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(subtitle).note()
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").foregroundStyle(Color.muted)
            }.frame(maxWidth: .infinity, minHeight: 54, alignment: .leading).card(padding: 17).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct TransferArt: View {
    var body: some View {
        ZStack {
            Ellipse().fill(Color.iris.opacity(0.048)).frame(width: 325, height: 109)
            Circle().fill(Color.iris.opacity(0.06)).frame(width: 147)
            Circle().stroke(Color.iris.opacity(0.12), lineWidth: 1).frame(width: 171)
            Path { p in
                p.move(to: .init(x: 61, y: 80)); p.addLine(to: .init(x: 319, y: 80))
            }.stroke(Color.iris.opacity(0.45), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [3, 7]))
            ForEach([-1.0, 1.0], id: \.self) { direction in
                Circle().fill(Color.iris.opacity(0.75)).frame(width: 5).offset(x: 83 * direction)
                Circle().fill(Color.ocean.opacity(0.4)).frame(width: 6).offset(x: 146 * direction, y: 47 * direction)
                Circle().fill(Color.iris.opacity(0.3)).frame(width: 4).offset(x: -98 * direction, y: 60 * direction)
            }
            BrowserIcon(browser: .chrome, size: 57).padding(6).background(Color.surface, in: Circle())
                .shadow(color: .black.opacity(0.08), radius: 8, y: 4).offset(x: -131)
            AppLogo(size: 105).shadow(color: Color.iris.opacity(0.15), radius: 13, y: 6)
            BrowserIcon(browser: .zen, size: 57).padding(6).background(Color.surface, in: Circle())
                .shadow(color: .black.opacity(0.08), radius: 8, y: 4).offset(x: 131)
        }.frame(width: 380, height: 160)
    }
}

struct BookEditor: View {
    @ObservedObject var model: AppModel
    var old: Mark?
    var folder: Bool
    @State var parent: String
    @State private var name = ""
    @State private var url = ""
    @State private var problem: String?
    @Environment(\.dismiss) var dismiss
    var body: some View {
        let excluded = old.map { model.index.includingChildren([$0.id]) } ?? []
        VStack(alignment: .leading, spacing: 19) {
            SheetHeader(icon: folder ? "folder.fill" : "bookmark.fill",
                        title: (old == nil ? "新建" : "编辑") + (folder ? "文件夹" : "书签"))
            VStack(alignment: .leading, spacing: 7) {
                Text("名称").captionLabel()
                TextField(folder ? "文件夹名称" : "书签标题", text: $name).field()
            }
            if !folder {
                VStack(alignment: .leading, spacing: 7) {
                    Text("网址").captionLabel()
                    TextField("https://…", text: $url).field()
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("存放位置").captionLabel()
                Picker("位置", selection: $parent) {
                    Text("书签栏").tag("@bar")
                    Text("其他书签").tag("@other")
                    ForEach(model.index.folders.filter { !excluded.contains($0.id) }) { node in
                        Text(model.index.path(node.id)).tag(node.id)
                    }
                }.labelsHidden().controlSize(.large).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem { Hint(text: problem, color: .rust) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard model.writable else { return }
                    do {
                        try model.change(.change, (old == nil ? "已新增" : "已编辑") + (folder ? "文件夹" : "书签")) {
                            try $0.save(id: old?.id, parent: parent, title: name, url: folder ? nil : url)
                        }
                        model.go(.books, folder: model.selectedFolder == nil ? nil : parent)
                        model.notice("已保存到资料库。")
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(.primary).keyboardShortcut(.defaultAction).disabled(!model.writable || name.isEmpty || (!folder && url.isEmpty))
            }
        }.padding(26).frame(width: 480).onAppear { name = old?.title ?? ""; url = old?.url ?? "" }
    }
}
