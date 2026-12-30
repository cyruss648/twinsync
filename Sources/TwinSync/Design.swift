import SwiftUI
import AppKit
import SyncCore

extension Color {
    static func ink(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        }))
    }
    static let iris = ink(0x504CDA, 0xAAA7FF)
    static let ocean = ink(0x097C74, 0x66DECA)
    static let ember = ink(0xAE5613, 0xF5BB72)
    static let rust = ink(0xBC4248, 0xFF9295)
    static let strong = ink(0x22263B, 0xF3F4FB)
    static let quiet = ink(0x676F83, 0xB2B6C5)
    static let muted = ink(0x7A8194, 0xA7A9BA)
    static let line = ink(0xE2E4EC, 0x3C3D49)
    static let canvas = ink(0xFCFCFE, 0x1C1D24)
    static let surface = ink(0xFFFFFF, 0x252730)
    static let rail = ink(0xF1F2F8, 0x22232C)
    static let soft = ink(0xF4F5FB, 0x30313D)
    static let selected = ink(0xE3E4FC, 0x383953)
}

struct ActionStyle: ButtonStyle {
    enum Look { case primary, secondary, plain, destructive }
    let look: Look
    let compact: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let solid = look == .primary || look == .destructive
        let base = look == .primary ? Color(red: 0.32, green: 0.30, blue: 0.84)
            : look == .destructive ? Color(red: 0.77, green: 0.24, blue: 0.27)
            : look == .plain ? Color.clear : Color.surface
        return configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(solid ? Color.white : look == .plain ? Color.iris : Color.strong)
            .padding(.horizontal, compact ? 10 : 14)
            .frame(height: compact ? 28 : 34)
            .background(base)
            .background(look == .plain && hovering ? Color.iris.opacity(0.08) : .clear)
            .overlay(configuration.isPressed ? Color.black.opacity(0.13) : hovering && solid ? Color.white.opacity(0.08) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: compact ? 7 : 9))
            .overlay(RoundedRectangle(cornerRadius: compact ? 7 : 9)
                .strokeBorder(look == .secondary ? (hovering ? Color.iris.opacity(0.65) : Color.line) : .clear, lineWidth: 1))
            .shadow(color: solid ? Color.iris.opacity(0.13) : .clear, radius: 3, y: 1)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .opacity(isEnabled ? 1 : 0.42)
    }
}

extension ButtonStyle where Self == ActionStyle {
    static var primary: ActionStyle { .init(look: .primary, compact: false) }
    static var secondaryAction: ActionStyle { .init(look: .secondary, compact: false) }
    static var smallAction: ActionStyle { .init(look: .secondary, compact: true) }
    static var lightAction: ActionStyle { .init(look: .plain, compact: true) }
    static var destructiveAction: ActionStyle { .init(look: .destructive, compact: false) }
}

struct IconButton: View {
    var title: String
    var symbol: String
    var color: Color = .quiet
    var run: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering ? color : color.opacity(0.8))
                .frame(width: 27, height: 27)
                .background(hovering ? color.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(title).accessibilityLabel(title).onHover { hovering = $0 }
    }
}

struct Glyph: View {
    var name: String
    var tint: Color = .iris
    var size: CGFloat = 34
    var body: some View {
        Image(systemName: name).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(tint)
            .frame(width: size, height: size).background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: size * 0.29))
    }
}
struct Tag: View {
    var text: String
    var color: Color = .quiet
    var body: some View {
        Text(text).lineLimit(1).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 8).frame(height: 21).background(color.opacity(0.095), in: Capsule())
    }
}
struct Hint: View {
    var text: String
    var icon = "info.circle"
    var color: Color = .iris
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).font(.system(size: 14, weight: .medium)).foregroundStyle(color).padding(.top, 1)
            Text(text).font(.system(size: 12.5)).foregroundStyle(Color.strong).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(12).background(color.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct BrowserIcon: View {
    var browser: VaultBrowser
    var size: CGFloat = 24
    private static let icons: [VaultBrowser: NSImage] = {
        var loaded: [VaultBrowser: NSImage] = [:]
        for item in VaultBrowser.choices {
            if let url = item.app { loaded[item] = NSWorkspace.shared.icon(forFile: url.path) }
        }
        return loaded
    }()
    var body: some View {
        if let image = Self.icons[browser] {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .frame(width: size, height: size).accessibilityLabel(browser.title)
        } else {
            Text(String(browser.title.first ?? "?")).font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(browser.isFirefox ? Color.ember : .iris).frame(width: size * 0.86, height: size * 0.86)
                .background(Color.soft, in: Circle()).frame(width: size, height: size)
        }
    }
}

struct BrowserChoice: View {
    @Binding var selection: VaultBrowser
    var body: some View {
        HStack(spacing: 8) {
            ForEach(VaultBrowser.choices) { browser in
                let active = selection == browser
                Button {
                    selection = browser
                } label: {
                    VStack(spacing: 5) {
                        BrowserIcon(browser: browser, size: 29)
                        Text(browser.title).font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? Color.iris : .strong)
                    }
                    .frame(maxWidth: .infinity).frame(height: 70)
                    .background(active ? Color.iris.opacity(0.075) : Color.surface, in: RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(active ? Color.iris : .line, lineWidth: active ? 1.5 : 1))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}

struct AppLogo: View {
    var size: CGFloat = 40
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage ?? NSImage(size: NSSize(width: 1, height: 1)))
            .resizable().interpolation(.high).frame(width: size, height: size)
    }
}

struct DividerLine: View {
    var body: some View { Rectangle().fill(Color.line).frame(height: 1) }
}
extension View {
    func card(padding: CGFloat = 18) -> some View {
        self.padding(padding).background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.line, lineWidth: 1))
    }
    func field() -> some View {
        self.textFieldStyle(.plain).font(.system(size: 14)).padding(.horizontal, 11).frame(height: 37)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.line))
    }
    func note() -> some View {
        self.font(.system(size: 12.5)).foregroundStyle(Color.quiet).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }
    func captionLabel() -> some View {
        self.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.strong)
    }
}
struct SheetHeader: View {
    var icon: String
    var title: String
    var subtitle: String = ""
    var tint: Color = .iris
    var body: some View {
        HStack(spacing: 13) {
            Glyph(name: icon, tint: tint, size: 43)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 19, weight: .semibold)).foregroundStyle(Color.strong)
                if !subtitle.isEmpty { Text(subtitle).note() }
            }
            Spacer(minLength: 0)
        }
    }
}
struct SectionTitle: View {
    let text: String
    var body: some View { Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.strong) }
    init(_ title: String) { text = title }
}
struct EmptyNote: View {
    var icon: String
    var title: String
    var message: String
    var body: some View {
        VStack(spacing: 12) {
            Glyph(name: icon, tint: .iris, size: 56)
            Text(title).font(.system(size: 18, weight: .semibold)).foregroundStyle(Color.strong)
            Text(message).note().multilineTextAlignment(.center).frame(maxWidth: 420)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(34)
    }
}
extension Date {
    var shortLabel: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日  HH:mm"
        if !Calendar.current.isDate(self, equalTo: Date(), toGranularity: .year) { formatter.dateFormat = "yyyy 年 M 月 d 日  HH:mm" }
        return formatter.string(from: self)
    }
}
