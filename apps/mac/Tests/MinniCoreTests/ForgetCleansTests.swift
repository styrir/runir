import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// After a Forget reports done, no file the store keeps holds anything it covered, and nothing else has changed.
final class ForgetCleansTests: XCTestCase {
    private enum Scope: CaseIterable { case app, site, range }
    private func forget(_ scope: Scope, _ store: EventStore) throws -> Int {
        switch scope {
        case .app: try store.forgetApp("dev.ghxqvgone")
        case .site: try store.forgetDomain("cdxqvgone.example")
        case .range: try store.forgetRange(start: ForgetLab.now, end: ForgetLab.now)
        }
    }

    /// With an old snapshot and a copy from a restore, both full of it.
    private func check(_ scope: Scope, rows: Int, every: Int, keep: Bool = false, words: Int, batch: Int = 250, atLeast: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let dir = try temporaryBeforeConsent(self), lab = try ForgetLab(dir, rows: rows, every: every, keep: keep, words: words, batch: batch)
        let store = try EventStore(directory: dir), snapshot = dir.appendingPathComponent("snapshots/\(try store.snapshotNow().name)")
        let copy = dir.appendingPathComponent("pre-restore-saved/minni.sqlite")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: snapshot, to: copy)
        // As a crash leaves them: a snapshot and a restore that were never finished.
        try FileManager.default.copyItem(at: snapshot, to: URL(fileURLWithPath: snapshot.path + ".partial"))
        try FileManager.default.copyItem(at: snapshot, to: dir.appendingPathComponent("minni.sqlite.restore-partial"))
        let before = try lab.left(), kept = try ForgetLab.keptRows(lab.file)
        XCTAssertGreaterThan(before["minni.sqlite"] ?? 0, atLeast, "the test can see the text", file: file, line: line)
        XCTAssertEqual(before.count, 5, "\(before.keys)", file: file, line: line)
        let gone = keep ? rows - rows / every : rows / every

        // What clearing changes: nothing that SQLite can read.
        var content: String?, compared = 0
        store.watching { step in
            if step == "clear", content == nil { content = try? contentDigest(lab.file) }
            if step == "replace", let content { XCTAssertEqual(try? contentDigest(lab.file), content, file: file, line: line); compared += 1 }
        }
        XCTAssertEqual(try forget(scope, store), gone, file: file, line: line)
        XCTAssertEqual(compared, 1, file: file, line: line)
        XCTAssertEqual(try lab.left(), [:], "\(scope), \(gone) of \(rows) rows", file: file, line: line)
        XCTAssertEqual(try ForgetLab.keptRows(lab.file), kept, file: file, line: line)
        XCTAssertNil(try soundness(lab.file), file: file, line: line)
        XCTAssertEqual(try store.snapshots().map(\.verified), [true], file: file, line: line)
        XCTAssertNil(try soundness(copy), file: file, line: line)
        XCTAssertEqual(try ForgetLab.keptRows(copy), kept, file: file, line: line)
        XCTAssertEqual(EventStore.noticeSize(in: dir), 1, file: file, line: line)

