import CSQLite
import CryptoKit
import Foundation
import XCTest
@testable import MinniCore

/// Other writers merge the search index too, a few pages at a time. If one of them has begun to merge what a Forget's own
/// merge made, the oldest part is only what it has written so far, the words early in the alphabet. The marks of the
/// later ones are in what it has not reached. All forgotten words here begin with `zz`, and all others with `aa`.
final class ForgetBesideMergesTests: XCTestCase {
    private static let now = Clock.milliseconds()
    private func capture(_ store: EventStore, _ id: String, app: String, text: String) throws {
        let input = event(id, ts: Clock.milliseconds(), text: text, app: app, bundle: app)
        XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input)))
    }

    /// An index that was once emptied, so that a Forget's first merge ends in the middle of the levels and keeps the marks.
    private func folder() throws -> (dir: URL, store: EventStore, file: URL) {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
        for index in 0..<200 { try capture(store, "old\(index)", app: "dev.history", text: "ordinary kettle number\(index) plain words here") }
        XCTAssertEqual(try store.forgetApp("dev.history"), 200)
        try capture(store, "kept1", app: "aakept", text: "aaordinary aakettle aateapot")
        try capture(store, "kept2", app: "aakept", text: "aaordinary aasaucer aateapot")
        let words = (0..<40).map { "zz\(100_000 + $0 * 7)\(ForgetLab.needle)" }.joined(separator: " ")
        try StoreConnection(file).exec("INSERT INTO events VALUES('secret',\(Self.now),'zzapp\(ForgetLab.needle)','dev.zzsecret','zzwindow\(ForgetLab.needle)',NULL,'ax','\(words)','hsecret','minni','[]',\(Self.now))")
        XCTAssertGreaterThan(try ForgetLab.count(ForgetLab.needle, under: dir).values.reduce(0, +), 40, "the test can see the words")
        return (dir, store, file)
    }

    private static func parts(_ file: URL) throws -> Set<StoreUpkeep.SearchPart> { try StoreUpkeep.searchParts("events_fts", StoreConnection(file)) }
    /// A merge of everything is over, and what it made is alone, above the lowest level.
    private static func isMerged(_ file: URL) throws -> Bool {
        let parts = try parts(file)
        return parts.count == 1 && parts.first!.level > 0
    }
    /// Stores rows in large transactions until FTS5 has begun to merge the oldest part with them and not finished.
    private final class HeavyWriter: @unchecked Sendable {
        let file: URL, connection: StoreConnection
        private var next = 1
        init(_ file: URL) throws { (self.file, connection) = (file, try StoreConnection(file)) }
        /// A hundred words out of fifty in each row: few words in very many rows.
        private func store(_ count: Int) throws {
            try connection.exec("""
                WITH RECURSIVE n(i) AS (VALUES(\(next)) UNION ALL SELECT i+1 FROM n WHERE i<\(next + count - 1))
                INSERT INTO events SELECT 'bulk'||i, \(now), 'aaapp', 'dev.bulk', 'aawindow', NULL, 'ax',
                  (WITH RECURSIVE w(k) AS (VALUES(1) UNION ALL SELECT k+1 FROM w WHERE k<100) SELECT group_concat('aa'||printf('%04d',(k*7+i)%50),' ') FROM w),
                  'hb'||i, 'minni', '[]', \(now) FROM n
                """)
            next += count
        }
        func beginMerge(deleting: Bool = false) throws {
            for count in [3_000, 3_000] + Array(repeating: 500, count: 12) {
                if try parts(file).contains(where: \.isMerging) { break }
                // Rows that this writer stored itself, some of each transaction.
                if deleting { try connection.exec("DELETE FROM events WHERE rowid IN (SELECT rowid FROM events WHERE id GLOB 'bulk*' ORDER BY rowid DESC LIMIT 400)") }
                try store(count)
            }
            // Once the index is large, FTS5 does not begin that by itself so soon. Any writer can ask for it.
            if try !parts(file).contains(where: \.isMerging) { try connection.exec("INSERT INTO events_fts(events_fts,rank) VALUES('merge',-4)") }
            XCTAssertTrue(try parts(file).contains(where: \.isMerging), "FTS5 left no merge unfinished; nothing is tested")
        }
    }

    /// Every row but the forgotten one.
    private static func rows(_ file: URL) throws -> String {
        var digest = SHA256()
        try StoreConnection(file).rows("SELECT rowid||quote(id)||ts_ms||quote(app)||quote(bundle_id)||quote(window_title)||quote(url)||kind||quote(text)||text_hash||source||flags||created_ms FROM events WHERE id<>'secret' ORDER BY rowid") { digest.update(data: Data(sqliteText($0).utf8)) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func sqliteText(_ row: OpaquePointer) -> String { String(cString: sqlite3_column_text(row, 0)) }

    /// Done and nothing left, or not confirmed and to be tried again. Never anything else.
    @discardableResult
    private func forget(_ store: EventStore, in dir: URL, _ what: String, line: UInt = #line) throws -> Bool {
        do {
            let removed = try store.forgetApp("dev.zzsecret")
            XCTAssertEqual(removed, 1, what, line: line)
        } catch {
            XCTAssertTrue("\(error)".contains("could not confirm") && "\(error)".contains("tries again later"), "\(what): \(error)", line: line)
            XCTAssertTrue(try store.hasPendingForget(), what, line: line)
            return false
        }
        XCTAssertFalse(try store.hasPendingForget(), what, line: line)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "\(what): done, and words are left", line: line)
        return true
    }

    func testWordsInAMergeThatAnotherWriterHasNotFinished() throws {
        let (dir, store, file) = try folder(), writer = try HeavyWriter(file)
        nonisolated(unsafe) var before: String?
        store.watching { step in
            guard step == "merge", before == nil, (try? Self.isMerged(file)) == true else { return }
            do { try writer.beginMerge(); before = try Self.rows(file) } catch { XCTFail("\(error)") }
        }
        XCTAssertTrue(try forget(store, in: dir, "one unfinished merge"))
        XCTAssertNotNil(before, "the Forget's merge never stood alone; nothing was tested")
        XCTAssertEqual(try Self.rows(file), before, "the rows that stay")
        XCTAssertEqual(try StoreConnection(file).int("SELECT count(*) FROM events WHERE id GLOB 'kept*'"), 2)
        XCTAssertNil(try soundness(file))
    }

    /// Killed in that state, twice, and then finished by the next writer.
    func testAKillWhileAnotherWritersMergeIsUnfinished() throws {
        let (dir, _, file) = try folder()
        let writer = try HeavyWriter(file)
        XCTAssertTrue(try Helper(["forget", dir.path, "dev.zzsecret", "step", "merge", "1"]).finish().wasKilled)
        XCTAssertTrue(try Self.isMerged(file))
        try writer.beginMerge()
        let before = try Self.rows(file)
        XCTAssertGreaterThan(try StoreUpkeep.searchMarks("events_fts", StoreConnection(file)), 40, "the marks are gone; nothing is tested")
        XCTAssertTrue(try Helper(["clean", dir.path, "step", "merge", "1"]).finish().wasKilled)
        XCTAssertGreaterThan(try ForgetLab.count(ForgetLab.needle, under: dir).values.reduce(0, +), 40)
        let store = try EventStore(directory: dir)
        try waitUntilFinished(store)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:])
        XCTAssertEqual(try Self.rows(file), before, "the rows that stay")
        XCTAssertNil(try soundness(file))
        XCTAssertEqual(try store.snapshots().map(\.verified), [true])
    }

    /// The other writer does it again after every merge of the Forget. If it only stores, the second merge has dropped the
    /// marks. If it deletes as well, there are always marks in the parts being merged, and whose they are cannot be told.
    func testAnotherWriterBeginsAMergeInEveryRound() throws {
        for deleting in [false, true] {
            let (dir, store, file) = try folder(), writer = try HeavyWriter(file)
            nonisolated(unsafe) var rounds = 0
            store.watching { step in
                guard step == "merge", (try? Self.isMerged(file)) == true else { return }
                rounds += 1
                do { try writer.beginMerge(deleting: deleting) } catch { XCTFail("\(error)") }
            }
            let isDone = try forget(store, in: dir, "deleting \(deleting)")
            print("ROUNDS deleting \(deleting): \(rounds), done \(isDone)")
            XCTAssertEqual(isDone, !deleting)
            XCTAssertLessThanOrEqual(rounds, 6)
            XCTAssertNil(try store.event(id: "secret"))
            // Once the other writer is at rest, the next try gets there.
            store.watching { _ in }
            if !isDone { try store.finishForget() }
            XCTAssertFalse(try store.hasPendingForget())
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:])
            XCTAssertNil(try soundness(file))
        }
    }

    /// Captures of every length from a second store, one after the other without a pause. `RUNIR_FORGET_BESIDE` sets how
    /// many Forgets.
    func testCapturesWithoutAPauseBesideTheMerge() throws {
        let trials = ProcessInfo.processInfo.environment["RUNIR_FORGET_BESIDE"].flatMap(Int.init) ?? 8
        var done = 0, stored = 0
        for trial in 0..<trials {
            let (dir, store, file) = try folder(), words = [40, 300, 1_200, 4_000][trial % 4], ended = DispatchSemaphore(value: 0)
            nonisolated(unsafe) let capturer = try EventStore(directory: dir)
            nonisolated(unsafe) var isOver = false, count = 0, turns = 0
            store.watching { if $0 == "merge" { turns += 1 } }
            DispatchQueue.global().async {
                while !isOver {
                    let text = (0..<words).map { "w\(String((count * 7_919 + $0 * 104_729) % 1_000_003, radix: 36))" }.joined(separator: " ")
                    let input = event("live\(count)", ts: Clock.milliseconds(), text: text, app: "aalive", bundle: "aalive")
                    if (try? capturer.insertCapturedEvent(input, content: captured(input))) == true { count += 1 }
                }
                ended.signal()
            }
            usleep(UInt32(trial % 5) * 3_000)
            let isDone = try forget(store, in: dir, "trial \(trial)")
            isOver = true
            ended.wait()
            if isDone { done += 1 }
            stored += count
            print("BESIDE trial \(trial): \(words) words, \(count) captures, \(turns) turns of the merge, done \(isDone)")
            XCTAssertNil(try soundness(file))
        }
        print("BESIDE: \(done) of \(trials) done, \(stored) captures beside them")
    }

    /// Another writer that starts the merge of everything anew after each turn: every step writes the same beginning again
    /// and gets no further.
    func testAMergeThatNeverEndsIsGivenUp() throws {
        let (dir, store, file) = try folder(), writer = try StoreConnection(file)
        try writer.exec(ForgetLab.insert(1...4_000, gone: "0", words: 400))
        XCTAssertGreaterThan(try StoreUpkeep.turnLimit(Self.parts(file)), 400 + 250)
        let limit = 20
        store.upkeep!.mergeTurns = limit
        nonisolated(unsafe) var turns = 0
        store.watching { step in
            guard step == "merge" else { return }
            turns += 1
            do { try writer.exec("INSERT INTO events SELECT 'more\(turns)',\(Self.now),'aaapp','dev.more','aawindow',NULL,'ax','aamore','hm','minni','[]',\(Self.now); INSERT INTO events_fts(events_fts,rank) VALUES('merge',-1)") } catch { XCTFail("\(error)") }
        }
        let start = Date()
        XCTAssertFalse(try forget(store, in: dir, "a merge without an end"))
        print("GIVEN UP after \(turns) turns of at most \(limit), \(Date().timeIntervalSince(start)) s")
        XCTAssertEqual(turns, limit)
        store.watching { _ in }
        store.upkeep!.mergeTurns = nil
        try store.finishForget()
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:])
    }
}
