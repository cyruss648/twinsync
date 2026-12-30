import Foundation
import Darwin
import SyncCore

// No credentials, files or database access. Forward framed messages only for the
// registered extension to the verified GUI in this installation.
signal(SIGPIPE, SIG_IGN)
let parent = getppid()
guard let side = Identity.side(arguments: CommandLine.arguments),
      Identity.isBrowser(side, pid: parent), getppid() == parent else { exit(64) }
do {
    let client = try LocalSocket.connect(to: Identity.socket())
    let gui = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        .deletingLastPathComponent().appendingPathComponent("TwinSync")
    guard Identity.trustedPeer(client, executable: gui) else { exit(77) }
    try Frame.write(Data(side.rawValue.utf8), to: client)
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            while true {
                try Frame.write(Frame.read(STDIN_FILENO), to: client, limit: Frame.maxInbound)
            }
        } catch { exit(0) }
    }
    while true {
        try Frame.write(Frame.read(client, limit: Frame.maxOutbound), to: STDOUT_FILENO)
    }
} catch {
    exit(1)
}