        // Again finds nothing and touches nothing.
        let files = try ForgetLab.state(of: dir)
        XCTAssertEqual(try forget(scope, store), 0, file: file, line: line)
        XCTAssertEqual(try ForgetLab.state(of: dir), files, file: file, line: line)
    }

    func testManyWordsByApp() throws { try check(.app, rows: 12_000, every: 4, keep: true, words: 60, atLeast: 100_000) }
    func testManyWordsBySite() throws { try check(.site, rows: 4_000, every: 2, words: 700, atLeast: 150_000) }
    func testManyWordsByTime() throws { try check(.range, rows: 4_000, every: 2, words: 700, batch: 37, atLeast: 150_000) }
    func testFiveScatteredRows() throws { for scope in Scope.allCases { try check(scope, rows: 2_000, every: 400, words: 700, atLeast: 100) } }
    func testAFewHundredRows() throws { try check(.app, rows: 4_000, every: 8, words: 700, atLeast: 20_000) }

    func testNothingIsTouchedWhenNothingMatches() throws {
        let dir = try temporaryBeforeConsent(self), lab = try ForgetLab(dir, rows: 300, every: 3, words: 40)
        let store = try EventStore(directory: dir)
        _ = try store.snapshotNow()
        let before = try ForgetLab.state(of: dir)
        XCTAssertEqual(try store.forgetApp("dev.nobody"), 0)
        XCTAssertEqual(try store.forgetDomain("nobody.example"), 0)
        XCTAssertEqual(try store.forgetRange(start: 5, end: 6), 0)
        XCTAssertEqual(try ForgetLab.state(of: dir), before)
        _ = lab
    }

    /// The store has none of it any more, but a snapshot does.
    func testAMatchInASnapshotAloneIsForgotten() throws {
        let dir = try temporaryBeforeConsent(self), lab = try ForgetLab(dir, rows: 300, every: 3, words: 40)
        let store = try EventStore(directory: dir)
        _ = try store.snapshotNow()
        try OtherProcess(database: lab.file).run("PRAGMA foreign_keys=ON; DELETE FROM events WHERE id GLOB 'g*'")
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 0)
        XCTAssertEqual(try lab.left(), [:])
        XCTAssertEqual(try store.snapshots().count, 1)
    }

    /// Each capture adds a small part to the search index. With a few of them between two steps of the merge SQLite says
    /// that there is nothing to merge, although the large part with the forgotten words is not finished.
    func testBusyCapturesDoNotEndTheMergeEarly() throws {
        for between in [1, 2, 3, 7, 20] {
            let dir = try temporaryBeforeConsent(self), lab = try ForgetLab(dir, rows: 3_000, every: 2_700, words: 400)
            // Merged into one part before, as after any earlier Forget.
            XCTAssertGreaterThan(try EventStore(directory: dir).forgetApp("dev.kept3"), 100)
            let store = try EventStore(directory: dir), agent = try EventStore(directory: dir)
            var stored = 0
            store.watching { step in
                guard step == "merge", stored < 3_000 else { return }
                for _ in 0..<between {
                    let input = event("new\(stored)", ts: ForgetLab.now + 5, text: "later \(stored) " + (0..<30).map { "plain\(stored * 30 + $0)" }.joined(separator: " "), bundle: "dev.later")
                    do { XCTAssertTrue(try agent.insertCapturedEvent(input, content: captured(input))) } catch { XCTFail("\(error)") }
                    stored += 1
                }
            }
            // One row: then the merge has two parts, the large one and what was just deleted.
            XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 1)
            XCTAssertEqual(try lab.left(), [:], "\(between) captures between two steps")
            XCTAssertNil(try soundness(lab.file))
            XCTAssertEqual(try store.capturedCount(app: "dev.later", start: 0, end: .max), stored)
        }
    }

    /// A capture stored while the Forget runs is new, whatever its time and app, and stays.
    func testCapturesDuringAForgetStay() throws {
        let dir = try temporaryBeforeConsent(self), lab = try ForgetLab(dir, rows: 4_000, every: 2, words: 200)
        let store = try EventStore(directory: dir), agent = try EventStore(directory: dir)
        var stored: [String] = [], steps: Set<String> = []
        store.watching { step in
            steps.insert(step)
            guard stored.count < 400 else { return }
            let input = event("new\(stored.count)", ts: ForgetLab.now, text: "later \(stored.count)", bundle: "dev.later")
            do { XCTAssertTrue(try agent.insertCapturedEvent(input, content: captured(input))); stored.append(input.id) } catch { XCTFail("\(step): \(error)") }
        }
        XCTAssertEqual(try store.forgetRange(start: ForgetLab.now, end: ForgetLab.now), 2_000)
        XCTAssertEqual(steps, ["record", "copies", "delete", "merge", "clear", "replace", "done"])
        XCTAssertTrue(try agent.eventIDs().isSuperset(of: stored))
        XCTAssertGreaterThan(stored.count, 10)
        XCTAssertEqual(try lab.left(), [:])
        XCTAssertNil(try soundness(lab.file))
    }
}

extension ForgetLab {
    /// Every file's name, inode, time and size.
    static func state(of directory: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted().compactMap { name in
            var info = stat()
            guard name != "snapshot.lock", !name.hasSuffix("-shm"), lstat(directory.path + "/" + name, &info) == 0 else { return nil }
            return "\(name) \(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }
    }
}
