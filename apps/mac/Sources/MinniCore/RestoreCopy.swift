import Foundation
import CSQLite

public struct RestoreCopyInfo: Sendable {
    public let name: String
    public let bytes: Int64
}

public enum RestoreCopy {
    enum Retraction: Codable, Equatable {
        case purge(now: Int64)
        case range(start: Int64, end: Int64, allSources: Bool)
        case app(value: String, start: Int64?, end: Int64?, allSources: Bool)
        case domain(domain: String, start: Int64?, end: Int64?, allSources: Bool)
        case clear(allSources: Bool)
    }
    private static func open(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw MinniError.database("Cannot open restore copy")
        }
        return db
    }

    private static func execute(_ sql: String, in db: OpaquePointer) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let detail = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(error)
            throw MinniError.database("Restore copy failed: \(detail)")
        }
    }

    private static func scalar(_ sql: String, in db: OpaquePointer) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MinniError.database("Restore-copy query failed")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            throw MinniError.database("Restore-copy query returned no value")
        }
        return String(cString: value)
    }

    private static func requireForeignKeys(_ db: OpaquePointer) throws {
        try execute("PRAGMA foreign_keys=ON", in: db)
        guard try scalar("PRAGMA foreign_keys", in: db) == "1" else {
            throw MinniError.database("Restore copy foreign keys could not be enabled")
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA foreign_key_check", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw MinniError.database("Restore copy foreign-key check failed") }
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw MinniError.database("Restore copy has a foreign-key violation")
        }
    }

    static func validate(_ file: URL) throws {
        let db = try open(file)
        defer { sqlite3_close(db) }
        try requireForeignKeys(db)
        guard try scalar("PRAGMA quick_check", in: db) == "ok" else {
            throw MinniError.database("Restore copy failed quick_check")
        }
    }

    /// Deletes what the request covers from a copy and clears it, in the same steps as the store itself. Without a
    /// request it only clears. Returns how many pages could not be confirmed. Nobody else uses a copy, so nothing
    /// is recorded in it: after a kill this starts again and finds less to do.
    static func apply(_ retraction: Retraction?, to file: URL) throws -> Int {
        let connection = try StoreConnection(file, keepsLog: false)
        guard try connection.text("PRAGMA journal_mode=WAL")?.lowercased() == "wal" else { throw MinniError.database("Restore copy is in use") }
        if let retraction {
            try retraction.recordEventHashes(in: connection, patience: 0)
            let touchedConversations = try retraction.touchedConversations(in: connection)
            try retraction.cleanTouchedConversationsBeforeMessageDelete(in: connection, rows: touchedConversations) {
                try shorten(connection)
            }
            for table in retraction.tables where try connection.hasTable(table) {
                let (condition, values) = retraction.condition(table)
                var rows: [Int64] = []
                try connection.rows("SELECT rowid FROM \(table) WHERE \(condition)", values) { rows.append(sqlite3_column_int64($0, 0)) }
                for start in stride(from: 0, to: rows.count, by: 1_000) {
                    try connection.turn(patience: 0) {
                        for row in rows[start..<min(start + 1_000, rows.count)] { try connection.run("DELETE FROM \(table) WHERE rowid=?", [row]) }
                    }
                    try shorten(connection)
                }
            }
            try connection.turn(patience: 0) {
                try retraction.recordForgottenRange(in: connection)
            }
        }
        var unclear = try StoreUpkeep.mergeSearch(connection, patience: 0) { try shorten(connection) }
        do {
            // The only connection there is, so it is the clearing's own.
            unclear += try PageClearing(connection).run(patience: 0, isAlone: true, between: { try shorten(connection) }).unclear
        } catch let error where error is PageClearing.Refusal || error is PageClearing.Mismatch { unclear += 1 }
        guard try connection.emptyLog() else { throw MinniError.database("Restore copy log is in use") }
        guard try connection.text("PRAGMA quick_check") == "ok" else { throw MinniError.database("Restore copy failed quick_check after forget") }
        guard try connection.text("SELECT 1 FROM pragma_foreign_key_check") == nil else { throw MinniError.database("Restore copy has a foreign-key violation") }
        return unclear
    }

    private static func shorten(_ connection: StoreConnection) throws {
        guard connection.logSize > StoreUpkeep.logLimit, try !connection.emptyLog(), connection.logSize > StoreUpkeep.logCap else { return }
        throw MinniError.database("Restore copy log is in use")
    }

    public static func list(directory: URL) throws -> [RestoreCopyInfo] {
        let manager = FileManager.default
        return try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { validName($0.lastPathComponent) }
            .map { folder in
                let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw MinniError.database("Invalid restore-copy folder")
                }
                let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                let bytes = try files.reduce(Int64(0)) { total, file in
                    let value = try file.resourceValues(forKeys: [.fileSizeKey])
                    return total + Int64(value.fileSize ?? 0)
                }
                return RestoreCopyInfo(name: folder.lastPathComponent, bytes: bytes)
            }.sorted { $0.name > $1.name }
    }

    public static func discard(_ name: String, directory: URL) throws {
        guard validName(name) else { throw MinniError.invalid("Invalid restore-copy name") }
        let lease = try StoreLease(directory: directory, exclusive: true)
        _ = lease
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw MinniError.invalid("Restore copy not found")
        }
        let allowed = Set(["minni.sqlite", "minni.sqlite-wal", "minni.sqlite-shm", "minni.sqlite-journal"])
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            guard allowed.contains(file.lastPathComponent),
                  try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw MinniError.invalid("Unexpected file in restore copy")
            }
        }
        try FileManager.default.removeItem(at: folder)
    }

    private static func validName(_ name: String) -> Bool {
        name.range(of: #"^pre-restore-[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }
}
