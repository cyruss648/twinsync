import Foundation

public enum VaultBrowser: String, Codable, CaseIterable, Identifiable, Sendable {
    case chrome, edge, brave, firefox, zen, safari

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .brave: return "Brave"
        case .firefox: return "Firefox"
        case .zen: return "Zen"
        case .safari: return "Safari"
        }
    }

    var chromium: Bool { self == .chrome || self == .edge || self == .brave }

    /// Chromium import limits are also applied conservatively to Edge and Brave.
    /// The other targets use this application's own memory and record-count limits.
    public var maxRowsPerFile: Int { chromium ? 3_000 : 50_000 }
    public var maxBytesPerFile: Int { chromium ? 1_000 * 1_024 : Vault.maxCSVBytes }

    public var csvHeader: String {
        switch self {
        case .chrome, .edge, .brave: return "name,url,username,password,note"
        case .firefox, .zen: return "url,username,password"
        case .safari: return "Title,URL,Username,Password,Notes,OTPAuth"
        }
    }
}

/// Produces browser import files in memory. The caller must keep them away from
/// spreadsheets. Prefixing fields to defeat formulas would alter actual credentials.
struct VaultCSVWriter {
    let browser: VaultBrowser

    func encode(_ items: [VaultItem], from store: VaultStore, allowBatches: Bool) throws -> [Data] {
        guard allowBatches || items.count <= browser.maxRowsPerFile else { throw VaultError.exportNeedsBatches }
        let header = Data((browser.csvHeader + "\r\n").utf8)
        var current = header
        var files: [Data] = []
        var count = 0
        for item in items {
            let password = try store.secret(for: item)
            guard let value = String(data: password, encoding: .utf8), Vault.validPassword(value)
            else { throw VaultError.invalidMetadata }
            let row = try encodeRow(item, password: password)
            guard header.count + row.count <= browser.maxBytesPerFile else { throw VaultError.tooLarge }
            if count == browser.maxRowsPerFile || current.count + row.count > browser.maxBytesPerFile {
                guard allowBatches else { throw VaultError.exportNeedsBatches }
                files.append(current)
                current = header
                count = 0
            }
            current.append(row)
            count += 1
        }
        if count != 0 { files.append(current) }
        return files
    }

    private func encodeRow(_ item: VaultItem, password: Data) throws -> Data {
        let site = Data(item.origin.utf8)
        let username = Data(item.username.utf8)
        let prefix = item.origin.hasPrefix("https://") ? "https://" : "http://"
        let name = Data(item.origin.dropFirst(prefix.count).utf8)
        let fields: [Data]
        switch browser {
        case .chrome, .edge, .brave:
            guard username.count <= 1000, password.count <= 1000, site.count + 1 <= 2048
            else { throw VaultError.incompatibleField }
            fields = [name, site, username, password, Data()]
        case .firefox, .zen:
            // Do not manufacture a GUID, realm or password-change date. Firefox
            // uses them to decide whether it should replace an existing record.
            fields = [site, username, password]
        case .safari:
            // The local vault holds no imported notes or second-factor seeds.
            fields = [name, site, username, password, Data(), Data()]
        }

        var line = Data()
        for (index, field) in fields.enumerated() {
            if index > 0 { line.append(44) }
            line.append(34)
            for byte in field {
                if byte == 34 { line.append(34) }
                line.append(byte)
            }
            line.append(34)
        }
        line.append(contentsOf: [13, 10])
        return line
    }
}
