import Foundation
import Darwin
import Security

public struct Problem: LocalizedError, CustomStringConvertible, Equatable {
    public let description: String
    public var errorDescription: String? { description }
    public init(_ description: String) { self.description = description }
}

public enum Identity {
    public static let name = "app.twinsync.local"
    public static let chromeID = "cdepbemdkgnfbhidehjjnniallokpgdi"
    public static let zenID = "twinsync@local.invalid"
    public static let chromeOrigin = "chrome-extension://\(chromeID)/"
    public static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    public static let directory = support.appendingPathComponent("TwinSync", isDirectory: true)
    public static func socket(at directory: URL = directory) -> String {
        directory.appendingPathComponent("bridge.sock").path
    }
    public static func registration(_ side: Side, support: URL = support) -> URL {
        support.appendingPathComponent(side == .chrome ? "Google/Chrome" : "Mozilla")
            .appendingPathComponent("NativeMessagingHosts")
            .appendingPathComponent("\(name).json")
    }
    public static func side(arguments: [String]) -> Side? {
        let args = arguments.dropFirst()
        if args.first == chromeOrigin { return .chrome }
        if args.count >= 2, args.dropFirst().first == zenID,
           args.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) == name + ".json" { return .zen }
        return nil
    }
    // Only a signed browser (or its native-messaging launcher) may start the relay.
    public static func isBrowser(_ side: Side, pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        let filter: String
        switch side {
        case .chrome:
            filter = #"anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV" and identifier "com.google.Chrome""#
        case .zen:
            filter = #"anchor apple generic and certificate leaf[subject.OU] = "9V5K9TP787" and (identifier "app.zen-browser.zen" or identifier "nmhproxy")"#
        }
        var code: SecCode?
        var requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString(filter as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
    // In addition to the per-user directory, pin each endpoint to the signed executable
    // inside this copy of the application. The kernel supplies the peer audit token.
    public static func trustedPeer(_ fd: Int32, executable: URL) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token) else { return false }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        let attrs = [kSecGuestAttributeAudit as String: data] as CFDictionary
        var guest: SecCode?
        var file: SecStaticCode?
        var disk: SecStaticCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guest) == errSecSuccess, let guest,
              SecCodeCheckValidity(guest, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, [], &file) == errSecSuccess, let file,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &disk) == errSecSuccess, let disk,
              let a = signingInfo(file), let b = signingInfo(disk) else { return false }
        return a.path == b.path && a.hash == b.hash
    }
    private static func signingInfo(_ file: SecStaticCode) -> (path: String, hash: Data)? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(file, [], &info) == errSecSuccess,
              let map = info as? [String: Any],
              let url = map[kSecCodeInfoMainExecutable as String] as? URL,
              let hash = map[kSecCodeInfoUnique as String] as? Data else { return nil }
        return (url.resolvingSymlinksInPath().path, hash)
    }
}

// Native Messaging uses a four-byte length in host byte order and a UTF-8 JSON body.
public enum Frame {
    public static let maxInbound = 32 * 1024 * 1024
    public static let maxOutbound = 1024 * 1024 - 1
    public static func read(_ fd: Int32, limit: Int = maxInbound) throws -> Data {
        var length = UInt32(0)
        try withUnsafeMutableBytes(of: &length) { try readAll(fd, $0) }
        guard length > 0, length <= limit else { throw Problem("浏览器消息过大或格式无效。") }
        var data = Data(count: Int(length))
        try data.withUnsafeMutableBytes { try readAll(fd, $0) }
        return data
    }
    public static func write(_ data: Data, to fd: Int32, limit: Int = maxOutbound) throws {
        guard !data.isEmpty, data.count <= limit else { throw Problem("无法发送过大的浏览器消息。") }
        var length = UInt32(data.count)
        try withUnsafeBytes(of: &length) { try writeAll(fd, $0) }
        try data.withUnsafeBytes { try writeAll(fd, $0) }
    }
    private static func readAll(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer) throws {
        var offset = 0
        while offset < buffer.count {
            let n = Darwin.read(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Problem("连接已断开。") }
            offset += n
        }
    }
    private static func writeAll(_ fd: Int32, _ buffer: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < buffer.count {
            let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Problem("无法发送到浏览器。") }
            offset += n
        }
    }
}

public enum LocalSocket {
    public static func connect(to path: String) throws -> Int32 {
        try open(path: path, listening: false)
    }
    public static func listen(at path: String) throws -> Int32 {
        try open(path: path, listening: true)
    }
    private static func open(path: String, listening: Bool) throws -> Int32 {
        var address = sockaddr_un()
        let length = MemoryLayout<sockaddr_un>.size
        guard !path.utf8.contains(0), path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Problem("本地连接路径过长，无法建立通信。")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem("无法创建本机连接。") }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                listening ? Darwin.bind(fd, $0, socklen_t(length)) : Darwin.connect(fd, $0, socklen_t(length))
            }
        }
        guard result == 0, !listening || (chmod(path, 0o600) == 0 && Darwin.listen(fd, 12) == 0) else {
            close(fd)
            throw Problem("请保持双栖运行，检查本机连接后重试。")
        }
        return fd
    }
}
