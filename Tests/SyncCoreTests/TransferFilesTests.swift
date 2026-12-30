import XCTest
import Darwin
import Foundation
@testable import SyncCore

final class TransferFilesTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let first = Data("name,url,username,password\nA,https://a.invalid/,alice,example-1\n".utf8)
    private let second = Data("name,url,username,password\nB,https://b.invalid/,bobby,example-2\n".utf8)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("TransferTests-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func mode(_ url: URL) throws -> mode_t {
        var s = stat()
        guard lstat(url.path, &s) == 0 else { throw Problem("缺少测试文件。") }
        return s.st_mode & 0o7777
    }

    private func names(_ directory: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: directory.path).sorted()
    }

    func testSingleFileIsPrivateCompleteAndExclusive() throws {
        let out = root.appendingPathComponent("迁移 书签.html")
        let payload = Data(repeating: 0x75, count: 3 * 65_536 + 19)
        try TransferFiles.writeNew(payload, to: out)
        XCTAssertEqual(try mode(out), 0o600)
        XCTAssertEqual(try names(root), [out.lastPathComponent])
        let id = try TransferFiles.identity(out)
        XCTAssertEqual(try TransferFiles.read(out, limit: payload.count, expected: id), payload)
        XCTAssertThrowsError(try TransferFiles.read(out, limit: payload.count - 1))
        XCTAssertThrowsError(try TransferFiles.writeNew(first, to: out))
        XCTAssertEqual(try TransferFiles.identity(out), id)
        XCTAssertEqual(try Data(contentsOf: out), payload)
    }

    func testCSVSingleAndBatchReturnFinalURLsOnly() throws {
        let base = root.appendingPathComponent("移交.CSV")
        XCTAssertEqual(try TransferFiles.writeCSV([first], base: base), [base])
        XCTAssertEqual(try mode(base), 0o600)
        XCTAssertEqual(try Data(contentsOf: base), first)
        XCTAssertThrowsError(try TransferFiles.writeCSV([first, second], base: base))
        let target = root.appendingPathComponent("工作.csv")
        let folder = target.deletingPathExtension()
        let files = try TransferFiles.writeCSV([first, second], base: target)
        XCTAssertEqual(files.map(\.lastPathComponent), ["part-001.csv", "part-002.csv"])
        XCTAssertEqual(try names(folder), files.map(\.lastPathComponent))
        XCTAssertEqual(try mode(folder), 0o700)
        for (file, bytes) in zip(files, [first, second]) {
            XCTAssertEqual(try mode(file), 0o600)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertEqual(try names(root), [base.lastPathComponent, folder.lastPathComponent].sorted())
        XCTAssertThrowsError(try TransferFiles.writeCSV([second, first], base: target))
        XCTAssertEqual(try Data(contentsOf: files[0]), first)
    }

    func testMalformedDestinationsAndEmptyFilesLeaveNothing() throws {
        let target = root.appendingPathComponent("empty.csv")
        XCTAssertThrowsError(try TransferFiles.writeNew(Data(), to: target))
        XCTAssertThrowsError(try TransferFiles.writeCSV([], base: target))
        XCTAssertThrowsError(try TransferFiles.writeCSV([first, Data()], base: target))
        XCTAssertThrowsError(try TransferFiles.writeCSV([first], base: root.appendingPathComponent("bad.txt")))
        XCTAssertThrowsError(try TransferFiles.writeCSV([first, second], base: URL(string: "https://example.invalid/a.csv")!))
        XCTAssertThrowsError(try TransferFiles.writeNew(first, to: root))
        XCTAssertEqual(try names(root), [])
        try Data().write(to: target)
        XCTAssertThrowsError(try TransferFiles.read(target, limit: 2))
    }

    func testReadRefusesSpecialFilesHardLinksSymlinksAndSymlinkedParent() throws {
        let real = root.appendingPathComponent("input.csv")
        try first.write(to: real)
        let link = root.appendingPathComponent("link.csv")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertThrowsError(try TransferFiles.identity(link))
        XCTAssertThrowsError(try TransferFiles.read(link, limit: first.count))
        XCTAssertThrowsError(try TransferFiles.writeNew(second, to: link))
        let pipe = root.appendingPathComponent("pipe.csv")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        XCTAssertThrowsError(try TransferFiles.read(pipe, limit: 1024))
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try TransferFiles.writeNew(first, to: alias.appendingPathComponent("out.csv")))
        XCTAssertThrowsError(try TransferFiles.read(alias.appendingPathComponent("input.csv"), limit: 1024))
        let hardlink = root.appendingPathComponent("copy.csv")
        try fm.linkItem(at: real, to: hardlink)
        XCTAssertThrowsError(try TransferFiles.identity(real))
        XCTAssertThrowsError(try TransferFiles.read(hardlink, limit: first.count))
        XCTAssertEqual(try Data(contentsOf: real), first)
    }

    func testExpectedIdentityRejectsReplacementWithIdenticalBytes() throws {
        let url = root.appendingPathComponent("receipt.csv")
        try first.write(to: url)
        let original = try TransferFiles.identity(url)
        let replacement = root.appendingPathComponent("new")
        try first.write(to: replacement)
        XCTAssertEqual(rename(replacement.path, url.path), 0)
        XCTAssertNotEqual(try TransferFiles.identity(url), original)
        XCTAssertThrowsError(try TransferFiles.read(url, limit: first.count, expected: original))
        XCTAssertThrowsError(try TransferFiles.removeVerified(url, expected: original, data: first))
        XCTAssertEqual(try Data(contentsOf: url), first)
    }

    func testExpectedIdentityRejectsSameLengthRewriteAndMetadataChanges() throws {
        XCTAssertEqual(first.count, second.count)
        let url = root.appendingPathComponent("mutable.csv")
        try first.write(to: url)
        let original = try TransferFiles.identity(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: second)
        try handle.close()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_234_567)], ofItemAtPath: url.path)
        XCTAssertThrowsError(try TransferFiles.read(url, limit: first.count, expected: original))
        XCTAssertThrowsError(try TransferFiles.removeVerified(url, expected: original, data: second))
        XCTAssertEqual(try Data(contentsOf: url), second)
    }

    func testRemovalRequiresBothIdentityAndExactBytes() throws {
        let file = root.appendingPathComponent("receipt.csv")
        try first.write(to: file)
        let id = try TransferFiles.identity(file)
        XCTAssertThrowsError(try TransferFiles.removeVerified(file, expected: id, data: second))
        XCTAssertEqual(try names(root), ["receipt.csv"])
        try TransferFiles.removeVerified(file, expected: id, data: first)
        XCTAssertEqual(try names(root), [])
        XCTAssertThrowsError(try TransferFiles.removeVerified(file, expected: id, data: first))
    }

    func testCancelledGuardNeverWritesOrCreatesBatches() throws {
        let target = root.appendingPathComponent("secret.csv")
        let guardToken = PublicationGuard()
        guardToken.cancel()
        guardToken.cancel()
        XCTAssertThrowsError(try TransferFiles.writeNew(first, to: target, authorization: guardToken))
        XCTAssertThrowsError(try TransferFiles.writeCSV([first], base: target, authorization: guardToken))
        XCTAssertThrowsError(try TransferFiles.writeCSV([first, second], base: target, authorization: guardToken))
        XCTAssertEqual(try names(root), [])
    }

    func testRacingWritersNeverMergeOrReplaceBatches() throws {
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var winners = [Int]()
            func record(_ index: Int) { lock.withLock { winners.append(index) } }
        }
        let results = Results()
        let target = root.appendingPathComponent("batch.csv")
        let batches = (0..<6).map { [Data(repeating: UInt8($0 + 1), count: 130_000), Data([UInt8($0)])] }
        DispatchQueue.concurrentPerform(iterations: batches.count) { i in
            if (try? TransferFiles.writeCSV(batches[i], base: target)) != nil { results.record(i) }
        }
        XCTAssertEqual(results.winners.count, 1)
        let winner = try XCTUnwrap(results.winners.first)
        let folder = target.deletingPathExtension()
        XCTAssertEqual(try names(root), ["batch"])
        let actual = try names(folder).map { try Data(contentsOf: folder.appendingPathComponent($0)) }
        XCTAssertEqual(actual, batches[winner])
    }

    func testCancelDuringStagingNeverPublishesPartialCSV() throws {
        let target = root.appendingPathComponent("accounts.csv")
        let token = PublicationGuard()
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let bytes = Data(repeating: 0x78, count: 800_000)
        DispatchQueue.global().async {
            defer { finished.signal() }
            started.signal()
            _ = try? TransferFiles.writeCSV(Array(repeating: bytes, count: 8), base: target, authorization: token)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        let deadline = ContinuousClock.now + .seconds(2)
        while try names(root).isEmpty, ContinuousClock.now < deadline { usleep(100) }
        token.cancel()
        XCTAssertEqual(finished.wait(timeout: .now() + 8), .success)
        let remaining = try names(root)
        // If publication linearized before cancellation, every byte must be present.
        if !remaining.isEmpty {
            XCTAssertEqual(remaining, ["accounts"])
            let folder = target.deletingPathExtension()
            XCTAssertEqual(try names(folder).count, 8)
            for file in try names(folder) {
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(file)), bytes)
            }
        }
        XCTAssertThrowsError(try TransferFiles.writeNew(first, to: target, authorization: token))
    }
}
