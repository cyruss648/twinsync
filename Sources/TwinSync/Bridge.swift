import Foundation
import Darwin
import SyncCore

struct FromExtension: Decodable {
    let type: String
    var side: Side?
    var instance: String?
    var roots: [RootRef]?
    var request: String?
    var snapshot: Snapshot?
    var ids: [String: String]?
    var origin: String?
    var message: String?
    var ok: Bool?
    var extensionVersion: String?
    var managed: Bool?
    var installation: BrowserBuild.Installation?
}

private struct ToExtension: Encodable {
    let type: String
    var request: String?
    var paired: Bool?
    var message: String?
    var bar: String?
    var other: String?
    var operations: [BookmarkOperation]?
    var origin: String?
    var username: String?
    var password: String?
    var fromVersion: String?
    var targetVersion: String?
}

private final class Channel {
    let fd: Int32
    private let output = DispatchQueue(label: "app.twinsync.local.out")
    private let lock = NSLock()
    private var finished = false
    init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }
    func send(_ data: Data) {
        output.async { [self] in
            do { try Frame.write(data, to: fd) }
            catch { stop() }
        }
    }
    func stop() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            shutdown(fd, SHUT_RDWR)
        }
    }
}

@MainActor
final class BrowserSession: BookClient, Identifiable {
    nonisolated let id = UUID()
    let side: Side
    let instance: String
    let roots: [RootRef]
    let build: BrowserBuild
    private let channel: Channel
    private var pending = [String: CheckedContinuation<FromExtension, Error>]()
    private(set) var paired = false
    private(set) var closed = false
    var onMessage: ((BrowserSession, FromExtension) -> Void)?
    var onClose: ((BrowserSession) -> Void)?

    fileprivate init(_ channel: Channel, side: Side, instance: String, roots: [RootRef], build: BrowserBuild) {
        self.channel = channel
        self.side = side
        self.instance = instance
        self.roots = roots
        self.build = build
    }

    func status(paired: Bool, message: String) {
        self.paired = paired
        try? send(ToExtension(type: "status", paired: paired, message: message))
    }
    func result(_ request: String, _ message: String) {
        try? send(ToExtension(type: "result", request: request, message: message))
    }
    var canReload: Bool { paired && !closed && pending.isEmpty && build.managed }
    func reload(_ request: BrowserReload.Request) throws {
        guard canReload, request.session == id, request.instance == instance,
              request.from == build.version else { throw Problem("扩展连接已变化，请重新检查。") }
        try send(ToExtension(type: "reloadExtension", request: request.id,
                             fromVersion: request.from, targetVersion: request.target))
    }
    func fill(_ request: String, item: VaultItem, password: String) throws {
        guard paired, !closed else { throw Problem("等待期间连接已失效。") }
        try send(ToExtension(type: "credential", request: request, origin: item.origin,
                             username: item.username, password: password))
    }
    func read(_ link: BrowserLink) async throws -> Snapshot {
        let request = ToExtension(type: "read", request: UUID().uuidString, bar: link.bar?.id,
                                  other: link.other?.id)
        let reply = try await call(request, link: link)
        guard reply.type == "snapshot", let value = reply.snapshot else { throw Problem("书签响应不完整。") }
        return value
    }
    func apply(_ batch: [BookmarkOperation], link: BrowserLink) async throws -> [String: String] {
        let request = ToExtension(type: "apply", request: UUID().uuidString, bar: link.bar?.id,
                                  other: link.other?.id, operations: batch)
        let reply = try await call(request, link: link)
        guard reply.type == "applied", let ids = reply.ids else { throw Problem("缺少浏览器写入回执。") }
        return ids
    }
    private func call(_ message: ToExtension, link: BrowserLink) async throws -> FromExtension {
        guard !closed, paired, link.accepts(instance: instance, roots: roots),
              let key = message.request else { throw Problem("\(side.title) 的配对已失效。") }
        return try await withCheckedThrowingContinuation { continuation in
            pending[key] = continuation
            do { try send(message) }
            catch {
                pending.removeValue(forKey: key)?.resume(throwing: error)
                return
            }
            let delay = message.type == "apply" ? 120.0 : 30.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let old = self.pending.removeValue(forKey: key) else { return }
                old.resume(throwing: Problem("\(self.side.title) 响应超时，请重新连接后核对。"))
                self.close()
            }
        }
    }
    private func send(_ message: ToExtension) throws {
        guard !closed else { throw Problem("浏览器已断开。") }
        let data = try JSONEncoder().encode(message)
        guard data.count <= Frame.maxOutbound else { throw Problem("浏览器消息过长。") }
        channel.send(data)
    }
    fileprivate func receive(_ message: FromExtension) {
        guard !closed else { return }
        if message.type != "reloadResult", let key = message.request, let continuation = pending.removeValue(forKey: key) {
            if message.type == "error" {
                let detail = String((message.message ?? "请重新预览。").prefix(180))
                continuation.resume(throwing: Problem("\(side.title) · \(detail)"))
            } else { continuation.resume(returning: message) }
            return
        }
        guard paired else { return }
        onMessage?(self, message)
    }
    func close() {
        guard !closed else { return }
        closed = true
        paired = false
        channel.stop()
        let waiting = Array(pending.values)
        pending.removeAll()
        for entry in waiting { entry.resume(throwing: Problem("\(side.title) 已断开，待重连后核对。")) }
        onClose?(self)
        onClose = nil
        onMessage = nil
    }
}

