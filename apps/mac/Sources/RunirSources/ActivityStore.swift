import Darwin
import Foundation
import CSQLite

/// Messages never contain record text, queries or paths.
public enum ActivityStoreError: Error, Equatable, CustomStringConvertible {
    case invalidRecord(String)
    case invalidAttribution(String)
    /// The file was written by a newer Rúnir. It has not been changed.
    case newerSchema(found: Int, supported: Int)
    /// A development build wrote the file, with a layout that was never
    /// released. It has not been changed. Remove it and read the sources again:
    /// they are the originals, and the store only a copy.
    case developmentStore
    /// No version of Rúnir writes this schema version. The file has not been changed.
    case invalidSchema(found: Int)
    /// Another program's file is at the store's path or next to it under a name
    /// the store needs. It has not been changed.
    case notAnActivityStore
    case storeBusy
    case upgradeRequired
    case oldStoreInUse
    case missingLock
    case lockSyncFailed
    /// The store was opened for reading only. Nothing was changed.
    case readOnly
    /// Only for the background reader: the window changes the store, or has changed it since this pass began. The
    /// step was not begun. Start a new pass with `beginPass()`.
    case turnTaken
    /// The store's folder is on a network volume or another that lacks what
    /// SQLite's write-ahead log or a safe first creation needs.
    case unsupportedVolume
    /// An SQLite extended result code.
    case database(code: Int32)

    public var description: String {
        switch self {
        case .invalidRecord(let reason): "Invalid activity record: \(reason)"
        case .invalidAttribution(let reason): "Invalid project attribution: \(reason)"
        case .newerSchema(let found, let supported):
            "The activity store has schema version \(found); this version of Rúnir understands up to \(supported)"
        case .developmentStore:
            "The activity store was written by a development build and cannot be used. Remove activity.sqlite, with activity.sqlite-wal and activity.sqlite-shm, and read the sources again; the sources are unchanged"
        case .invalidSchema(let found): "The activity store has an impossible schema version, \(found)"
        case .notAnActivityStore: "The file at the activity store's path is not an activity store"
        case .storeBusy: "The activity store is busy. Try again in a moment."
        case .upgradeRequired: "This store was made by an older Rúnir and has to be upgraded first. Nothing was changed."
        case .oldStoreInUse: "Close the other Rúnir window and try again to upgrade this store. Nothing was changed."
        case .lockSyncFailed: "Rúnir couldn’t save the lock files safely. Check that the disk has space and try again. If this keeps happening, ask for help."
        case .missingLock: "The activity store is missing a lock file. Quit Rúnir and ask for help repairing the store. Don’t delete it. Items you asked Rúnir to forget could come back."
        case .readOnly: "The activity store is open for reading only. Nothing was changed."
        case .turnTaken: "Reading stopped for a change made in Rúnir and starts again after it."
        case .unsupportedVolume: "The activity store needs a local volume that supports SQLite's write-ahead log"
        case .database(let code): "Activity store database error \(code): \(String(cString: sqlite3_errstr(code)))"
        }
    }
}

