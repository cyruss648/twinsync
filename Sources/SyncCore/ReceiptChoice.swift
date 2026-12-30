import Foundation

/// Only the most recent selection is usable. A failed replacement invalidates
/// the previous file, as well as a previous declaration that the data is empty.
public struct ReceiptChoice: Sendable {
    public private(set) var file: URL?
    public private(set) var identity: TransferIdentity?
    public private(set) var empty = false
    public private(set) var automatic = false
    public private(set) var requiresSelection = false
    public init() {}

    public mutating func invalidate() {
        self = Self()
        requiresSelection = true
    }

    public mutating func select(_ url: URL, extensions: Set<String>, detected: Bool = false) throws {
        invalidate()
        guard url.isFileURL, extensions.contains(url.pathExtension.lowercased()) else {
            throw Problem("请选择与此处类型相符的本机文件。")
        }
        identity = try TransferFiles.identity(url)
        file = url
        automatic = detected
        requiresSelection = false
    }

    public mutating func declareEmpty(_ confirmed: Bool) {
        invalidate()
        empty = confirmed
        requiresSelection = false
    }

    public func validate(matches: [URL]) throws {
        if automatic {
            guard matches.count == 1, matches.first == file else {
                throw Problem("接收文件夹中的文件有变化，请重新选择。")
            }
        }
        if let file {
            guard let identity, try TransferFiles.identity(file) == identity else {
                throw Problem("所选文件已变化，请重新选择并核对。")
            }
        } else if !empty || !matches.isEmpty {
            throw Problem("请重新核对接收文件，不能把未选择的文件视为空库。")
        }
    }
}
