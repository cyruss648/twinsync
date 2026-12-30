import AppKit
import Sparkle
import SyncCore

/// This mode only opens the built-in synthetic library. It cannot pair, unlock,
/// register a host, check for updates, or open a production storage directory.
@MainActor
enum LaunchCheck {
    static let requested = CommandLine.arguments.contains("--verify-launch")

    static func finish(_ model: AppModel) {
        guard requested, model.demo else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let framework = Bundle(for: SPUUpdater.self)
            let info = Bundle.main.infoDictionary ?? [:]
            guard model.fatal == nil, model.store == nil, model.server == nil, model.index.links > 0,
                  let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.contentView != nil }),
                  window.contentView!.frame.width > 0,
                  framework.bundleURL.resolvingSymlinksInPath().path.hasPrefix(
                    Bundle.main.bundleURL.resolvingSymlinksInPath().path + "/Contents/Frameworks/Sparkle.framework"),
                  let version = info["CFBundleShortVersionString"] as? String,
                  let build = info["CFBundleVersion"] as? String else {
                fputs("Could not verify the initial window, sample data and embedded update framework.\n", stderr)
                exit(2)
            }
            window.contentView?.layoutSubtreeIfNeeded()
            window.orderOut(nil)
            print("TWINSYNC_LAUNCH_OK \(version) \(build)")
            fflush(stdout)
            NSApp.terminate(nil)
        }
    }
}
