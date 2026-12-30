import AppKit
import SwiftUI
import Security
import Sparkle
import SyncCore

/// This mode only opens the built-in synthetic library. It cannot pair, unlock,
/// register a host, check for updates, or open a production storage directory.
@MainActor
enum LaunchCheck {
    static let requested: Bool = {
        guard testHost || CommandLine.arguments.contains("--verify-launch") else { return false }
        stage("entry")
        var attributes = SessionAttributeBits()
        if SessionGetInfo(callerSecuritySession, nil, &attributes) == errSecSuccess {
            stage(attributes.contains(.sessionHasGraphicAccess) ? "graphics-available" : "graphics-unavailable")
        } else {
            stage("graphics-unknown")
        }
        return true
    }()

    static func stage(_ value: String) {
        print("TWINSYNC_LAUNCH_STAGE \(value)")
        fflush(stdout)
    }

    private static func fail(_ reason: String) -> Never {
        stage(reason)
        exit(2)
    }

    private static var hostedWindow: NSWindow?
    private static var appeared = false
    private static let testHost = CommandLine.arguments.contains("--verify-hosted-window")

    static func didLaunch() {
        stage("did-finish")
        // SwiftUI may not present its first Window in an inactive desktop session.
        // Let it do so normally first. A direct test can also exercise the host path.
        DispatchQueue.main.asyncAfter(deadline: .now() + (testHost ? 0 : 1.0)) {
            guard !appeared else { return }
            if !testHost, let window = NSApp.windows.first(where: { $0.title.contains("TwinSync") }) {
                stage("present-scene")
                window.orderFrontRegardless()
                window.contentView?.layoutSubtreeIfNeeded()
                window.contentView?.displayIfNeeded()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    if !appeared { presentWorkspace() }
                }
            } else {
                presentWorkspace()
            }
        }
    }

    private static func presentWorkspace() {
        guard requested, !appeared, hostedWindow == nil else { return }
        stage("host-workspace")
        let model = AppModel(demo: true)
        let frame = NSRect(x: 0, y: 0, width: 1120, height: 754)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .closable],
                              backing: .buffered, defer: false)
        hostedWindow = window
        window.title = "双栖 · TwinSync"
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MainWindow(model: model)
            .frame(minWidth: 970, minHeight: 670)
            .onAppear { [weak window] in
                guard let window else { return }
                finish(model, hosted: window)
            })
        host.frame = frame
        window.contentView = host
        window.center()
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        stage("host-presented")
    }

    static func finish(_ model: AppModel, hosted: NSWindow? = nil) {
        guard requested, !appeared else { return }
        if let hosted {
            guard hosted === hostedWindow else { fail("invalid-window") }
        } else if testHost || hostedWindow != nil {
            return
        }
        appeared = true
        stage("appeared")
        guard model.demo else { fail("invalid-model") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            stage("validating")
            guard model.fatal == nil, model.store == nil, model.server == nil, model.index.links > 0 else {
                fail("invalid-model")
            }
            guard let window = hosted ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.title.contains("TwinSync") }),
                  window.canBecomeMain, let content = window.contentView else { fail("invalid-window") }
            let framework = Bundle(for: SPUUpdater.self)
            guard framework.bundleURL.resolvingSymlinksInPath().path.hasPrefix(
                Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/Contents/Frameworks/Sparkle.framework")
            else { fail("missing-framework") }
            guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                  let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
            else { fail("missing-version") }
            stage("layout")
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            guard window.isVisible, content.frame.width > 0, content.frame.height > 0 else { fail("invalid-window") }
            stage("ready")
            print("TWINSYNC_LAUNCH_OK \(version) \(build)")
            fflush(stdout)
            // This isolated process owns no persistent state or pending work.
            // Don't ask AppKit to negotiate an interactive quit with the desktop.
            exit(EXIT_SUCCESS)
        }
    }
}
