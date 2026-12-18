import CPageLayout
import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// The bytes that Forget may clear are the ones SQLite's file format calls unused. The second opinion is SQLite's own
/// walk over its pages, the `dbstat` table.
final class PageLayoutTests: XCTestCase {
    /// A store as ordinary use leaves it: captures of every length, long titles, expiry, a Forget, and more captures.
    private func usedStore(_ round: Int, pageSize: Int) throws -> URL {
        let dir = try temporaryBeforeConsent(self), file = dir.appendingPathComponent("minni.sqlite")
        try OtherProcess(database: file, onSystemLibrary: true).run("PRAGMA page_size=\(pageSize); PRAGMA journal_mode=WAL")
        _ = try EventStore(directory: dir)
        let agent = try OtherProcess(database: file, onSystemLibrary: true)
        for (part, first) in [1, 1_501, 3_001].enumerated() {
            for at in stride(from: first, to: first + 1_500, by: 500) {
                try agent.run("""
                    WITH RECURSIVE n(i) AS (VALUES(\(at)) UNION ALL SELECT i+1 FROM n WHERE i<\(at + 499))
                    INSERT INTO events SELECT 'e'||i, i, 'App '||(i%9), 'dev.app'||(i%9),
                      CASE WHEN i%31=0 THEN replace(hex(zeroblob(400+i%700)),'00','long title ') ELSE 'Window '||(i%77) END,
                      CASE WHEN i%3 THEN 'https://site'||(i%40)||'.example/'||i END, 'clipboard',
                      'words '||i||replace(hex(zeroblob((i*\(7919 + round))%\(part == 1 ? 1500 : 90))),'00',' w'||(i%613)), 'h'||i, 'minni', '[]', i FROM n
                    """)
            }
            try agent.run("DELETE FROM events WHERE rowid<\(first + 200)")
            try agent.run("DELETE FROM events WHERE bundle_id='dev.app\(part)'")
        }
        try agent.run("PRAGMA wal_checkpoint(TRUNCATE)")
        return file
    }

    func testTheParserAgreesWithSQLiteOnEveryPage() throws {
        for (round, pageSize) in [4096, 4096, 1024, 16384, 65536].enumerated() {
            let file = try usedStore(round, pageSize: pageSize), bytes = try Data(contentsOf: file)
            var db: OpaquePointer?, statement: OpaquePointer?
            XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
            defer { sqlite3_finalize(statement); sqlite3_close(db) }
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT pageno,pagetype,unused,ncell FROM dbstat", -1, &statement, nil), SQLITE_OK)
            var pages = 0, long = 0, stale = 0
            var cleared = [UInt8](repeating: 0, count: pageSize), entries = [page_long_entry](repeating: page_long_entry(), count: pageSize / 4)
            while sqlite3_step(statement) == SQLITE_ROW {
                guard String(cString: sqlite3_column_text(statement, 1)) != "overflow" else { continue }
                let number = Int(sqlite3_column_int(statement, 0)), page = [UInt8](bytes[(number - 1) * pageSize..<number * pageSize])
                var usage = page_usage()
                let count = page_clear(page, UInt32(number), UInt32(pageSize), &cleared, &entries, &usage)
                guard count >= 0 else { return XCTFail("page \(number) of \(pageSize) bytes was not read") }
                // SQLite counts the four bytes at the start of each free block as unused.
                XCTAssertEqual(usage.unused + 4 * usage.blocks, sqlite3_column_int(statement, 2), "page \(number)")
                XCTAssertEqual(page_is_only_cleared(page, cleared, UInt32(number), UInt32(pageSize)), 1)
                pages += 1; long += Int(count); stale += Int(usage.stale)
            }
            XCTAssertGreaterThan(pages, 50)
            if pageSize <= 4096 { XCTAssertGreaterThan(long, 0, "no row went on to another page") }
            XCTAssertGreaterThan(stale, 0, "nothing to clear")
        }
    }

    /// Anything that does not add up exactly is left alone.
    func testAPageThatDoesNotAddUpIsRefused() {
        var page = [UInt8](repeating: 0, count: 4096)
        // A table page with two rows, at 0x0ff4 and 0x0fdc, of 10 and 20 bytes, and a fragment of 2 bytes between them.
        func put(_ at: Int, _ bytes: [UInt8]) { page.replaceSubrange(at..<at + bytes.count, with: bytes) }
        put(4084, [10, 1] + Array(repeating: 7, count: 10)); put(4060, [20, 2] + Array(repeating: 8, count: 20))
        put(0, [13, 0, 0, 0, 2, 0x0f, 0xdc, 2, 0x0f, 0xf4, 0x0f, 0xdc])
        put(2000, Array("left over".utf8))
        func read(_ page: [UInt8]) -> (Int32, [UInt8]) {
            var cleared = [UInt8](repeating: 0, count: 4096), entries = [page_long_entry](repeating: page_long_entry(), count: 1024), usage = page_usage()
            return (page_clear(page, 2, 4096, &cleared, &entries, &usage), cleared)
        }
        let (count, cleared) = read(page)
        XCTAssertEqual(count, 0)
        var expected = page; expected.replaceSubrange(2000..<2009, with: repeatElement(0, count: 9))
        XCTAssertEqual(cleared, expected)
        // One byte at a time, in what says where things are.
        let damage: [(String, Int, UInt8)] = [("type", 0, 7), ("free block", 2, 9), ("number of rows", 4, 3), ("start of the rows", 6, 0), ("fragments", 7, 1),
                                              ("place of a row", 9, 0xf8), ("length of a row", 4084, 12), ("rows overlap", 11, 0xf4)]
        for (what, at, value) in damage {
            var bad = page; bad[at] = value
            XCTAssertEqual(read(bad).0, -1, what)
            XCTAssertEqual(page_is_only_cleared(bad, bad, 2, 4096), 0, what)
        }
        // And a change to anything in use is noticed.
        for at in [4060, 4083, 4095, 8, 3] {
            var changed = cleared; changed[at] &+= 1
            XCTAssertEqual(page_is_only_cleared(page, changed, 2, 4096), 0, "byte \(at)")
        }
        var filled = cleared; filled[2500] = 1
        XCTAssertEqual(page_is_only_cleared(page, filled, 2, 4096), 0)
    }
}
