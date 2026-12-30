import Foundation
import CryptoKit

/// File format v1: UInt32BE header length, sealed header, sealed original bytes.
/// The header authenticates the payload ciphertext digest and exact split position.
/// Listing history therefore verifies intact archives without opening any CSV payload.
struct BrowserBackupArchive {
    private struct Header: Codable {
        let metadata: BrowserBackup
        let htmlLength: Int
        let csvLength: Int
        let digest: Data
    }

    private let header: Header
    private let ciphertext: Data
    var metadata: BrowserBackup { header.metadata }
    private static let headerLimit = 16 * 1024
    private static let overhead = 12 + 16 // AES.GCM default nonce and tag
    static let sizeLimit = 4 + headerLimit + BookmarkHTML.maxBytes + Vault.maxCSVBytes + overhead
    private static let invalid = Problem("备份损坏、被替换或无法用本机密钥解锁，已停止操作。")

    private static func context(_ id: UUID, _ field: String) -> Data {
        Data("app.twinsync.local.backups.v1/\(id.uuidString)/\(field)".utf8)
    }

    static func seal(_ contents: BrowserBackupContents, key: SymmetricKey) throws -> Data {
        do {
            let id = contents.metadata.id
            var payload = contents.bookmarks ?? Data()
            if let csv = contents.passwords { payload.append(csv) }
            guard let body = try AES.GCM.seal(payload, using: key, authenticating: context(id, "data")).combined else {
                throw invalid
            }
            let header = Header(metadata: contents.metadata, htmlLength: contents.bookmarks?.count ?? 0,
                                csvLength: contents.passwords?.count ?? 0, digest: Data(SHA256.hash(data: body)))
            guard let encoded = try AES.GCM.seal(JSONEncoder().encode(header), using: key,
                                                 authenticating: context(id, "header")).combined,
                  encoded.count <= headerLimit else { throw invalid }
            var length = UInt32(encoded.count).bigEndian
            var data = withUnsafeBytes(of: &length) { Data($0) }
            data.reserveCapacity(4 + encoded.count + body.count)
            data.append(encoded)
            data.append(body)
            return data
        } catch { throw Problem("无法加密本机备份，已停止回写。") }
    }

    init(_ data: Data, id: UUID, key: SymmetricKey) throws {
        do {
            guard data.count >= 4, data.count <= Self.sizeLimit else { throw Self.invalid }
            let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            guard (Self.overhead...Self.headerLimit).contains(length), data.count >= 4 + length + Self.overhead
            else { throw Self.invalid }
            let headerBox = try AES.GCM.SealedBox(combined: data.dropFirst(4).prefix(length))
            let bytes = try AES.GCM.open(headerBox, using: key, authenticating: Self.context(id, "header"))
            let record = try JSONDecoder().decode(Header.self, from: bytes)
            let body = data.dropFirst(4 + length)
            guard record.metadata.id == id,
                  (0...BookmarkHTML.maxBytes).contains(record.htmlLength),
                  (0...Vault.maxCSVBytes).contains(record.csvLength),
                  record.metadata.bookmarksEmpty == (record.htmlLength == 0),
                  record.metadata.passwordsEmpty == (record.csvLength == 0),
                  body.count == record.htmlLength + record.csvLength + Self.overhead,
                  record.digest == Data(SHA256.hash(data: body)) else { throw Self.invalid }
            self.header = record
            self.ciphertext = body
        } catch { throw Self.invalid }
    }

    func open(key: SymmetricKey) throws -> BrowserBackupContents {
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            let data = try AES.GCM.open(box, using: key, authenticating: Self.context(metadata.id, "data"))
            guard data.count == header.htmlLength + header.csvLength else { throw Self.invalid }
            return BrowserBackupContents(metadata: metadata,
                                         bookmarks: metadata.bookmarksEmpty ? nil : Data(data.prefix(header.htmlLength)),
                                         passwords: metadata.passwordsEmpty ? nil : Data(data.suffix(header.csvLength)))
        } catch { throw Self.invalid }
    }
}
