import Foundation
import SyncCore

enum DirectMode: Hashable {
    case merge
    case toBrowser
}

/// For a first comparison, the only permissible changes are additions. The
/// opposite endpoint is a temporary LibraryPeer, never a second browser.
struct FirstTransfer: Sendable {
    private struct Folder: Hashable {
        let parent: String
        let title: String
    }

    let additions: [BookmarkOperation]
    let browserOnly: Int
    let problem: String?
    var canWrite: Bool { problem == nil && !additions.isEmpty }

    init?(_ preview: DirectPlan) {
        let plan = preview.plan
        guard plan.isFirstSync, preview.backup == nil, !preview.recovery, preview.answers.isEmpty,
              plan.conflicts.isEmpty, plan.operations.allSatisfy({
                  $0.kind == .create && $0.before == nil && $0.after != nil
              }) else { return nil }
        additions = plan.operations.filter { $0.side == preview.side }
        browserOnly = plan.operations.count - additions.count

        // A merge can identify equal sibling folders by its saved IDs. Without
        // that mapping the very next comparison would be ambiguous.
        var folders = Set<Folder>()
        let duplicates = additions.contains { op in
            guard let row = op.after, row.folder else { return false }
            return !folders.insert(Folder(parent: row.parent, title: row.title)).inserted
        }
        problem = duplicates ? "同一位置将新增多个同名文件夹，单向补齐后无法再次区分。请先给这些文件夹取不同名称，再选择单向补齐，或选择双向补齐并核对两端变更。" : nil
    }

    static func interruptionGuide(_ state: LibraryState) -> String? {
        guard let ref = state.interruptedFirstTransfer else { return nil }
        return "上次向 \(ref.side.title) 单向补齐时中断，部分项目可能已写入。请关闭窗口，进入「活动与备份」→「重置同步记录」，核对当前配置后重新选择「仅向 \(ref.side.title) 补齐」。"
    }
}

extension LibraryState {
    mutating func endRecovery(_ ref: BackupRef) throws {
        guard interrupted == ref.id, backups.contains(ref) else { throw Problem("中断记录已变化，请重新核对。") }
        interrupted = nil
        if ref.isFirstTransfer {
            log(.setup, "已结束向 \(ref.side.title) 的单向补齐。请重新核对并选择「仅向 \(ref.side.title) 补齐」。")
        } else {
            baselines[ref.side.rawValue] = nil
            log(.setup, "已重置 \(ref.side.title) 的对照记录")
        }
    }
}

extension DirectPlan {
    /// Both modes consume exactly the same backup ticket, lock the same journal,
    /// and recheck authorization and snapshots on every batch. Only the final
    /// persistence step differs. In a one-way transfer, the browser-only rows
    /// stay in the in-memory peer for readback and must never enter a baseline.
    @MainActor
    func execute(mode: DirectMode, ticket: BackupTicket?, current: () -> LibraryState,
                 validate: () throws -> Void, begin: () throws -> Void) async throws -> LibraryState {
        let transfer: FirstTransfer?
        switch mode {
        case .merge:
            transfer = nil
        case .toBrowser:
            guard let first = FirstTransfer(self), !first.additions.isEmpty else {
                throw Problem("当前预览无需或无法单向补齐。请重新核对。")
            }
            if let problem = first.problem { throw Problem(problem) }
            transfer = first
        }

        var journal: UUID?
        func check() throws {
            try validate()
            let state = current()
            if journal == nil, let issue = FirstTransfer.interruptionGuide(state) { throw Problem(issue) }
            guard transfer != nil else { return }
            guard state.baselines[side.rawValue] == nil, state.interrupted == journal,
                  state.interruptedFirstTransfer?.id == journal, state.links[side] == link,
                  state.catalogue.revision == revision else {
                throw Problem("同步记录或配对已有变化，已停止单向补齐。请重新核对。")
            }
        }
        try check()
        if modifiesBrowser {
            guard let ticket else { throw Problem("写入浏览器前必须完成本次完整备份。") }
            let expected = initial[side], instance = link.instance, target = side
            try await Task.detached { try ticket.consumeDirect(side: target, instance: instance, expected: expected) }.value
        }
        let result = try await clients.execute(plan: plan, expected: initial, validate: check) {
            try check()
            try begin()
            if transfer != nil {
                let state = current()
                guard let record = state.backups.first, record.isFirstTransfer, record.side == side,
                      record.links[side] == link, record.id == state.interrupted else {
                    throw Problem("未能验证本次操作的恢复快照，已停止写入。")
                }
                journal = record.id
                try check()
            }
        }
        try check()
        var next = current()
        if let transfer {
            guard journal != nil else { throw Problem("缺少单向补齐的恢复快照。") }
            next.interrupted = nil
            next.log(.sync, "已向 \(side.title) 补齐并核验 \(transfer.additions.count) 项，\(transfer.browserOnly) 项仅保留在浏览器中。未建立双向对照。")
            return next
        }

        var verified = Set<String>()
        if !plan.isFirstSync, !recovery, backup == nil {
            let prior = next.baselines[side.rawValue]?.pairs ?? []
            verified = Set(prior.map { side == .chrome ? $0.zen.id : $0.chrome.id })
                .subtracting(result.snapshots[side.other].items.map(\.id))
        }
        try next.catalogue.integrate(result.snapshots[side.other], roots: link.signature,
                                     target: side.browser, verifiedDeletions: verified)
        next.baselines[side.rawValue] = result.baseline
        next.lastSync[side.rawValue] = Date()
        next.interrupted = nil
        next.log(backup == nil ? .sync : .restore,
                 "\(side.title) 与资料库已核验，新增 \(plan.creations)，修改 \(plan.modifications)，删除 \(plan.deletions)")
        return next
    }
}
