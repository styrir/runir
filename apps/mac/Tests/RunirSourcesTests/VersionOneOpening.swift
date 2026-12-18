import CSQLite
import Darwin
import Foundation
@testable import RunirSources

/// The existing-store path through the two version checks at 8e0fa77.
/// Keep it independent of today's schema and gate. Only invented, valid
/// stores of this family are passed in. The two errors tell which check ran.
final class VersionOneOpening {
    enum Refusal: Error { case header, log }
    private let database: OpaquePointer

    init(_ directory: URL) throws {
        let folder = directory.path, path = folder + "/activity.sqlite"
        try StoreFile.checkFolder(folder)
        let turn = try OpeningLock(folder: folder)
        defer { turn.release() }

        // StoreFile.checkHeader, with the old application id and supported version.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var header = [UInt8](repeating: 0, count: 100)
        let length = read(descriptor, &header, header.count)
        close(descriptor)
        guard length == 100,
              header.starts(with: Array("SQLite format 3\0".utf8)) else { throw ActivityStoreError.notAnActivityStore }
        func number(at offset: Int) -> Int {
            Int(Int32(bitPattern: header[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        }
        guard number(at: 68) == 0x526E_E7F7, number(at: 60) >= 1 else { throw ActivityStoreError.notAnActivityStore }
        guard number(at: 60) <= 1 else { throw Refusal.header }

        let store = StoreFile(path: path)
        let checked = try store.inspect(readingIndex: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        var values = URLResourceValues(), url = directory
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)

        // The old SQLiteConnection predates the gate. Use the same bundled
        // calls directly so a successful opening really is an idle old writer.
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, TemporaryFiles.layer)
        guard code == SQLITE_OK, let db = handle else {
            sqlite3_close_v2(handle)
            throw ActivityStoreError.database(code: code)
        }
        database = db
        sqlite3_extended_result_codes(db, 1)
        sqlite3_busy_timeout(db, 5000)
        try check(bundled_sqlite_keep_log(db))
        try check(SearchTerm.addFunction(to: db))
        guard try store.inspect() == checked else { throw ActivityStoreError.notAnActivityStore }
        try execute("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;")
        guard try scalar("PRAGMA journal_mode=WAL") == "wal" else { throw ActivityStoreError.unsupportedVolume }

        do { try Self.migrate(self, [StoreSchema.migrations[0]]) }
        catch ActivityStoreError.newerSchema { throw Refusal.log }
    }

    deinit { sqlite3_close_v2(database) }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw ActivityStoreError.database(code: code) }
    }

    private func execute(_ sql: String) throws { try check(sqlite3_exec(database, sql, nil, nil, nil)) }

    private func integer(_ sql: String) throws -> Int64 { Int64(try scalar(sql)) ?? 0 }

    private func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            _ = try integer("SELECT count(*) FROM sqlite_schema")
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    // ActivityStore.migrate from 8e0fa77 with the fixture's connection type.
    private static func migrate(_ database: VersionOneOpening, _ migrations: [String]) throws {
        if try database.integer("PRAGMA user_version") == migrations.count { return }
        try database.transaction {
            // Read again: another process may have migrated while this one waited.
            let current = Int(try database.integer("PRAGMA user_version"))
            guard current >= 0 else { throw ActivityStoreError.invalidSchema(found: current) }
            guard current <= migrations.count else {
                throw ActivityStoreError.newerSchema(found: current, supported: migrations.count)
            }
            for step in migrations[current...] { try database.execute(step) }
            try database.execute("""
                PRAGMA application_id=\(StoreSchema.applicationID);
                PRAGMA user_version=\(migrations.count);
                """)
        }
    }

    private func scalar(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &statement, nil))
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            throw ActivityStoreError.database(code: sqlite3_errcode(database))
        }
        return String(cString: text)
    }
}
