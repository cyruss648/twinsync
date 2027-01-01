import Foundation

public enum VaultImportStatus: String, Sendable {
    /// The account exists locally. No comparison with its saved password was made.
    case existing
    case added, duplicate, conflict, invalid, failed, held
}

/// Identifies a logical CSV record, with the header counted as 1. Invalid rows
/// intentionally expose no fields because malformed input may have shifted columns.
public struct VaultImportRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public let origin: String
    public let username: String
    public let status: VaultImportStatus
    public let vaultID: String?
    public let sourceKey: String?
    public var canResolve: Bool { (status == .conflict || status == .existing) && ticket != nil }
    let ticket: Data?
}

/// Every non-empty data record belongs to exactly one result category. During
/// preview, added means eligible for import. No password is included in this report.
public struct VaultImportReport: Equatable, Sendable {
    /// This preview or receipt used local account metadata only. Duplicates in
    /// this mode are repeated copies of a new entry within the selected file.
    public fileprivate(set) var accountsOnly = false
    public var total: Int { rows.count }
    public private(set) var added = 0
    public private(set) var existing = 0
    public private(set) var duplicates = 0
    public private(set) var conflicts = 0
    public private(set) var invalid = 0
    public private(set) var failed = 0
    public private(set) var held = 0
    public fileprivate(set) var rows: [VaultImportRow] = []
    fileprivate var previewToken: Data?
    fileprivate var previewExclusions: Set<String> = []

    /// Only an original preview can authorize a row. A commit receipt can also
    /// contain resolvable conflicts, but it has no preview token.
    func containsPreviewConflict(_ row: VaultImportRow, excluding: Set<String>) -> Bool {
        row.canResolve && previewToken == row.ticket && (!accountsOnly || previewExclusions == excluding)
            && rows.contains(row)
    }

    fileprivate mutating func record(_ id: Int, _ status: VaultImportStatus, item: VaultItem? = nil,
                                     vaultID: String? = nil, ticket: Data? = nil) {
        switch status {
        case .added: added += 1
        case .existing: existing += 1
        case .duplicate: duplicates += 1
        case .conflict: conflicts += 1
        case .invalid: invalid += 1
        case .failed: failed += 1
        case .held: held += 1
        }
        rows.append(VaultImportRow(id: id, origin: item?.origin ?? "", username: item?.username ?? "",
                                   status: status, vaultID: vaultID, sourceKey: item?.sourceKey, ticket: ticket))
    }
}

struct VaultCSV {
    private struct Header {
        let width: Int
        let url: Int
        let username: Int
        let password: Int
        let realm: Int?

        init(_ row: [String]) throws {
            let fields = row.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard fields.count == Set(fields).count,
                  let url = fields.firstIndex(of: "url"),
                  let username = fields.firstIndex(of: "username"),
                  let password = fields.firstIndex(of: "password")
            else { throw VaultError.invalidHeader }
            self.width = row.count
            self.url = url
            self.username = username
            self.password = password
            self.realm = fields.firstIndex(of: "httprealm")
        }
    }

    private struct Group {
        let item: VaultItem
        var records: [(id: Int, password: Data)] = []

        func selection(_ row: VaultImportRow) -> Selection? {
            guard row.canResolve, row.sourceKey == item.account,
                  item.origin == row.origin, item.username.utf8.elementsEqual(row.username.utf8),
                  let value = records.first(where: { $0.id == row.id }) else { return nil }
            return Selection(row: row, item: item, password: value.password)
        }
    }

    struct Selection {
        let row: VaultImportRow
        let item: VaultItem
        let password: Data
    }

    private let groups: [Group]
    private let initial: VaultImportReport
    private let exclusions: Set<String>

    init(data: Data, excluding: Set<String> = []) throws {
        var report = VaultImportReport()
        var header: Header?
        var ordinal = 1
        var byAccount: [String: Int] = [:]
        var groups: [Group] = []
        try CSVReader.parse(data) { row in
            guard let columns = header else {
                header = try Header(row)
                return
            }
            guard ordinal <= 50_000 else { throw VaultError.tooLarge }
            ordinal += 1
            // HTTP auth realms cannot safely be collapsed into a page-origin credential.
            guard row.count == columns.width,
                  columns.realm.map({ row[$0].isEmpty }) ?? true,
                  Vault.validPassword(row[columns.password]),
                  let item = try? VaultItem(origin: row[columns.url], username: row[columns.username])
            else {
                report.record(ordinal, .invalid)
                return
            }
            let account = item.account
            // A deletion pending verification takes priority over conflict detection.
            // Held records never reach secret comparison or the insertion plan.
            if excluding.contains(account) {
                report.record(ordinal, .held, item: item)
                return
            }
            let index = byAccount[account] ?? groups.count
            if index == groups.count {
                byAccount[account] = index
                groups.append(Group(item: item))
            }
            groups[index].records.append((ordinal, Data(row[columns.password].utf8)))
        }
        guard header != nil else { throw VaultError.invalidHeader }
        self.groups = groups
        self.initial = report
        self.exclusions = excluding
    }

    func selected(_ row: VaultImportRow) throws -> (VaultItem, Data) {
        guard row.canResolve, let key = row.sourceKey,
              let group = groups.first(where: { $0.item.account == key }),
              let value = group.selection(row)
        else { throw VaultError.invalidConflict }
        return (group.item, value.password)
    }

    /// At most one explicitly chosen row per account. Scan each account's CSV
    /// records once, even when one user selected thousands of conflicts.
    func selected(_ rows: [VaultImportRow], ticket: Data) -> [Selection] {
        var choices: [String: VaultImportRow] = [:]
        var ambiguous = Set<String>()
        for row in rows where row.canResolve && row.ticket == ticket {
            guard let key = row.sourceKey else { continue }
            if choices.updateValue(row, forKey: key) != nil { ambiguous.insert(key) }
        }
        return groups.compactMap { group in
            let key = group.item.account
            guard !ambiguous.contains(key), let row = choices[key] else { return nil }
            return group.selection(row)
        }
    }

