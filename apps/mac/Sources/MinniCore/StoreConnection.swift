import CSQLite
import Foundation

/// What SQLite said, with its code, so that "in use" and "disk full" can be told apart.
struct SQLiteFailure: Error, CustomStringConvertible {
    let code: Int32
    let description: String
    var isBusy: Bool { code & 0xFF == SQLITE_BUSY }
}

/// A connection for upkeep of a store: Forget, expiry and clearing. It is never the one that captures are written
/// with, so a capture waits for one short turn at a time and not for the whole job.
///
/// Its temporary data stays in memory. SQLite would otherwise write deleted text to temporary files, whose
/// blocks on the disk nobody erases. Not thread-safe: one job uses it.
final class StoreConnection {
    let path: String
    private let handle: OpaquePointer
    private var prepared: [String: OpaquePointer] = [:]

    /// `keepsLog` is for a store that other programs use. A copy is closed without leaving a log beside it.
    convenience init(_ file: URL, keepsLog: Bool = true) throws {
        try self.init(file, name: file.path, SQLITE_OPEN_READWRITE)
        if keepsLog { bundled_sqlite_keep_log(handle) }
        try exec("PRAGMA temp_store=MEMORY; PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON")
        guard try int("PRAGMA temp_store") == 2, try int("PRAGMA secure_delete") == 1, try int("PRAGMA foreign_keys") == 1 else {
            throw SQLiteFailure(code: SQLITE_MISUSE, description: "The store's safety settings could not be set")
        }
    }

    /// Only reads a snapshot or copy. One without anything in a log `isAlone`: then no file appears beside it.
    convenience init(reading file: URL, isAlone: Bool) throws {
        try self.init(file, name: file.absoluteString + (isAlone ? "?immutable=1" : "?mode=ro"), SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        bundled_sqlite_leave_log(handle)
        try exec("PRAGMA temp_store=MEMORY")
    }

    private init(_ file: URL, name: String, _ flags: Int32) throws {
        path = file.path
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(name, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw SQLiteFailure(code: code, description: "Cannot open SQLite store")
        }
        self.handle = handle
        sqlite3_extended_result_codes(handle, 1)
        // Waiting is done in `turn`, which lets go of everything between its tries.
        sqlite3_busy_timeout(handle, 0)
        sqlite3_create_function_v2(handle, "is_on_site", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, values in
            func text(_ index: Int) -> String? { sqlite3_value_text(values![index]).map { String(cString: $0) } }
            sqlite3_result_int(context, EventStore.isOn(text(1) ?? "", url: text(0)) ? 1 : 0)
        }, nil, nil, nil)
    }

