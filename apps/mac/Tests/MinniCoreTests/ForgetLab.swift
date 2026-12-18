import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// A store with invented rows to keep and to forget, as a capture agent on the library of macOS leaves it: its
/// defaults, commits of every size, expiry, and free pages that still hold what was on them.
///
/// Every forgotten word is different and ends in `needle`. The search index shortens words by what they share with
/// the one before, which is their beginning, so the needle stays whole wherever a forgotten word does.
struct ForgetLab {
    static let needle = "xqvgone"
    static let now: Int64 = 1_800_000_000_000
    let directory: URL
    var file: URL { directory.appendingPathComponent("minni.sqlite") }

    /// Of every `every` rows one is to be forgotten, or with `keep` one is to be kept. `words` is how many a row has at most.
    init(_ directory: URL, rows: Int, every: Int, keep: Bool = false, words: Int, batch: Int = 250) throws {
        self.directory = directory
        do { _ = try EventStore(directory: directory) }
        let old = try OtherProcess(database: file, onSystemLibrary: true)
        try old.run("PRAGMA foreign_keys=ON; PRAGMA cache_size=-65536")
        var first = 1
        while first <= rows {
            let last = min(rows, first + batch - 1)
            try old.run(Self.insert(first...last, gone: keep ? "i%\(every)<>0" : "i%\(every)=0", words: words))
            // Rows that went the ordinary way, in between.
            if first > batch { try old.run("DELETE FROM events WHERE rowid IN (SELECT rowid FROM events WHERE id GLOB 'k*' AND rowid BETWEEN \(first - batch) AND \(first - 1) LIMIT \(batch / 50))") }
            first = last + 1
        }
        try old.run("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    static func insert(_ rows: ClosedRange<Int>, gone: String, words: Int) -> String {
        func text(_ tail: String, _ count: String) -> String {
            "(WITH RECURSIVE w(k) AS (VALUES(1) UNION ALL SELECT k+1 FROM w WHERE k<\(count)) SELECT group_concat(printf('%06x',abs(random())%16777216)||'\(tail)',' ') FROM w)"
        }
        return """
            WITH RECURSIVE n(i) AS (VALUES(\(rows.lowerBound)) UNION ALL SELECT i+1 FROM n WHERE i<\(rows.upperBound)),
            r AS (SELECT i, \(gone) AS gone, CASE WHEN i%9=0 THEN \(words) ELSE 5+(i*7919)%max(6,\(words)/4) END AS len FROM n)
            INSERT INTO events SELECT (CASE WHEN gone THEN 'g' ELSE 'k' END)||i, CASE WHEN gone THEN \(now) ELSE \(now) - 1000 - i END,
              CASE WHEN gone THEN 'Efxqvgone' ELSE 'Keptapp'||(i%7) END, CASE WHEN gone THEN 'dev.ghxqvgone' ELSE 'dev.kept'||(i%7) END,
              CASE WHEN gone THEN printf('%06x',abs(random())%16777216)||'xqvgone title'||CASE WHEN i%5=0 THEN ' '||\(text("xqvgone", "120")) ELSE '' END ELSE 'Kept window '||(i%90) END,
              CASE WHEN gone THEN 'https://'||printf('%06x',abs(random())%16777216)||'.cdxqvgone.example/p'||i ELSE 'https://kept.example/p'||i END,
              'clipboard', CASE WHEN gone THEN \(text("xqvgone", "r.len")) ELSE \(text("kept", "r.len")) END,
              CASE WHEN gone THEN 'h'||i||'xqvgone' ELSE 'h'||i END, 'minni', '[]', \(now)+i FROM r
            """
    }

    /// How often the needle is in each file of the store's folder, whatever its name, in any spelling. Read from
    /// clones, because closing one of SQLite's files here would drop this process's locks on it.
    func left() throws -> [String: Int] { try Self.count(Self.needle, under: directory) }

    static func count(_ needle: String, under directory: URL) throws -> [String: Int] {
        let clone = directory.deletingLastPathComponent().appendingPathComponent("clone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: clone) }
        var found: [String: Int] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
            let file = directory.appendingPathComponent(name)
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { continue }
            try? FileManager.default.removeItem(at: clone)
            // A log can be gone by now.
            guard clonefile(file.path, clone.path, 0) == 0 else { continue }
            let bytes = try Data(contentsOf: clone, options: .alwaysMapped)
            let count = bytes.withUnsafeBytes { occurrences(of: Array(needle.utf8), in: $0) }
            if count > 0 { found[name] = count }
        }
        return found
    }

    /// Ignores case: the search index folds it. The needle must be letters.
    private static func occurrences(of needle: [UInt8], in bytes: UnsafeRawBufferPointer) -> Int {
        var count = 0
        // The rarest letter's two spellings lead to the candidates.
        for lead in [needle[1], needle[1] & 0xdf] {
            var at = 0
            while at < bytes.count, let hit = memchr(bytes.baseAddress! + at, Int32(lead), bytes.count - at) {
                let place = bytes.baseAddress!.distance(to: UnsafeRawPointer(hit))
                at = place + 1
                guard place >= 1, place - 1 + needle.count <= bytes.count else { continue }
                if needle.indices.allSatisfy({ bytes[place - 1 + $0] | 0x20 == needle[$0] }) { count += 1 }
            }
        }
        return count
    }

    /// The rows that stay, as text.
    static func keptRows(_ file: URL) throws -> String {
        let connection = try StoreConnection(file)
        return try connection.text("SELECT count(*)||':'||group_concat(id||ts_ms||app||bundle_id||window_title||url||text||text_hash,'|') FROM (SELECT * FROM events WHERE id GLOB 'k*' ORDER BY rowid)") ?? ""
    }
}
