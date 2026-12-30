import AppKit
import Security
import Sparkle
import SyncCore

/// This mode only opens the built-in synthetic library. It cannot pair, unlock,
/// register a host, check for updates, or open a production storage directory.
@MainActor
enum LaunchCheck {
    static let requested: Bool = {
        guard CommandLine.arguments.contains("--verify-launch") else { return false }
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

    static func didLaunch() {
        stage("did-finish")
        // A command-line launch on a runner may have no foreground focus.
        // Present the actual workspace without requiring it to be the key window.
        DispatchQueue.main.async {
            for window in NSApp.windows where window.title.contains("TwinSync") && !window.isVisible {
                window.orderFront(nil)
            }
        }
    }

    static func finish(_ model: AppModel) {
        guard requested else { return }
        stage("appeared")
        guard model.demo else { fail("invalid-model") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            stage("validating")
            guard model.fatal == nil, model.store == nil, model.server == nil, model.index.links > 0 else {
                fail("invalid-model")
            }
            guard let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.title.contains("TwinSync") }),
                  let content = window.contentView else { fail("invalid-window") }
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
