import Foundation
import CryptoKit
import XCTest
@testable import SyncCore

final class DeliveryTests: XCTestCase {
    private let existing = Mark(id: "id", parent: "@bar", title: "Existing", url: "https://example.test/")
    private let csv = Data("url,username,password,note\r\nhttps://example.test/,demo,fake,\"α, β\"\r\n".utf8)
    private func folder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("Delivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: path) }
        return path
    }
    private func store(_ path: URL) -> BrowserBackupStore {
        BrowserBackupStore(directory: path, testKey: SymmetricKey(size: .bits256))
    }
    private func html(_ marks: [Mark]) throws -> Data {
        try BookmarkHTML.export(Snapshot(items: marks))
    }
    private func issue(_ archive: BrowserBackupStore, _ purpose: BrowserBackupPurpose,
                       target: VaultBrowser = .chrome, profile: String? = "P") throws -> BackupTicket {
        try BackupTicket.prepare(archive, target: target, profile: profile, purpose: purpose,
                                 bookmarks: .file(html([existing])), passwords: .file(csv))
    }

    func testNewArchiveRequiredForEachPayloadAndTarget() throws {
        let temp = try folder()
        let archive = store(temp)
        let books = try issue(archive, .bookmarks)
        XCTAssertEqual(try archive.list(), [books.backup])
        let data = try html([existing])
        let destination = temp.appendingPathComponent("delivery.html")
        XCTAssertThrowsError(try books.exportBookmarks(data, for: .zen, to: destination))
        XCTAssertThrowsError(try books.exportPasswords([csv], for: .chrome, to: temp.appendingPathComponent("wrong.csv")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try books.exportBookmarks(data, for: .chrome, to: destination)
        XCTAssertFalse(books.available)
        XCTAssertThrowsError(try books.exportBookmarks(data, for: .chrome, to: temp.appendingPathComponent("again.html")))
        XCTAssertEqual(try Data(contentsOf: destination), data)
        let passwords = try issue(archive, .passwords)
        XCTAssertNotEqual(passwords.backup.id, books.backup.id)
        let files = try passwords.exportPasswords([csv, csv], for: .chrome, to: temp.appendingPathComponent("pw.csv"))
        XCTAssertEqual(files.count, 2)
        for url in files { XCTAssertEqual(try Data(contentsOf: url), csv) }
        XCTAssertEqual(try archive.list().count, 2)
        XCTAssertFalse(passwords.available)
    }

    func testCancelledAndRemovedBackupsDoNotPublish() throws {
        let temp = try folder()
        let archive = store(temp)
        let ticket = try issue(archive, .bookmarks)
        let path = temp.appendingPathComponent("file.html")
        let authorization = PublicationGuard()
        authorization.cancel()
        XCTAssertThrowsError(try ticket.exportBookmarks(html([existing]), for: .chrome, to: path, authorization: authorization))
        XCTAssertFalse(ticket.available)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        let later = try issue(archive, .bookmarks)
        try archive.delete(later.backup.id)
        XCTAssertThrowsError(try later.exportBookmarks(html([existing]), for: .chrome, to: path))
        XCTAssertFalse(later.available)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testConcurrentDeliveryConsumesOneTicketOnce() throws {
        let temp = try folder()
        let archive = store(temp)
        let ticket = try issue(archive, .passwords)
        let payload = csv
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            _ = try? ticket.exportPasswords([payload], for: .chrome,
                                           to: temp.appendingPathComponent("file-\(index).csv"))
        }
        let members = try FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)
        XCTAssertEqual(members.filter { $0.pathExtension == "csv" }.count, 1)
        XCTAssertFalse(ticket.available)
    }

    func testDirectWriteBoundToInstanceAndExactTree() throws {
        let temp = try folder()
        let archive = store(temp)
        let live = Snapshot(items: [existing], excluded: ["outside"])
        let instance = UUID().uuidString
        let books = try html([existing])
        let ticket = try BackupTicket.prepare(archive, target: .zen, profile: instance, purpose: .direct,
                                              bookmarks: .file(books), passwords: .file(csv), directSnapshot: live)
        XCTAssertThrowsError(try ticket.consumeDirect(side: .chrome, instance: instance, expected: live))
        XCTAssertThrowsError(try ticket.consumeDirect(side: .zen, instance: UUID().uuidString, expected: live))
        var changed = live
        changed.excluded.removeAll()
        XCTAssertThrowsError(try ticket.consumeDirect(side: .zen, instance: instance, expected: changed))
        changed = live
        changed.items[0].title = "New"
        XCTAssertThrowsError(try ticket.consumeDirect(side: .zen, instance: instance, expected: changed))
        try ticket.consumeDirect(side: .zen, instance: instance, expected: live)
        XCTAssertThrowsError(try ticket.consumeDirect(side: .zen, instance: instance, expected: live))
    }

    func testInvalidBackupCannotAuthorizeDirectWrite() throws {
        let temp = try folder()
        let archive = store(temp)
        let live = Snapshot(items: [existing])
        let instance = UUID().uuidString
        let books = try html([existing])
        for (profile, tree, data) in [(instance, Optional(live), BrowserBackupInput.confirmedEmpty),
                                     (instance, nil, .file(books)), ("", live, .file(books)),
                                     (String(instance.prefix(8)), live, .file(books))] {
            XCTAssertThrowsError(try BackupTicket.prepare(archive, target: .chrome, profile: profile, purpose: .direct,
                                                          bookmarks: data, passwords: .file(csv), directSnapshot: tree))
        }
        XCTAssertThrowsError(try BackupTicket.prepare(archive, target: .chrome, profile: nil, purpose: .bookmarks,
                                                      bookmarks: .file(books), passwords: .file(Data())))
        XCTAssertTrue(try archive.list().isEmpty)
    }

    func testRecoveryNeedsCurrentBackupForSameBrowserAndProfile() throws {
        let temp = try folder()
        let archive = store(temp)
        let past = try issue(archive, .passwords).backup
        let path = temp.appendingPathComponent("recover.csv")
        let anotherBrowser = try issue(archive, .restore, target: .zen)
        let anotherProfile = try issue(archive, .restore, profile: "Q")
        let wrongPurpose = try issue(archive, .passwords)
        for other in [anotherBrowser, anotherProfile, wrongPurpose] {
            XCTAssertThrowsError(try other.recover(past, passwords: true, to: path))
        }
        let fresh = try BackupTicket.prepare(archive, target: .chrome, profile: "P", purpose: .restore,
                                             bookmarks: .confirmedEmpty, passwords: .confirmedEmpty)
        XCTAssertThrowsError(try fresh.recover(fresh.backup, passwords: true, to: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        try fresh.recover(past, passwords: true, to: path)
        XCTAssertEqual(try Data(contentsOf: path), csv)
        XCTAssertThrowsError(try fresh.recover(past, passwords: false, to: temp.appendingPathComponent("book.html")))
        let next = try issue(archive, .restore)
        let bookmarks = temp.appendingPathComponent("recover.html")
        try next.recover(past, passwords: false, to: bookmarks)
        XCTAssertEqual(try Data(contentsOf: bookmarks), try html([existing]))
    }

    func testCompareNormalizesOnlyAuthorityAndKeepsRequiredAncestor() throws {
        let temp = try folder()
        let archive = store(temp)
        let group = Mark(id: "f", parent: "@bar", title: "Folder")
        let old = Mark(id: "x", parent: group.id, title: "Existing", url: "HTTPS://EXAMPLE.TEST:443")
        let backup = try archive.create(target: .zen, purpose: .bookmarks, bookmarks: .file(html([group, old])), passwords: .file(csv))
        let parent = Mark(id: "x", parent: "@bar", title: "Folder")
        let same = Mark(id: "f", parent: parent.id, title: "Existing", url: "https://example.test/")
        let new = Mark(id: "n", parent: parent.id, title: "Existing", url: "https://example.test/#frag")
        let diff = try ExportComparison.bookmarks(Snapshot(items: [same, new, parent]), backup: archive.read(backup.id))
        XCTAssertNil(diff.ambiguity)
        XCTAssertEqual(diff.newCount, 1)
        XCTAssertEqual(diff.same, 2)
        XCTAssertEqual(Set(try XCTUnwrap(diff.newBooks?.items)), Set([parent, new]))
    }

    func testCompareCannotGuessBetweenSameNameFolders() throws {
        let temp = try folder()
        let archive = store(temp)
        let a = Mark(id: "a", parent: "@bar", title: "A")
        let b = Mark(id: "b", parent: "@bar", title: "A")
        let backup = try archive.create(target: .zen, purpose: .bookmarks,
                                        bookmarks: .file(html([a, b])), passwords: .file(csv))
        let diff = try ExportComparison.bookmarks(Snapshot(items: [a]), backup: archive.read(backup.id))
        XCTAssertNotNil(diff.ambiguity)
        XCTAssertNil(diff.newBooks)
        let broken = Snapshot(items: [Mark(id: "n", parent: "missing", title: "orphan")])
        XCTAssertThrowsError(try ExportComparison.bookmarks(broken, backup: archive.read(backup.id)))
    }

    func testPasswordComparisonDifferingRowsAlwaysRequireOptIn() throws {
        let temp = try folder()
        let archive = store(temp)
        let vault = Vault.inMemory()
        let a = try vault.add(origin: "https://example.test", username: "demo", password: "fake")
        let b = try vault.add(origin: "https://example.test", username: "other", password: "value")
        let c = try vault.add(origin: "http://example.test", username: "demo", password: "fake")
        let data = csv + Data("https://example.test,other,value,\r\nhttps://example.test,other,different,\r\n".utf8)
        let backup = try archive.create(target: .chrome, purpose: .passwords, bookmarks: .confirmedEmpty, passwords: .file(data))
        let input = try archive.read(backup.id)
        let diff = try ExportComparison.passwords([a.id,b.id,c.id], vault: vault, backup: input)
        XCTAssertEqual(diff.same, 1)
        XCTAssertEqual(diff.newPasswords, [c.id])
        XCTAssertEqual(diff.differing, [b.id])
        let scope: Set<String> = [a.id, b.id, c.id]
        XCTAssertEqual(diff.passwordSelection(within: scope, includeUnchanged: false, replacements: []), [c.id])
        XCTAssertEqual(diff.passwordSelection(within: scope, includeUnchanged: true, replacements: []), [a.id, c.id])
        XCTAssertEqual(diff.passwordSelection(within: scope, includeUnchanged: false, replacements: [a.id, b.id, "stale"]), [b.id, c.id])
        XCTAssertEqual(diff.passwordSelection(within: [a.id], includeUnchanged: false, replacements: [b.id]), [])
        try vault.delete(id: a.id)
        XCTAssertThrowsError(try ExportComparison.passwords([a.id], vault: vault, backup: input))
    }

    func testFailedReplacementInvalidatesPreviousFileAndEmptyDeclaration() throws {
        let root = try folder()
        let file = root.appendingPathComponent("a.CSV")
        let folder = root.appendingPathComponent("folder.csv")
        try csv.write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var slot = ReceiptChoice()
        try slot.select(file, extensions: ["csv"], detected: true)
        XCTAssertNoThrow(try slot.validate(matches: [file]))
        XCTAssertThrowsError(try slot.select(folder, extensions: ["csv"]))
        XCTAssertNil(slot.file)
        XCTAssertNil(slot.identity)
        XCTAssertFalse(slot.automatic)
        XCTAssertTrue(slot.requiresSelection)
        XCTAssertThrowsError(try slot.validate(matches: [file]))
        slot.declareEmpty(true)
        XCTAssertNoThrow(try slot.validate(matches: []))
        XCTAssertThrowsError(try slot.validate(matches: [file]))
        XCTAssertThrowsError(try slot.select(root.appendingPathComponent("missing.csv"), extensions: ["csv"]))
        XCTAssertFalse(slot.empty)
        XCTAssertThrowsError(try slot.validate(matches: []))
        try slot.select(file, extensions: ["csv"])
        XCTAssertThrowsError(try slot.select(file, extensions: ["html"]))
        XCTAssertNil(slot.file)
    }

    func testReceiptMustStillMatchAfterBackupIsStored() throws {
        let root = try folder()
        let inbox = try TransferInbox(parent: root)
        let file = inbox.url.appendingPathComponent("export.csv")
        try csv.write(to: file)
        var slot = ReceiptChoice()
        try slot.select(file, extensions: ["csv"], detected: true)
        let content = try TransferFiles.read(file, limit: 1024, expected: slot.identity)
        let archive = store(root)
        let ticket = try BackupTicket.prepare(archive, target: .chrome, profile: nil,
                                              purpose: .bookmarks, bookmarks: .confirmedEmpty, passwords: .file(content))
        try csv.write(to: inbox.url.appendingPathComponent("extra.csv"))
        XCTAssertThrowsError(try slot.validate(matches: inbox.matches(extensions: ["csv"])))
        try slot.select(file, extensions: ["csv"])
        try csv.write(to: file, options: .atomic)
        XCTAssertThrowsError(try slot.validate(matches: [file]))
        XCTAssertEqual(try archive.read(ticket.backup.id).passwords, content)
    }

    func testInboxIsPrivateNonrecursiveAndOnlyRemovesConfirmedOriginals() throws {
        let temp = try folder()
        let inbox = try TransferInbox(parent: temp)
        let path = inbox.url
        let file = path.appendingPathComponent("test.CSV")
        let outside = temp.appendingPathComponent("other.csv")
        let symlink = path.appendingPathComponent("alias.csv")
        try csv.write(to: file)
        try csv.write(to: outside)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)
        try csv.write(to: path.appendingPathComponent(".hidden.csv"))
        try csv.write(to: path.appendingPathComponent("writing.csv.part"))
        XCTAssertEqual(inbox.matches(extensions: ["csv"]).map { $0.resolvingSymlinksInPath() }, [file.resolvingSymlinksInPath()])
        let id = try TransferFiles.identity(file)
        XCTAssertThrowsError(try inbox.removeVerified(outside, expected: TransferFiles.identity(outside), contents: csv))
        try csv.write(to: file, options: .atomic)
        XCTAssertThrowsError(try inbox.removeVerified(file, expected: id, contents: csv))
        try inbox.removeVerified(file, expected: TransferFiles.identity(file), contents: csv)
        inbox.removeIfEmpty()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(try Data(contentsOf: outside), csv)
        let empty = try TransferInbox(parent: temp)
        empty.removeIfEmpty()
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.url.path))
    }
}
