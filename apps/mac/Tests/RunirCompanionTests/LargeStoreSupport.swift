import Foundation
import MinniCore
import CSQLite
@testable import RunirCompanion
@testable import RunirSources

/// A synthetic store of `count` events of about 1 KB each: `target` of them belong to one app and one site.
func makeLargeStore(count: Int, appEvents: Int) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("large-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let config = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: [], areasRoot: nil, ownerEmails: [], obsidianVaultRoots: [], appDecisions: [:])
    try JSONEncoder().encode(config).write(to: url.appendingPathComponent("config.json"))
    _ = try EventStore(directory: url)
    var db: OpaquePointer?
    guard sqlite3_open_v2(url.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
    defer { sqlite3_close(db) }
    sqlite3_exec(db, "BEGIN", nil, nil, nil)
    let filler = String(repeating: "invented words for a synthetic page ", count: 28)   // about 1 KB
    let now = Clock.milliseconds()
    var statement: OpaquePointer?
    sqlite3_prepare_v2(db, "INSERT INTO events VALUES(?,?,?,?,?,?,'ax',?,?,'minni','[]',?)", -1, &statement, nil)
    for i in 0..<count {
        let target = i < appEvents
        let app = target ? "Target App" : "Other \(i % 40)"
        let bundle = target ? "dev.example.target" : "dev.example.other\(i % 40)"
        let page = "https://\(target ? "target.example" : "site\(i % 300).example")/p\(i)"
        let ts = now - Int64(count - i) * 30
        func bind(_ n: Int32, _ s: String) { sqlite3_bind_text(statement, n, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        bind(1, "e\(i)"); sqlite3_bind_int64(statement, 2, ts); bind(3, app); bind(4, bundle); bind(5, "Window"); bind(6, page)
        bind(7, "Invented text \(i) " + filler); bind(8, "h\(i)"); sqlite3_bind_int64(statement, 9, ts)
        sqlite3_step(statement); sqlite3_reset(statement)
    }
    sqlite3_finalize(statement)
    sqlite3_exec(db, "COMMIT", nil, nil, nil)
    return url
}


/// Every column of every record by its id, also of those that are hidden, to see what was kept and that it was not changed.
func everyRecord(in store: ActivityStore) throws -> [String: [String?]] {
    try store.reading { db in
        let columns = Int32(try db.integer("SELECT count(*) FROM pragma_table_info('records')"))
        let rows = try db.query("SELECT id, * FROM records") { row in (0...columns).map { row.text($0) } }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0]!, $0) })
    }
}
