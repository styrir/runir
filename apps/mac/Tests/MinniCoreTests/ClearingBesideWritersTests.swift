import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// The clearing goes through the pages once, upward, while others write. Nothing that still holds old text may get behind it.
final class ClearingBesideWritersTests: XCTestCase {
    private func big4(_ bytes: [UInt8], _ at: Int) -> UInt32 { bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    private func page(_ connection: StoreConnection, _ number: UInt32) throws -> [UInt8] {
        var bytes: [UInt8] = []
        try connection.rows("SELECT data FROM sqlite_dbpage WHERE pgno=?", [Int64(number)]) {
            bytes = Array(UnsafeRawBufferPointer(start: sqlite3_column_blob($0, 0), count: Int(sqlite3_column_bytes($0, 0))))
        }
        return bytes
    }

    /// The review's case. SQLite hands out an index page of the free list, once it lists nothing, with what was on it. A
    /// capture whose row starts behind the clearing takes such a page ahead of it for the end of the row.
    func testALongRowStoredDuringTheClearingDoesNotKeepOldTextAtItsEnd() throws {
        let dir = try temporaryBeforeConsent(self), now = Clock.milliseconds(), file = dir.appendingPathComponent("minni.sqlite")
        do { _ = try EventStore(directory: dir) }
        // Few different words, so that the index of the older build does not need the freed page at once.
        let text = (0..<400).map { String(format: "%04x", ($0 % 30) * 7_919 % 65_536) + ForgetLab.needle }.joined(separator: " ").prefix(4_400)
        let old = try OtherProcess(database: file, onSystemLibrary: true)
        try old.run("""
            INSERT INTO events VALUES('keep',\(now),'Keptapp','dev.kept','W',NULL,'ax','ordinary kettle','h1','minni','[]',\(now));
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<600000)
              INSERT INTO access_log(ts_ms,consumer_id,tool,start_ms,end_ms,result_count,withheld_count) SELECT \(now)-i,'example-recall','search',0,1,1,0 FROM n;
            INSERT INTO events VALUES('g2',\(now),'Goneapp','dev.gone','W',NULL,'ax','\(text)','hg','minni','[]',\(now));
            INSERT INTO events VALUES('g1',\(now - 40 * 86_400_000),'Goneapp','dev.gone','W',NULL,'ax','\(text)','hg','minni','[]',\(now));
            DELETE FROM events WHERE source='minni' AND ts_ms < \(now - 30 * 86_400_000);
            PRAGMA wal_checkpoint(TRUNCATE)
            """)
        let look = try StoreConnection(file), trunk = big4(try page(look, 1), 32)
        let root = try look.int("SELECT rootpage FROM sqlite_schema WHERE name='events'")
        XCTAssertNotEqual(trunk, 0, "the freed page was used again at once; nothing to test")
        XCTAssertTrue(String(decoding: try page(look, trunk), as: UTF8.self).contains(ForgetLab.needle), "the free page keeps the text")

        let store = try EventStore(directory: dir)
        var stored = 0, places: [Int64] = []
        store.watching { step in
            guard step == "clear", stored < 4, let at = try? look.int("SELECT page FROM cleanup WHERE step='clear'"), at > root, at <= Int64(trunk) else { return }
            // Ordinary captures, long enough to go on on one more page.
            while stored < 4, let free = try? look.int("PRAGMA freelist_count"), free > 0 || stored < 2 {
                let input = event("live\(stored)", ts: Clock.milliseconds(), text: String((0..<1_000).map { _ in "kettle\(stored)" }.joined(separator: " ").prefix(4_100)))
                do { XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input))) } catch { return XCTFail("\(error)") }
                stored += 1
                places.append(at)
            }
        }
        XCTAssertEqual(try store.forgetApp("dev.gone"), 1)
        XCTAssertGreaterThan(stored, 0, "no capture came in time")
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "captures at \(places), free page \(trunk)")
        XCTAssertNil(try soundness(file))
    }

    /// Writes the needle into the gap of every page of a table or index and after the end of every long row.
    private func soil(_ file: URL) throws -> Int {
        let connection = try StoreConnection(file), needle = Array(ForgetLab.needle.utf8)
        var pages: [(UInt32, String, Int)] = [], soiled = 0
        try connection.rows("SELECT pageno,pagetype,payload FROM dbstat") {
            pages.append((UInt32(sqlite3_column_int64($0, 0)), String(cString: sqlite3_column_text($0, 1)), Int(sqlite3_column_int64($0, 2))))
        }
        try connection.turn(patience: 1) {
            for (number, kind, payload) in pages {
                var bytes = try page(connection, number), range: Range<Int>
                if kind == "overflow" {
                    guard big4(bytes, 0) == 0 else { continue }
                    range = 4 + payload..<bytes.count
                } else {
                    let start = number == 1 ? 100 : 0, interior = [2, 5].contains(bytes[start])
                    let cells = Int(bytes[start + 3]) << 8 | Int(bytes[start + 4]), content = Int(bytes[start + 5]) << 8 | Int(bytes[start + 6])
                    range = start + (interior ? 12 : 8) + 2 * cells..<content
                }
                guard range.count >= needle.count else { continue }
                for (index, at) in range.enumerated() where index < range.count / needle.count * needle.count { bytes[at] = needle[index % needle.count] }
                try connection.run("UPDATE sqlite_dbpage SET data=? WHERE pgno=?", [bytes, Int64(number)])
                soiled += 1
            }
        }
        XCTAssertTrue(try connection.emptyLog())
        return soiled
    }

    /// When SQLite balances a tree it numbers the pages anew, lowest first, and it moves rows to other pages. So what was on
    /// a page ahead of the clearing can be behind it after any capture, with everything in its unused parts. Here every
    /// page has old text in those, the clearing takes tiny steps, and rows come and go at random places between them.
    func testPagesThatOtherWritersRearrangeAreLookedAtAgain() throws {
        for onSystemLibrary in [false, true] {
            let dir = try temporary(self), file = dir.appendingPathComponent("rearranged.sqlite")
            // Made here, because the tool of macOS keeps reserved space in the stores it makes.
            FileManager.default.createFile(atPath: file.path, contents: nil)
            try StoreConnection(file).exec("PRAGMA journal_mode=WAL; CREATE TABLE live(id TEXT PRIMARY KEY, body TEXT, title TEXT); CREATE INDEX live_title ON live(title, id)")
            // Either library, with the settings that each one's agent has.
            let agent = try OtherProcess(database: file, onSystemLibrary: onSystemLibrary)
            func add(_ count: Int) -> String {
                """
                WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<\(count)) INSERT INTO live
                  SELECT lower(hex(randomblob(16))), hex(randomblob(CASE abs(random())%9 WHEN 0 THEN 900 WHEN 1 THEN 2600 ELSE 40 END)),
                         'title '||hex(randomblob(CASE abs(random())%12 WHEN 0 THEN 800 ELSE 20 END)) FROM n
                """
            }
            try agent.run("PRAGMA secure_delete=\(onSystemLibrary ? "FAST" : "ON")")
            try agent.run(add(4_000))
            try agent.run("DELETE FROM live WHERE rowid%5=0; PRAGMA wal_checkpoint(TRUNCATE)")
            XCTAssertGreaterThan(try soil(file), 1_000)
            XCTAssertNil(try soundness(file))

            let clearing = try PageClearing(StoreConnection(file))
            clearing.turnLength = 0
            var turns = 0
            let end = try clearing.run(between: {
                turns += 1
                try agent.run("BEGIN; DELETE FROM live WHERE rowid IN (SELECT rowid FROM live ORDER BY random() LIMIT 12); \(add(12)); COMMIT")
            })
            XCTAssertEqual(end.unclear, 0)
            XCTAssertGreaterThan(turns, 80)
            try agent.run("PRAGMA wal_checkpoint(TRUNCATE)")
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "after \(turns) turns, system library \(onSystemLibrary)")
            XCTAssertNil(try soundness(file))
        }
    }
}
