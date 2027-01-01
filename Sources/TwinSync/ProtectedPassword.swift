import AppKit
import SwiftUI
import SyncCore

/// The surrounding control labels describe reveal/hide. Never put the
/// credential in the accessibility label, a text field, or a pasteboard.
struct ProtectedPasswordText: View {
    let secret: String

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Text(verbatim: secret)
                .font(.system(.body, design: .monospaced))
                .fixedSize()
                .textSelection(.disabled)
                .accessibilityHidden(true)
        }
        .privacySensitive()
        .accessibilityHidden(true)
    }
}

/// A secret can be presented only for the same sheet, unlock and revision.
/// Expiration is monotonic, even if the wall clock changes.
struct PasswordPresentation {
    private(set) var request: UUID?
    private(set) var deadline: ContinuousClock.Instant?
    private var plaintext: String?
    static let lifetime: Duration = .seconds(15)

    mutating func start() -> UUID {
        hide()
        let token = UUID()
        request = token
        return token
    }

    mutating func present(_ value: String, ticket: UUID, authorized: Bool,
                          now: ContinuousClock.Instant = .now) {
        guard request == ticket, deadline == nil else { return }
        guard authorized, !value.isEmpty else { hide(); return }
        plaintext = value
        deadline = now.advanced(by: Self.lifetime)
    }

    func visible(at now: ContinuousClock.Instant = .now) -> String? {
        guard let deadline, now < deadline else { return nil }
        return plaintext
    }

    mutating func hide(ticket: UUID? = nil) {
        guard ticket == nil || request == ticket else { return }
        plaintext = nil
        deadline = nil
        request = nil
    }
}

/// Each disclosure has a separate lifetime, even when verification is reused.
/// Neither the report nor the published UI state contains the value.
@MainActor
final class PasswordPeek<Key: Equatable>: ObservableObject {
    typealias Context = Key
    enum Failure: Equatable { case authorization, invalidated }
    private enum Phase { case authorizing, reading, visible }
    private struct Request {
        let id: UUID
        let context: Context
        var phase = Phase.authorizing
    }
    @Published private var request: Request?
    private var display = PasswordPresentation()
    private var expiration: Task<Void, Never>?

    var pending: Bool { request != nil && request?.phase != .visible }
    var focus: Key? { request?.context }
    func password(for context: Context) -> String? {
        guard request?.phase == .visible, request?.context == context else { return nil }
        return display.visible()
    }

    func hide() {
        expiration?.cancel()
        expiration = nil
        display.hide()
        if request != nil { request = nil }
    }

    func expire(at now: ContinuousClock.Instant = .now) {
        if let deadline = display.deadline, now >= deadline { hide() }
    }

    func lostFocus() {
        // LocalAuthentication may temporarily own focus. No password is
        // available yet and the same window must be key again before reading.
        if request?.phase != .authorizing { hide() }
    }

    func show(_ context: Context, current: () -> Bool, authorize: () async throws -> Void,
              read: () async throws -> String) async -> Failure? {
        guard !pending else { return nil }
        hide()
        guard !Task.isCancelled, current() else { return nil }
        let attempt = Request(id: display.start(), context: context)
        request = attempt
        defer {
            if request?.id == attempt.id, request?.phase != .visible { hide() }
        }
        do { try await authorize() }
        catch { return request?.id == attempt.id ? .authorization : nil }
        guard request?.id == attempt.id, !Task.isCancelled, current() else { return nil }
        request?.phase = .reading
        do {
            let value = try await read()
            guard request?.id == attempt.id, !Task.isCancelled, current() else { return nil }
            display.present(value, ticket: attempt.id, authorized: true)
            guard let deadline = display.deadline else { return .invalidated }
            request?.phase = .visible
            expiration = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if self?.request?.id == attempt.id { self?.expire() }
            }
            return nil
        } catch { return request?.id == attempt.id ? .invalidated : nil }
    }
}

struct SavedPasswordContext: Equatable {
    let accountID: String
    let epoch: UUID
    let inspection: UUID?
}

typealias SavedPasswordPeek = PasswordPeek<SavedPasswordContext>

struct SavedPasswordSheet: View {
    @ObservedObject var model: AppModel
    let item: VaultItem
    let request: UUID
    @StateObject private var peek = SavedPasswordPeek()
    private var canReveal: Bool {
        model.accountsReady && !model.demo && !model.busy && model.fill == nil
    }
    private var revealed: String? {
        guard model.unlocked else { return nil }
        return peek.password(for: SavedPasswordContext(accountID: item.id, epoch: model.lockEpoch,
                                                       inspection: request))
    }
    @State private var reading = false
    @State private var problem: String?
    @State private var started = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "eye", title: "查看密码", subtitle: "仅查看本机保存的这一个账号。", tint: .ocean)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: item.origin).font(.system(size: 14, weight: .medium)).lineLimit(3)
                Text(verbatim: item.label).foregroundStyle(Color.quiet).lineLimit(3)
            }
            HStack(spacing: 12) {
                Group {
                    if let password = revealed {
                        ProtectedPasswordText(secret: password)
                            .frame(height: password.contains(where: \.isNewline) ? 54 : 19)
                            .padding(12)
                    } else {
                        Text(verbatim: "••••••••••••").font(.system(.body, design: .monospaced))
                            .accessibilityLabel("密码已隐藏").padding(12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.line))
                if reading {
                    ProgressView().controlSize(.small)
                } else if revealed != nil {
                    Button("隐藏") { peek.hide() }.buttonStyle(.smallAction)
                } else {
                    Button(model.unlocked ? "显示密码" : "验证并显示") { Task { await reveal() } }
                        .buttonStyle(.smallAction).disabled(!canReveal)
                }
            }
            if let problem { Hint(text: problem, color: .rust) }
            else { Text("15 秒后自动隐藏。切换窗口或结束密码授权会立即隐藏。").note() }
            HStack {
                Spacer()
                Button("关闭") { peek.hide(); dismiss() }
                    .buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction).disabled(reading)
            }
        }
        .padding(25).frame(width: 505)
        .interactiveDismissDisabled(reading)
        .task {
            guard !started else { return }
            started = true
            await reveal()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            peek.lostFocus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            peek.lostFocus()
        }
        .onChange(of: model.lockEpoch) { _, _ in peek.hide() }
        .onDisappear { peek.hide() }
    }

    @MainActor private func reveal() async {
        guard !reading, canReveal else { return }
        reading = true
        defer { reading = false }
        let epoch = model.lockEpoch
        problem = nil
        // The sheet may still be attaching when the initiating table click is handled.
        for _ in 0..<20 {
            if NSApp.isActive, NSApp.keyWindow?.isSheet == true { break }
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
        }
        guard !Task.isCancelled, canReveal, epoch == model.lockEpoch, NSApp.isActive,
              let window = NSApp.keyWindow, window.isSheet else {
            problem = "请回到这个窗口后再次尝试显示密码。"
            return
        }
        do {
            try await model.revealSecret(item, epoch: epoch, inspection: request, window: window, using: peek)
        } catch {
            if epoch == model.lockEpoch { problem = error.localizedDescription }
        }
    }
}
