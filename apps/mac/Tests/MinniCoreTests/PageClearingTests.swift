import CryptoKit
import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// Everything a store holds: every row of every table, every block of the search indexes and the schema.
/// Read by a program of its own, so that this process opens nothing.
func contentDigest(_ file: URL) throws -> String {
    var db: OpaquePointer?
    guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
    bundled_sqlite_leave_log(db)
    defer { sqlite3_close(db) }
    var digest = SHA256()
    func read(_ sql: String, _ row: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CocoaError(.fileReadCorruptFile) }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return }
            guard code == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
            row(statement)
        }
    }
    var tables: [(String, Bool)] = []
    try read("SELECT name,wr FROM pragma_table_list WHERE schema='main' AND type IN ('table','shadow') AND name NOT IN ('cleanup','pending_forget','sqlite_sequence') ORDER BY name") {
        tables.append((String(cString: sqlite3_column_text($0, 0)), sqlite3_column_int($0, 1) != 0))
    }
    for (table, hasNoRowid) in tables {
        digest.update(data: Data(table.utf8))
        try read("SELECT \(hasNoRowid ? "" : "rowid,")* FROM \"\(table)\"") { statement in
            for column in 0..<sqlite3_column_count(statement) {
                let type = sqlite3_column_type(statement, column), start = sqlite3_column_blob(statement, column), count = Int(sqlite3_column_bytes(statement, column))
                digest.update(data: Data("\(type):\(count):".utf8))
                if let start { digest.update(bufferPointer: UnsafeRawBufferPointer(start: start, count: count)) }
            }
        }
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
}

/// nil if SQLite's own checks pass, of the database and of every search index in it.
func soundness(_ file: URL) throws -> String? {
    let connection = try StoreConnection(file)
    guard try connection.text("PRAGMA integrity_check") == "ok" else { return try connection.text("PRAGMA integrity_check") }
    for table in snapshotFTS where try connection.hasTable(table) {
        do { try connection.exec("INSERT INTO \(table)(\(table),rank) VALUES('integrity-check',1)") } catch { return "\(table): \(error)" }
    }
    return nil
}

/// Clearing writes into the pages of the only copy of the store. These look at every row before and after.
final class PageClearingTests: XCTestCase {
    private func clear(_ file: URL) throws -> PageClearing.Progress {
        let connection = try StoreConnection(file), clearing = try PageClearing(connection)
        let end = try clearing.run()
        XCTAssertTrue(try connection.emptyLog())
        return end
    }
    /// Unused bytes that are not zero, and entries whose last page has some, by a walk of its own over the file.
    private func count(_ needle: String, in file: URL) throws -> Int {
        let clone = file.deletingLastPathComponent().appendingPathComponent("clone-\(UUID().uuidString)")
        XCTAssertEqual(clonefile(file.path, clone.path, 0), 0)
        defer { try? FileManager.default.removeItem(at: clone) }
        return try Data(contentsOf: clone).withUnsafeBytes { bytes in
            var found = 0, at = bytes.baseAddress!, left = bytes.count
            while let next = memmem(at, left, needle, needle.utf8.count) {
                found += 1
                let step = at.distance(to: UnsafeRawPointer(next)) + 1
                at += step; left -= step
            }
            return found
        }
    }