    func apply(to store: VaultStore, commit: Bool, ticket: Data, accountsOnly: Bool,
               confirming preview: VaultImportReport? = nil) throws -> VaultImportReport {
        var report = initial
        report.accountsOnly = accountsOnly
        if !commit && (!groups.isEmpty || !report.rows.isEmpty) {
            report.previewToken = ticket
            if accountsOnly { report.previewExclusions = exclusions }
        }
        if let preview {
            guard commit, preview.previewToken == ticket, preview.accountsOnly == accountsOnly,
                  !accountsOnly || preview.previewExclusions == exclusions else { throw VaultError.invalidConflict }
        }
        if groups.isEmpty {
            if let preview, preview.rows != report.rows { throw VaultError.invalidConflict }
            return report
        }
        var existing: [String: VaultItem] = [:]
        var ids = Set<String>()
        for item in try store.metadata() {
            guard ids.insert(item.id).inserted,
                  existing.updateValue(item, forKey: item.account) == nil else { throw VaultError.invalidMetadata }
        }
        // Account previews and their confirmation must never enter a secret
        // read path, even for an empty batch or a file with many overlaps.
        var existingSecrets: [String: Data] = [:]
        if !accountsOnly {
            let overlappingItems = groups.compactMap { existing[$0.item.account] }
            if !overlappingItems.isEmpty { existingSecrets = try store.secrets(for: overlappingItems) }
        }
        var eligible: [Group] = []
        for group in groups {
            let current = existing[group.item.account]
            if let current, !accountsOnly {
                guard let password = existingSecrets[current.account] else { throw VaultError.notFound }
                for record in group.records {
                    let same = record.password == password
                    report.record(record.id, same ? .duplicate : .conflict, item: current,
                                  vaultID: current.id, ticket: same ? nil : ticket)
                }
                continue
            }
            let consistent = group.records.dropFirst().allSatisfy { $0.password == group.records[0].password }
            if current == nil && consistent {
                eligible.append(group)
            } else {
                // Repeated copies of an existing account do not prove a match.
                // Multiple different file values always require a single choice.
                for record in group.records {
                    report.record(record.id, consistent ? .existing : .conflict, item: current ?? group.item,
                                  vaultID: current?.id, ticket: ticket)
                }
            }
        }

        // Recheck the *same* classification used by the insertion loop, under
        // the vault lock. A deleted conflict must not become an implicit add.
        if let preview {
            var candidate = report
            for group in eligible {
                for (offset, record) in group.records.enumerated() {
                    candidate.record(record.id, offset == 0 ? .added : .duplicate, item: group.item)
                }
            }
            candidate.rows.sort { $0.id < $1.id }
            guard candidate.rows == preview.rows else { throw VaultError.invalidConflict }
        }
        var stopped = false
        for group in eligible {
            if stopped {
                for record in group.records { report.record(record.id, .failed, item: group.item) }
                continue
            }
            do {
                if commit { try store.insert(group.item, password: group.records[0].password) }
                for (offset, record) in group.records.enumerated() {
                    report.record(record.id, offset == 0 ? .added : .duplicate, item: group.item,
                                  vaultID: commit ? group.item.id : nil)
                }
            } catch VaultError.duplicate {
                // Something else added the account after preflight. Never overwrite it.
                // No ticket is issued until a fresh preview has inspected that revision.
                for record in group.records { report.record(record.id, .conflict, item: group.item) }
            } catch {
                // Respect a declined prompt, avoid repeated dialogs and report partial progress.
                for record in group.records { report.record(record.id, .failed, item: group.item) }
                stopped = true
            }
        }
        report.rows.sort { $0.id < $1.id }
        return report
    }
}

/// Delimiters are single ASCII bytes and cannot split a UTF-8 scalar. Quoted fields
/// retain embedded commas, doubled quotes and their original LF, CR or CRLF bytes.
private enum CSVReader {
    private enum State { case plain, quoted, closed }

    static func parse(_ data: Data, consume: ([String]) throws -> Void) throws {
        guard data.count <= Vault.maxCSVBytes else { throw VaultError.tooLarge }
        var state = State.plain
        var field: [UInt8] = []
        var row: [String] = []
        var skipLF = false
        var started = false

        func finishField() throws {
            guard row.count < 128 else { throw VaultError.tooLarge }
            guard let text = String(bytes: field, encoding: .utf8) else { throw VaultError.invalidUTF8 }
            row.append(text)
            field.removeAll(keepingCapacity: true)
            state = .plain
        }

        func finishRow() throws {
            guard started else { return }
            try finishField()
            try consume(row)
            row.removeAll(keepingCapacity: true)
            started = false
        }

        let bom = data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        for byte in data.dropFirst(bom) {
            guard byte != 0 else { throw VaultError.invalidCSV }
            if skipLF {
                skipLF = false
                if byte == 10 { continue }
            }
            if state == .quoted {
                if byte == 34 { state = .closed }
                else { field.append(byte) }
                continue
            }
            switch byte {
            case 10, 13:
                try finishRow()
                skipLF = byte == 13
            case 44:
                started = true
                try finishField()
            case 34:
                started = true
                if state == .closed {
                    field.append(byte)
                } else if !field.isEmpty {
                    throw VaultError.invalidCSV
                }
                state = .quoted
            default:
                guard state == .plain else { throw VaultError.invalidCSV }
                started = true
                field.append(byte)
            }
        }
        guard state != .quoted else { throw VaultError.invalidCSV }
        try finishRow()
    }
}
