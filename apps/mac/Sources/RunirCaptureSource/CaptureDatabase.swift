import CryptoKit
import Darwin
import Foundation
import MinniCore
import CSQLite

/// Errors beyond those of `ReadOnlyStore`, which is what opens the store.
/// Messages never contain captured text, titles, addresses, ids or paths.
public enum CaptureSourceError: Error, Equatable, CustomStringConvertible {
    /// The store's log has no usable index, so it is not certain what was last
    /// saved. The capture agent settles that the next time it opens the store.
    case needsCaptureAgent
    /// The store or its settings changed since they were listed. Ingest again.
    case changed
    case settingsUnreadable

    public var description: String {
        switch self {
        case .needsCaptureAgent: "The capture store needs the capture agent to open it first"
        case .changed: "The capture store or its settings changed while being read"
        case .settingsUnreadable: "The capture settings cannot be read"
        }
    }
}

/// The capture agent's data folder, with every link resolved so that one store
/// has one name.
struct CaptureFolder {
    let directory: URL

    /// Nil if there is no such folder.
    init?(_ directory: URL) throws {
        guard let resolved = realpath(directory.path, nil) else {
            if errno == ENOENT { return nil }
            throw CaptureReadError.uncertain("its directory cannot be looked up")
        }
        self.directory = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
    }

    var database: String { directory.path + "/minni.sqlite" }
    /// The older half first, so that minutes arrive in order.
    var logs: [String] { [directory.path + "/perf.log.1", directory.path + "/perf.log"] }

    /// Which database is there now: a restore puts another file in its place.
    func generation() throws -> String {
        guard let identity = try Self.identity(database) else { throw CaptureReadError.storeMissing }
        return identity
    }

    /// Device and inode, or nil if nothing is there. Found without opening the
    /// file: closing it would drop this process's SQLite locks on it.
    static func identity(_ path: String) throws -> String? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CaptureReadError.uncertain("its files cannot be looked up")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }
}

/// Reads the capture store through `ReadOnlyStore`, which opens it and refuses a
/// damaged one. This also refuses when the database is not the expected one, or
/// when its log has no usable index.
struct CaptureDatabase {
    private let handle: OpaquePointer

    /// Everything `work` reads comes from one moment in the store. `work` may
    /// run more than once, so it must only return what it found.
    static func reading<T>(
        _ folder: CaptureFolder, generation: String, _ work: (CaptureDatabase) throws -> T
    ) throws -> T {
        // `ReadOnlyStore` takes this lock too, but would wait for ever if the lock
        // file were a named pipe.
        let restoreGuard = try RestoreGuard(folder)
        defer { withExtendedLifetime(restoreGuard) {} }
        // Reads rows of `events` only, so it need not wait for the clean-up after a Forget.
        return try ReadOnlyStore.withConnection(directory: folder.directory, duringCleanup: true) { handle in
            guard try folder.generation() == generation else { throw CaptureSourceError.changed }
            try LogIndex.checkIsUsable(beside: folder.database)
            return try work(CaptureDatabase(handle: handle))
        }
    }

    enum Value { case text(String), integer(Int64) }

    /// `read` is called for each row until it returns false.
    func query(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> Bool) throws {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw CaptureReadError.database(code: code) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let slot = Int32(index + 1)
            let code = switch value {
            case .text(let text):
                sqlite3_bind_text64(
                    statement, slot, text, UInt64(text.utf8.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self), UInt8(SQLITE_UTF8))
            case .integer(let number): sqlite3_bind_int64(statement, slot, number)
            }
            guard code == SQLITE_OK else { throw CaptureReadError.database(code: code) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: if try !read(Row(statement: statement)) { return }
            case SQLITE_DONE: return
            case let code: throw CaptureReadError.database(code: code)
            }
        }
    }

    struct Row {
        fileprivate let statement: OpaquePointer
        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(statement, column) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, column))
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }
    }
}

/// SHA-256 in lowercase hex.
func hexDigest(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: SHA256.hash(data: data).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}