    deinit {
        for statement in prepared.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private var failure: SQLiteFailure { SQLiteFailure(code: sqlite3_extended_errcode(handle), description: String(cString: sqlite3_errmsg(handle))) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    /// Runs a statement and gives each row to `read`. The statement is kept for the next time.
    /// A row's pointers are only good inside `read`.
    func rows(_ sql: String, _ values: [Any?] = [], _ read: (OpaquePointer) throws -> Void) throws {
        let statement: OpaquePointer
        if let known = prepared.removeValue(forKey: sql) { statement = known }
        else {
            var made: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &made, nil) == SQLITE_OK, let made else { throw failure }
            statement = made
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if let other = prepared.updateValue(statement, forKey: sql) { sqlite3_finalize(other) }
        }
        let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let slot = Int32(index + 1)
            let code = switch value {
            case let value as String: sqlite3_bind_text(statement, slot, value, Int32(value.utf8.count), copied)
            case let value as Int64: sqlite3_bind_int64(statement, slot, value)
            case let value as Int: sqlite3_bind_int64(statement, slot, Int64(value))
            case let value as Double: sqlite3_bind_double(statement, slot, value)
            case let value as [UInt8]: value.isEmpty ? sqlite3_bind_zeroblob(statement, slot, 0) : sqlite3_bind_blob(statement, slot, value, Int32(value.count), copied)
            default: sqlite3_bind_null(statement, slot)
            }
            guard code == SQLITE_OK else { throw failure }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try read(statement)
            case SQLITE_DONE: return
            default: throw failure
            }
        }
    }

    /// Returns how many rows it changed, without those changed by triggers.
    @discardableResult func run(_ sql: String, _ values: [Any?] = []) throws -> Int {
        try rows(sql, values) { _ in }
        return Int(sqlite3_changes(handle))
    }
    func int(_ sql: String, _ values: [Any?] = []) throws -> Int64 {
        var result: Int64 = 0
        try rows(sql, values) { result = sqlite3_column_int64($0, 0) }
        return result
    }
    func text(_ sql: String, _ values: [Any?] = []) throws -> String? {
        var result: String?
        try rows(sql, values) { result = sqlite3_column_text($0, 0).map { String(cString: $0) } }
        return result
    }
    func hasTable(_ name: String) throws -> Bool { try int("SELECT count(*) FROM sqlite_schema WHERE type='table' AND name=?", [name]) > 0 }
    var totalChanges: Int64 { sqlite3_total_changes64(handle) }

    /// One write transaction: all of `work` is stored, or nothing. While another writer has its turn this tries
    /// again for up to `patience` seconds and then throws.
    func turn<T>(patience: TimeInterval, _ work: () throws -> T) throws -> T {
        let deadline = Date().addingTimeInterval(patience)
        while true {
            do { try exec("BEGIN IMMEDIATE"); break }
            catch let error as SQLiteFailure where error.isBusy && Date() < deadline { usleep(5_000) }
        }
        do {
            let result = try work()
            try exec("COMMIT")
            return result
        } catch {
            if sqlite3_get_autocommit(handle) == 0 { try? exec("ROLLBACK") }
            throw error
        }
    }

    /// Reads that all see the same moment.
    func reading<T>(_ work: () throws -> T) throws -> T {
        try exec("BEGIN")
        defer { try? exec("ROLLBACK") }
        return try work()
    }

    /// Starts a read that sees the store as it is now, until `endReading`. Ends one that is under way.
    func startReading() throws {
        endReading()
        try exec("BEGIN; SELECT count(*) FROM sqlite_schema")
    }
    func endReading() { if sqlite3_get_autocommit(handle) == 0 { try? exec("ROLLBACK") } }
    /// How far the log goes that the current read sees. nil if nothing was ever written to it.
    var logExtent: WriteAheadLog.Extent? { WriteAheadLog.extent(of: handle) }

    /// Moves the log into the store as far as readers allow, beside any writer. True if that was all of it.
    func copyLog() throws -> Bool {
        var frames: Int32 = -1, copied: Int32 = -1
        let code = sqlite3_wal_checkpoint_v2(handle, "main", SQLITE_CHECKPOINT_PASSIVE, &frames, &copied)
        guard code == SQLITE_OK || code & 0xFF == SQLITE_BUSY else { throw failure }
        return code == SQLITE_OK && frames == copied
    }

    /// The size of the log on the disk. Looking it up opens nothing.
    var logSize: Int64 {
        var info = stat()
        return lstat(path + "-wal", &info) == 0 ? info.st_size : 0
    }

    /// Moves what it can from the log into the store, then empties the log. False if someone is still reading
    /// from it. Never waits, and keeps writers out only for the second part.
    func emptyLog() throws -> Bool {
        // On a connection that has not read yet, SQLite does nothing and says that it went well.
        _ = try int("SELECT count(*) FROM sqlite_schema")
        _ = sqlite3_wal_checkpoint_v2(handle, "main", SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        var left: Int32 = -1, copied: Int32 = -1
        let code = sqlite3_wal_checkpoint_v2(handle, "main", SQLITE_CHECKPOINT_TRUNCATE, &left, &copied)
        if code & 0xFF == SQLITE_BUSY || code & 0xFF == SQLITE_LOCKED { return false }
        guard code == SQLITE_OK else { throw failure }
        // Both are 0 after the log was cut to nothing, and -1 if there was none to cut.
        guard left == 0, copied == 0 else { throw SQLiteFailure(code: SQLITE_MISUSE, description: "The store's log could not be emptied") }
        return true
    }
}
