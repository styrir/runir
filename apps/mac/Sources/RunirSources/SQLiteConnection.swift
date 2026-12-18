import Foundation
import CSQLite

enum SQLiteValue {
    case text(String?)
    case integer(Int64?)
    case real(Double?)
}

/// A thin wrapper over one SQLite handle. Internal on purpose: nothing outside
/// this target can open a database or run SQL through it. Not thread-safe;
/// `ActivityStore` serialises access.
final class SQLiteConnection {
    /// Nil once closed.
    private var handle: OpaquePointer?
    private let isWriter: Bool
    var hidingCapture = false
    /// Prepared statements that are not in use, by their SQL.
    private var idle: [String: OpaquePointer] = [:]

    enum Access {
        case readWrite
        /// Uses the log and its index, makes them if they are missing, and never writes the main file.
        case readOnly
        /// Looks at the main file alone: takes no locks and creates nothing
        /// beside it, but misses what is still in the log. Only for a file
        /// nobody has open: while its log is being copied back it looks damaged.
        case mainFileOnly
        /// The store has a log and an index of it, as while an app has it open or after it ended abruptly. Reads the
        /// file and the log through the index, with SQLite's own locks, and writes nothing, the index included.
        case sharedLog
        /// A log without its index, as an abrupt end can leave it. Takes no locks and creates nothing; SQLite builds
        /// the index in memory. Only for a store nobody has open.
        case logOnly
    }

    /// `path` must already be resolved: a symbolic link anywhere in it is refused.
    init(path: String, access: Access, busyTimeoutMs: Int32) throws {
        isWriter = access == .readWrite
        var handle: OpaquePointer?
        var name = path, mode = SQLITE_OPEN_READONLY, layer: String?
        switch access {
        case .readWrite: (mode, layer) = (SQLITE_OPEN_READWRITE, TemporaryFiles.layer)
        case .readOnly: break
        case .mainFileOnly:
            name = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
            mode |= SQLITE_OPEN_URI
        case .sharedLog:
            name = URL(fileURLWithPath: path).absoluteString + "?mode=ro&readonly_shm=1"
            mode |= SQLITE_OPEN_URI
        case .logOnly:
            name = URL(fileURLWithPath: path).absoluteString + "?mode=ro&vfs=unix-none"
            mode |= SQLITE_OPEN_URI
        }
        let code = sqlite3_open_v2(name, &handle, mode | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX, layer)
        guard code == SQLITE_OK, let handle else {
            let extended = handle.map { sqlite3_extended_errcode($0) } ?? code
            sqlite3_close_v2(handle)
            throw ActivityStoreError.database(code: extended)
        }
        self.handle = handle
        sqlite3_extended_result_codes(handle, 1)
        sqlite3_busy_timeout(handle, busyTimeoutMs)
        if access == .sharedLog {
            let code = bundled_sqlite_no_checkpoint_on_close(handle)
            guard code == SQLITE_OK else { throw ActivityStoreError.database(code: code) }
        }
        let kept = access == .readWrite ? bundled_sqlite_keep_log(handle) : bundled_sqlite_leave_log(handle)
        guard kept == SQLITE_OK else { throw ActivityStoreError.database(code: kept) }
        let added = SearchTerm.addFunction(to: handle)
        guard added == SQLITE_OK else { throw ActivityStoreError.database(code: added) }
        if access == .logOnly {
            // Exclusive locking is what keeps the log's index in memory instead of in a file of its own, and
            // `unix-none` takes no real lock for it. The read has to start before anything else is asked.
            let code = sqlite3_exec(handle, "PRAGMA locking_mode=EXCLUSIVE; BEGIN; SELECT count(*) FROM sqlite_master", nil, nil, nil)
            guard code == SQLITE_OK else { sqlite3_close_v2(handle); self.handle = nil; throw ActivityStoreError.database(code: code) }
        }
    }

    deinit { close() }

    /// For when the moment of closing matters. Nothing may use it afterwards.
    func close() {
        for statement in idle.values { sqlite3_finalize(statement) }
        idle = [:]
        sqlite3_close_v2(handle)
        handle = nil
    }

    /// Connection settings only. A current store can open beside a writing step.
    /// `flushed` has every commit, and every copy of the log into the file, wait for the disk itself.
    func configureWriter(flushed: Bool = false) throws {
        try set("PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;")
        if flushed { try set("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA checkpoint_fullfsync=ON;") }
    }