    /// The plan review's case. Rows are removed under the old default, which leaves their pages looking like pages of
    /// a table, with pointers to pages that new rows then take. Clearing that follows those wipes the new rows,
    /// and SQLite's integrity check still says "ok".
    func testAFreePageThatLooksLikeATableDoesNotCostALiveRow() throws {
        let file = try temporary(self).appendingPathComponent("look-alike.sqlite")
        let old = try OtherProcess(database: file, onSystemLibrary: true)
        try old.run("PRAGMA journal_mode=WAL; CREATE TABLE old(id INTEGER PRIMARY KEY, body BLOB); CREATE TABLE new(id INTEGER PRIMARY KEY, body BLOB)")
        // 4,300 bytes: part on the table's page, the rest on one page that it does not fill.
        try old.run("WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<400) INSERT INTO old SELECT i, substr(replace(hex(zeroblob(400)),'00','forgottentext'||i),1,4300) FROM n")
        try old.run("PRAGMA wal_checkpoint(TRUNCATE); DELETE FROM old WHERE id BETWEEN 1 AND 400; PRAGMA wal_checkpoint(TRUNCATE)")
        // 6,000 bytes: they fill a whole page that was free.
        for id in 1...40 { try old.run("INSERT INTO new SELECT \(id), CAST(substr(replace(hex(zeroblob(900)),'00','live\(id)row'),1,6000) AS BLOB)") }
        try old.run("PRAGMA wal_checkpoint(TRUNCATE)")
        let before = try contentDigest(file)
        XCTAssertGreaterThan(try count("forgottentext", in: file), 1_000, "nothing was left to clear")

        XCTAssertEqual(try clear(file).unclear, 0)
        XCTAssertEqual(try contentDigest(file), before, "a live row changed")
        XCTAssertNil(try soundness(file))
        XCTAssertEqual(try count("forgottentext", in: file), 0)
        // Again changes nothing.
        let connection = try StoreConnection(file), again = try PageClearing(connection)
        XCTAssertEqual(try again.run().unclear, 0)
        XCTAssertEqual(again.pagesChanged, 0)
    }

    /// Old text can also lie at the end of the last page of a long row, or of a long index entry, or of an entry of
    /// a table without row numbers. SQLite keeps what is on a page that is freed and used again in one transaction.
    func testTheEndsOfLongRowsAndIndexEntriesAreCleared() throws {
        let file = try temporary(self).appendingPathComponent("ends.sqlite")
        let old = try OtherProcess(database: file, onSystemLibrary: true)
        try old.run("""
            PRAGMA journal_mode=WAL; PRAGMA secure_delete=OFF;
            CREATE TABLE old(body TEXT); CREATE TABLE live(a TEXT, b INTEGER, c TEXT, d REAL, e BLOB); CREATE INDEX live_long ON live(c, b, d, e);
            CREATE TABLE keyed(k TEXT, n INTEGER, rest TEXT, PRIMARY KEY(n, k)) WITHOUT ROWID
            """)
        try old.run("WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<300) INSERT INTO old SELECT replace(hex(zeroblob(800)),'00','forgottentext') FROM n")
        for id in 1...25 {
            try old.run("""
                BEGIN; DELETE FROM old WHERE rowid<=\(id * 12);
                INSERT INTO live VALUES(substr(replace(hex(zeroblob(2000)),'00','body'),1,\(4_100 + id * 311)), \(id % 2 == 0 ? "NULL" : "-\(id * 70_000)"),
                  'title \(id) '||substr(replace(hex(zeroblob(900)),'00','long'),1,\(1_100 + id * 97)), \(id).25, x'00ff\(id + 10)');
                INSERT INTO keyed VALUES('key \(id) '||substr(replace(hex(zeroblob(600)),'00','long'),1,\(1_200 + id * 45)), \(id), 'rest');
                COMMIT
                """)
        }
        try old.run("PRAGMA wal_checkpoint(TRUNCATE)")
        let before = try contentDigest(file)
        XCTAssertEqual(try endsWithOldText(file), ["live", "live_long", "keyed"])
        XCTAssertEqual(try clear(file).unclear, 0)
        XCTAssertEqual(try endsWithOldText(file), [])
        XCTAssertEqual(try contentDigest(file), before)
        XCTAssertNil(try soundness(file))
        XCTAssertEqual(try count("forgotten", in: file), 0)
        XCTAssertEqual(try count("gottentext", in: file), 0)
    }

    /// The tables and indexes with a last overflow page that has text after its end. `dbstat` says how much it holds.
    private func endsWithOldText(_ file: URL) throws -> Set<String> {
        let connection = try StoreConnection(file)
        var found: Set<String> = []
        try connection.rows("""
            SELECT s.name FROM dbstat s JOIN sqlite_dbpage p ON p.pgno=s.pageno
            WHERE s.pagetype='overflow' AND substr(p.data,1,4)=x'00000000' AND instr(substr(p.data,5+s.payload),CAST('gotten' AS BLOB))>0
            """) { found.insert(String(cString: sqlite3_column_text($0, 0))) }
        return found
    }