/// Every source's activity in one SQLite file that belongs to Rúnir.
///
/// The only file this type opens for writing is `activity.sqlite` (with
/// SQLite's own `-wal` and `-shm` companions) inside its directory. It takes no
/// database path and no SQL. One instance may be shared between threads: writes
/// wait for each other, searches wait for each other, and other reads wait for
/// each other. Neither kind waits for the other, for an ingest, or for a Forget
/// except while that swaps in the rewritten file.
public final class ActivityStore: @unchecked Sendable {
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Runir/Activity", isDirectory: true)
    }

    /// `activity.sqlite` inside the store's directory.
    public let file: URL
    /// The connection that writes. Use it inside `locked`.
    let database: SQLiteConnection
    package let isReadOnly: Bool
    let writer: WriterGate
    private let watch: ReaderWatch?
    private let supported: Int
    /// Held by the thread that clears deleted text out of the file. Never take it inside `locked`.
    let eraseLock = NSLock()
    /// A read-only connection of its own for everything screens ask. Use it
    /// inside `reading`. Nil only while the store is being closed.
    private var reader: SQLiteConnection?
    private let readLock = NSRecursiveLock()
    /// The same for searches, which can take long enough to hold up a timeline.
    private var searcher: SQLiteConnection?
    private let searchLock = NSRecursiveLock()
    private let opening: OpenStore

    /// Opens or creates the store. The directory must be Rúnir's own: it is
    /// made private to the owner (0700) and left out of backups, where
    /// forgotten text would otherwise live on.
    public convenience init(directory: URL = ActivityStore.defaultDirectory) throws {
        try self.init(directory: directory, migrations: StoreSchema.migrations, busyTimeoutMs: 5000)
    }

    // The reader's first pass retries clearing removed items. Standalone clients may never run an ingest.
    package private(set) var erasureAtOpen = Erasure.complete
    private var retryingAtOpen = false

    /// For showing the store while others write it. Nil as long as there is no store: ask again later. SQLite itself
    /// keeps both connections from writing, and everything that goes through `locked` throws `readOnly`.
    package convenience init?(forReading directory: URL) throws {
        try self.init(reading: directory, migrations: StoreSchema.migrations)
    }

    /// For a turn of the window, which removes its mark only once its commits are on the disk. A clearing that is
    /// due waits for the work of the turn, so that opening does not take long. `stillWanted` throws once the turn
    /// was cancelled. It is asked before the store is created or upgraded.
    convenience init(forTurn directory: URL, migrations: [String], stillWanted: () throws -> Void) throws {
        try self.init(directory: directory, migrations: migrations, deferErasure: true, flushed: true, stillWanted: stillWanted)
    }

    /// For the background reader. It writes only in a pass begun with `beginPass()`, and never while the window
    /// has put down its mark: then every writing call, also this one if it has to create or upgrade the store,
    /// throws `turnTaken`. Reading is always allowed.
    package convenience init(forReader directory: URL) throws {
        try self.init(directory: directory, migrations: StoreSchema.migrations, deferErasure: true, forReader: true)
    }

    init(directory: URL, migrations: [String], busyTimeoutMs: Int32 = 5000, deferErasure: Bool = false,
         flushed: Bool = false, forReader: Bool = false, stillWanted: () throws -> Void = {}) throws {
        let folder = try StoreFolder(directory: directory, supported: migrations.count)
        defer { folder.opening.release() }
        let store = folder.store
        file = URL(fileURLWithPath: store.path)
        supported = migrations.count
        isReadOnly = false
        writer = folder.writer
        let watch = forReader ? try ReaderWatch(folder: (store.path as NSString).deletingLastPathComponent) : nil
        self.watch = watch
        // Before waiting for the gate and again inside it.
        func mayChange() throws {
            try watch?.look()
            try stillWanted()
        }
        if folder.isNew {
            try mayChange()
            try writer.locked {
                try mayChange()
                try store.create { draft in
                    let new = try SQLiteConnection(path: draft, access: .readWrite, busyTimeoutMs: busyTimeoutMs)
                    try Self.migrate(new, migrations)
                    try Self.useLog(new)
                }
            }
        }
        guard let checked = try store.examine(supported: migrations.count)?.identity else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
        opening = OpenStore(checked, version: supported)
        database = try SQLiteConnection(path: store.path, access: .readWrite, busyTimeoutMs: busyTimeoutMs)
        guard try store.inspect() == checked else { throw ActivityStoreError.notAnActivityStore }
        try database.configureWriter(flushed: flushed)
        reader = try SQLiteConnection(path: store.path, access: .readOnly, busyTimeoutMs: busyTimeoutMs)
        // The header alone misses an upgrade still in the log. Only a schema
        // or journal-mode change needs the writer inside the opening lock.
        let version = try schemaVersion
        guard version <= supported else { throw ActivityStoreError.newerSchema(found: version, supported: supported) }
        let mode = try reading { try $0.query("PRAGMA journal_mode") { $0.text(0) }.first }
        if version == 1 && supported >= 2 && !folder.upgradingFromOne { throw ActivityStoreError.upgradeRequired }
        if version < supported || mode != "wal" || folder.upgradingFromOne {
            // Opening precedes the reader's first pass. Check the mark on
            // both sides of the gate without requiring an active pass.
            try mayChange()
            try writer.locked {
                try Self.checkVersion(database, supported: supported)
                try mayChange()
                try Self.useLog(database)
                // fullfsync also covers the checkpoint. A window turn already has it on.
                if folder.upgradingFromOne && !flushed {
                    try database.execute("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON;")
                }
                try Self.migrate(database, migrations)
                if folder.upgradingFromOne {
                    // Also finish a committed upgrade interrupted before its checkpoint.
                    guard try database.integer("PRAGMA wal_checkpoint(TRUNCATE)") == 0 else {
                        throw ActivityStoreError.storeBusy
                    }
                    if !flushed { try database.execute("PRAGMA synchronous=NORMAL; PRAGMA fullfsync=OFF;") }
                }
            }
        }
        searcher = try SQLiteConnection(path: store.path, access: .readOnly, busyTimeoutMs: busyTimeoutMs)
        folder.opening.release()
        if try pendingErasure() != nil {
            erasureAtOpen = .waiting
            guard !deferErasure else { return }
            // Another writer may already be clearing the file. The next
            // ingest retries if any step would have to wait for that writer.
            retryingAtOpen = true
            defer { retryingAtOpen = false }
            do { erasureAtOpen = try erase() }
            catch ActivityStoreError.storeBusy {}
        }
    }

    init?(reading directory: URL, migrations: [String]) throws {
        guard let folder = try StoreFolder(reading: directory, supported: migrations.count) else { return nil }
        defer { folder.opening.release() }
        let store = folder.store
        file = URL(fileURLWithPath: store.path)
        supported = migrations.count
        isReadOnly = true
        writer = folder.writer
        watch = nil
        let checked = try store.inspect()
        // SQLite gives the log and its index the permissions of the file, and a store with others is refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
        opening = OpenStore(checked, version: supported)
        // Also in the place of the writing connection, so that what gets past `locked` is stopped by SQLite.
        database = try SQLiteConnection(path: store.path, access: .readOnly, busyTimeoutMs: 5000)
        guard try store.inspect() == checked else { throw ActivityStoreError.notAnActivityStore }
        reader = database
        searcher = try SQLiteConnection(path: store.path, access: .readOnly, busyTimeoutMs: 5000)
        // The header misses a step that is still in the log.
        let version = try schemaVersion
        guard version <= supported else { throw ActivityStoreError.newerSchema(found: version, supported: supported) }
        guard version == supported else { throw ActivityStoreError.upgradeRequired }
        if try pendingErasure() != nil { erasureAtOpen = .waiting }
    }

    deinit {
        // The writing connection must close last: only it can tidy the log away.
        // All of them must be closed before `opening` goes.
        reader = nil
        searcher = nil
        database.close()
    }

    func locked<T>(_ work: () throws -> T) throws -> T {
        guard !isReadOnly else { throw ActivityStoreError.readOnly }
        // What is nested belongs to the step around it. `step` is what decides; this look only spares a wait.
        if !WriterGate.writing { try watch?.look(beforeGate: true) }
        return try writer.locked(blocking: !retryingAtOpen) {
            try Self.checkVersion(database, supported: supported)
            guard let watch else { return try work() }
            return try watch.step(database, work)
        }
    }

    /// Starts a pass of the background reader, before it reads anything. Until the next one, writing calls throw
    /// `turnTaken` from the first that finds a mark or a commit by anyone else. Waits for a step in flight
    /// elsewhere. Does nothing in a store that was not opened for the reader.
    package func beginPass() throws {
        guard let watch else { return }
        try watch.look()
        try writer.locked {
            try Self.checkVersion(database, supported: supported)
            try watch.begin(database)
        }
    }

    /// Whether the window's mark keeps the reader from writing now. Never waits for the window.
    package var mustStandAside: Bool { watch?.mustStandAside ?? false }

    /// Quit has one deadline for all four waits. Let mergeLog retry instead
    /// of blocking on a writer, a search, a reader or SQLite's busy handler.
    func tryMergingLog() throws -> Bool {
        // SQLite does not refuse this by itself: it opens the log for writing also on a read-only connection.
        guard !isReadOnly else { throw ActivityStoreError.readOnly }
        return try writer.locked(blocking: false) {
            guard searchLock.try() else { return false }
            defer { searchLock.unlock() }
            guard readLock.try() else { return false }
            defer { readLock.unlock() }
            let usual = try database.integer("PRAGMA busy_timeout")
            try database.execute("PRAGMA busy_timeout=0")
            defer { try? database.execute("PRAGMA busy_timeout=\(usual)") }
            try Self.checkVersion(database, supported: supported)
            return try database.integer("PRAGMA wal_checkpoint(TRUNCATE)") == 0
        }
    }

    private static func checkVersion(_ database: SQLiteConnection, supported: Int) throws {
        let version = Int(try database.integer("PRAGMA user_version"))
        guard version <= supported else { throw ActivityStoreError.newerSchema(found: version, supported: supported) }
    }

    /// Whether a thread waits to get into `locked`.
    var isAwaited: Bool { writer.isAwaited }

    /// May be called inside `locked` and `searching`, never the other way round.
    func reading<T>(_ work: (SQLiteConnection) throws -> T) rethrows -> T {
        readLock.lock()
        defer { readLock.unlock() }
        return try work(reader!)
    }

    /// May be called inside `locked`, never the other way round.
    func searching<T>(_ work: (SQLiteConnection) throws -> T) rethrows -> T {
        searchLock.lock()
        defer { searchLock.unlock() }
        return try work(searcher!)
    }

    public var schemaVersion: Int {
        get throws { try reading { Int(try $0.integer("PRAGMA user_version")) } }
    }

    /// SQLite answers with the mode it ended up in rather than with an error.
    private static func useLog(_ database: SQLiteConnection) throws {
        let mode = try database.query("PRAGMA journal_mode=WAL") { $0.text(0) }.first
        guard mode == "wal" else { throw ActivityStoreError.unsupportedVolume }
    }

    private static func migrate(_ database: SQLiteConnection, _ migrations: [String]) throws {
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
}