    /// For settings of this connection, which need no gate because they write nothing.
    func set(_ settings: String) throws {
        let code = sqlite3_exec(handle, settings, nil, nil, nil)
        guard code == SQLITE_OK else { throw ActivityStoreError.database(code: code) }
    }

    /// Runs one or more statements that take no values.
    func execute(_ sql: String) throws {
        assert(!isWriter || WriterGate.writing, "Writing connection used outside the writer gate")
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw ActivityStoreError.database(code: code) }
    }

    @discardableResult
    func query<T>(_ sql: String, _ values: [SQLiteValue] = [], _ read: (SQLiteRow) throws -> T) throws -> [T] {
        assert(!isWriter || WriterGate.writing, "Writing connection used outside the writer gate")
        let statement = try idle.removeValue(forKey: sql) ?? prepare(sql)
        defer {
            // Reset so it holds no lock or snapshot, and clear so it holds no text.
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if let other = idle.updateValue(statement, forKey: sql) { sqlite3_finalize(other) }
        }
        for (index, value) in values.enumerated() {
            try bind(value, to: Int32(index + 1), of: statement)
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try read(SQLiteRow(statement: statement)))
            case SQLITE_DONE: return rows
            case let code: throw ActivityStoreError.database(code: code)
            }
        }
    }

    /// Returns the number of rows changed, not counting changes made by triggers.
    @discardableResult
    func run(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int {
        try query(sql, values) { _ in }
        return Int(sqlite3_changes(handle))
    }

    func integer(_ sql: String, _ values: [SQLiteValue] = []) throws -> Int64 {
        try query(sql, values) { $0.integer(0) ?? 0 }.first ?? 0
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            // If another connection ran VACUUM, SQLite drops what it knows of
            // the tables when the next statement runs, and then fails to compile
            // some (a DELETE that uses json_each). Let that happen here.
            _ = try integer("SELECT count(*) FROM sqlite_schema")
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Runs `work`, and stops the statement it is in with a `CancellationError`
    /// soon after `isCancelled` becomes true. It is asked between steps of a
    /// query: a text index opening the beginning of a very common word does not answer.
    func stoppable<T>(_ isCancelled: () -> Bool, _ work: () throws -> T) throws -> T {
        try withoutActuallyEscaping(isCancelled) { isCancelled in
            let question = Question(isCancelled)
            return try withExtendedLifetime(question) {
                guard !isCancelled() else { throw CancellationError() }
                sqlite3_progress_handler(handle, 2000, { question in
                    Unmanaged<Question>.fromOpaque(question!).takeUnretainedValue().isCancelled() ? 1 : 0
                }, Unmanaged.passUnretained(question).toOpaque())
                defer { sqlite3_progress_handler(handle, 0, nil, nil) }
                do { return try work() }
                catch ActivityStoreError.database(let code) where code & 0xFF == SQLITE_INTERRUPT { throw CancellationError() }
            }
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard code == SQLITE_OK, let statement else { throw ActivityStoreError.database(code: code) }
        return statement
    }

    private func bind(_ value: SQLiteValue, to slot: Int32, of statement: OpaquePointer) throws {
        let code: Int32
        switch value {
        case .text(let value?):
            // Bound by length, so text holding a zero byte is stored whole.
            code = sqlite3_bind_text64(
                statement, slot, value, UInt64(value.utf8.count),
                unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
        case .integer(let value?): code = sqlite3_bind_int64(statement, slot, value)
        case .real(let value?): code = sqlite3_bind_double(statement, slot, value)
        case .text(nil), .integer(nil), .real(nil): code = sqlite3_bind_null(statement, slot)
        }
        guard code == SQLITE_OK else { throw ActivityStoreError.database(code: code) }
    }
}

/// Carries the closure through SQLite's C callback.
private final class Question {
    let isCancelled: () -> Bool
    init(_ isCancelled: @escaping () -> Bool) { self.isCancelled = isCancelled }
}

struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func text(_ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }
    /// Never turn a malformed identifier into another one by inserting replacement characters.
    func validText(_ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }

    func integer(_ column: Int32) -> Int64? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
    }
    func real(_ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
    }
}