    /// SQLite answers a checkpoint on a connection that has not read anything with "done", and does nothing.
    func testTheLogIsEmptyWhenAFreshConnectionSaysSo() throws {
        let file = try temporary(self).appendingPathComponent("log.sqlite").creatingEmpty()
        let writer = try StoreConnection(file)
        try writer.exec("PRAGMA journal_mode=WAL; CREATE TABLE a(x TEXT); INSERT INTO a VALUES('kept')")
        XCTAssertGreaterThan(writer.logSize, 0)
        XCTAssertTrue(try StoreConnection(file).emptyLog())
        XCTAssertEqual(writer.logSize, 0)
    }

    func testAPageThatDoesNotAddUpIsLeftAloneAndReported() throws {
        let file = try temporary(self).appendingPathComponent("odd.sqlite")
        do {
            let connection = try StoreConnection(file.creatingEmpty())
            try connection.exec("PRAGMA journal_mode=WAL; CREATE TABLE a(x TEXT); INSERT INTO a VALUES('kept')")
            // The header of the table's page, page 2, now counts a fragment that is not there.
            try connection.run("UPDATE sqlite_dbpage SET data=CAST(substr(data,1,7)||x'05'||substr(data,9) AS BLOB) WHERE pgno=2")
            XCTAssertTrue(try connection.emptyLog())
        }
        let before = try Data(contentsOf: file)
        XCTAssertEqual(try clear(file).unclear, 1)
        XCTAssertEqual(try Data(contentsOf: file)[4096...], before[4096...])
    }

    func testStoresLaidOutInAnotherWayAreRefusedUntouched() throws {
        let dir = try temporary(self)
        func make(_ name: String, _ setup: String, _ edit: String? = nil) throws -> URL {
            let file = dir.appendingPathComponent(name + ".sqlite").creatingEmpty()
            let connection = try StoreConnection(file, keepsLog: false)
            try connection.exec(setup + "; CREATE TABLE a(x TEXT); INSERT INTO a VALUES('kept'); DELETE FROM a")
            if let edit { try connection.exec(edit) }
            return file
        }
        let wal = "PRAGMA journal_mode=WAL"
        func header(_ at: Int, _ hex: String) -> String { "UPDATE sqlite_dbpage SET data=CAST(substr(data,1,\(at))||x'\(hex)'||substr(data,\(at + 1 + hex.count / 2)) AS BLOB) WHERE pgno=1" }
        for (file, reason) in [
            (try make("auto", "PRAGMA auto_vacuum=FULL; " + wal), "shrink by itself"),
            (try make("incremental", "PRAGMA auto_vacuum=INCREMENTAL; " + wal), "shrink by itself"),
            (try make("journal", "PRAGMA journal_mode=DELETE"), "no write-ahead log"),
            (try make("future", wal, header(72, "01")), "header"),
            (try make("format", wal, header(44, "00000009")), "header"),
        ] {
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try clear(file)) { XCTAssertTrue("\($0)".contains(reason) || $0 is SQLiteFailure, "\(reason): \($0)") }
            XCTAssertEqual(try Data(contentsOf: file), before, reason)
        }
    }

    /// Reserved space needs a program that can make it; the header byte is enough to be refused.
    func testReservedSpaceIsRefused() throws {
        let file = try temporary(self).appendingPathComponent("reserved.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        var reserve: Int32 = 16
        XCTAssertEqual(sqlite3_file_control(db, "main", SQLITE_FCNTL_RESERVE_BYTES, &reserve), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE a(x TEXT); INSERT INTO a VALUES('kept')", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertThrowsError(try clear(file)) { XCTAssertTrue("\($0)".contains("reserved"), "\($0)") }
    }
}

private extension URL {
    func creatingEmpty() -> URL { FileManager.default.createFile(atPath: path, contents: nil); return self }
}