final class BridgeServer {
    private let descriptor: Int32
    private let path: String
    private let worker = DispatchQueue(label: "app.twinsync.local.accept")
    init(directory: URL, bridge: URL, receive: @escaping @MainActor (BrowserSession) -> Void) throws {
        signal(SIGPIPE, SIG_IGN)
        let path = Identity.socket(at: directory)
        // The exclusive LibraryStore lock must be held before removing a stale socket.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else {
                throw Problem("本机通信文件已被占用。未修改现有文件。")
            }
        }
        let fd = try LocalSocket.listen(at: path)
        self.path = path
        self.descriptor = fd
        worker.async {
            while true {
                let accepted = accept(fd, nil, nil)
                if accepted < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = fcntl(accepted, F_SETFD, FD_CLOEXEC)
                let channel = Channel(accepted)
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.process(channel, bridge: bridge, receive: receive)
                }
            }
        }
    }
    deinit {
        shutdown(descriptor, SHUT_RDWR)
        Darwin.close(descriptor)
        unlink(path)
    }
    private static func process(_ channel: Channel, bridge: URL, receive: @escaping @MainActor (BrowserSession) -> Void) {
        let fd = channel.fd
        guard Identity.trustedPeer(fd, executable: bridge) else { return }
        var timeout = timeval(tv_sec: 12, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        guard let bytes = try? Frame.read(fd, limit: 12),
              let side = Side(rawValue: String(decoding: bytes, as: UTF8.self)),
              let data = try? Frame.read(fd, limit: 65536),
              let hello = try? JSONDecoder().decode(FromExtension.self, from: data),
              hello.type == "hello", hello.side == side, let instance = hello.instance,
              UUID(uuidString: instance) != nil, let roots = hello.roots, roots.count <= 40,
              Set(roots.map(\.id)).count == roots.count else { return }
        timeout.tv_sec = 0
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        let session = DispatchQueue.main.sync {
            let build = BrowserBuild(version: hello.extensionVersion, managed: hello.managed,
                                     side: side, installation: hello.installation)
            let session = BrowserSession(channel, side: side, instance: instance, roots: roots, build: build)
            receive(session)
            return session
        }
        do {
            while true {
                let data = try Frame.read(fd)
                let packet = try JSONDecoder().decode(FromExtension.self, from: data)
                DispatchQueue.main.sync { session.receive(packet) }
            }
        } catch {
            DispatchQueue.main.async { session.close() }
        }
    }
}
