import Darwin
import Foundation
import CSQLite

/// Messages never contain captured text, titles, addresses or paths.
public enum CaptureReadError: Error, Equatable, CustomStringConvertible {
    /// There is no store in the directory. Nothing has been captured or logged there.
    case storeMissing
    /// A snapshot is being restored.
    case restoring
    case finishingForget
    /// This process has the store open for writing. Read through that `EventStore`, or after it is released.
    case openForWriting
    /// The store's files kept changing, so no consistent read was possible.
    case changedWhileReading
    /// The files do not show for certain what the store holds. The text says why.
    case uncertain(String)
    /// An SQLite extended result code.
    case database(code: Int32)

    public var description: String {
        switch self {
        case .storeMissing: "The capture store is missing"
        case .restoring: "The capture store is being restored"
        case .finishingForget: "Rúnir is finishing a Forget. Capture continues."
        case .openForWriting: "The capture store is open for writing in this process"
        case .changedWhileReading: "The capture store changed while it was being read"
        case .uncertain(let reason): "The capture store was not read: \(reason)"
        case .database(let code): "Capture store error \(code): \(String(cString: sqlite3_errstr(code)))"
        }
    }
}

/// The one way to read the capture store without writing to it or beside it.
///
/// **What it guarantees.** No file is created, removed, resized or given other
/// permissions. No schema statement runs and no write lock is taken. The
/// database, `-wal`, `-shm`, settings and registry keep their bytes and
/// modification times. The agent in its own process can write during a read.
///
/// **What it guarantees about `-shm`**, SQLite's index of the log. An ordinary
/// `mode=ro` connection writes to it; this one opens it for reading only. But the
/// connections of one process share their view of it, so that holds only while
/// this process has no other kind open. A read waits up to three seconds for this
/// process to release its writable `EventStore`s and is refused after that. It
/// cannot see a connection that other code in the process opened by itself, even a
/// `mode=ro` one: with such a connection SQLite may write a read's place to `-shm`.
/// The other guarantees, what the read returns and that connection's own locks are
/// not affected. So every reader in a process should use this.
///
/// **How it reads.** SQLite has no single mode for this, so the files decide:
/// - `-wal` and `-shm`: the agent is running, or ended abruptly. SQLite's own
///   locks apply, with `readonly_shm`.
/// - No `-shm` and no `-wal`, or an empty one: the agent quit cleanly, or the
///   store was restored. The database is complete in itself and is read as
///   `immutable`, the only mode that creates no side files. SQLite never leaves a
///   database it is writing to in this state.
/// - `-wal` but no `-shm`: what a crash leaves if the index is lost. SQLite builds
///   the index in memory.
///
/// The last two take no SQLite locks. Their result is used only if, afterwards,
/// the same files are there with the same size and time; otherwise the read is
/// done again.
///
/// **When it refuses** instead of risking an old or partial answer: the database
/// is a symbolic link, has a second name or is not a regular file, since its log
/// may be beside another name; looking for a file fails for any reason but its
/// absence; the database is empty or shorter than a page, since SQLite deletes a
/// log it finds beside one; there is an index without a log, or a rollback journal;
/// the log does not hold one whole frame; a frame that was read is damaged; the
/// read did not reach every commit that the index lists; without an index, the log
/// has a commit that SQLite did not accept; a restore is running; or the files keep changing. A
/// transaction that was never finished is no reason to refuse. Most of these
/// end when the agent next opens the store.
///
/// **What it cannot see.** Without an index, a log cut off exactly between two
/// frames, or whose last commit lost its mark, looks like a log with fewer commits, and a database file copied without
/// its log looks like one that was closed cleanly. So do not take an event's
/// absence from a copy as proof that it was forgotten, nor its presence as proof
/// that it was not.
public enum ReadOnlyStore {
    /// Runs `work` on a connection that sees one moment in the store. A run whose
    /// files changed is thrown away and repeated, so `work` should only return what
    /// it found and act on nothing. The connection is closed when this returns. Do
    /// not open a writable `EventStore` on the same directory inside `work`.
    ///
    /// After a Forget has deleted its rows, the search tables and unused parts of pages still hold their words for a
    /// while. So this refuses until that is cleared, unless `duringCleanup`: only for a caller that reads the rows of
    /// ordinary tables and finds them by searching through the text index, never the tables that index is made of.
    public static func withConnection<T>(directory: URL = DataDirectory.url(), duringCleanup: Bool = false, _ work: (OpaquePointer) throws -> T) throws -> T {
        try MainThreadRule.check(directory)
        // SQLite looks for the side files beside the real database, so the directory is resolved first.
        guard let resolved = realpath(directory.path, nil) else {
            if errno == ENOENT { throw CaptureReadError.storeMissing }
            throw CaptureReadError.uncertain("its directory cannot be looked up")
        }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/minni.sqlite"
        guard try StoreFiles.stamp(path) != nil else { throw CaptureReadError.storeMissing }

        if EventStore.finishingForget(in: directory) { throw CaptureReadError.finishingForget }
        let turn = try StoreTurns.shared.read(directory)
        defer { withExtendedLifetime(turn) {} }
        let lease = try StoreLease(readingIn: URL(fileURLWithPath: String(cString: resolved), isDirectory: true))
        defer { withExtendedLifetime(lease) {} }

        var failure = CaptureReadError.changedWhileReading
        for attempt in 0..<8 {
            if attempt > 0 { usleep(25_000) }
            let files: StoreFiles, mode: Mode, connection: OpaquePointer
            do {
                files = try StoreFiles(path)
                mode = try files.mode()
                let index = mode == .indexed ? LogIndexReader.shared.read(path + "-shm") : nil
                if turn.isShared, mode != .indexed { throw CaptureReadError.changedWhileReading }
                connection = try open(path, mode, isShared: turn.isShared)
                if mode != .resting {
                    do { try WriteAheadLog.verify(path + "-wal", read: WriteAheadLog.extent(of: connection), index: index) }
                    catch { sqlite3_close_v2(connection); throw error }
                }
            } catch let error as CaptureReadError {
                // It may only have been caught between two states, so look again.
                failure = error
                continue
            }
            let result = Result {
                try EventStore.requireCompleteForget(connection, withCleanup: !duringCleanup)
                let value = try work(connection)
                if EventStore.finishingForget(in: directory) { throw CaptureReadError.finishingForget }
                return value
            }
            let after = try? StoreFiles(path)
            sqlite3_close_v2(connection)
            guard let after, mode == .indexed ? files.isSameStore(as: after) : files == after else {
                failure = .changedWhileReading
                continue
            }
            return try result.get()
        }
        throw failure
    }

    fileprivate enum Mode { case indexed, resting, logOnly }

    private static func open(_ path: String, _ mode: Mode, isShared: Bool) throws -> OpaquePointer {
        let parameters = switch mode {
        // Beside a writable store of this process there is one view of `-shm`, and it is that store's.
        case .indexed: isShared ? "mode=ro" : "mode=ro&readonly_shm=1"
        case .resting: "mode=ro&immutable=1"
        case .logOnly: "mode=ro&vfs=unix-none"
        }
        let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        var handle: OpaquePointer?
        let code = sqlite3_open_v2("file:\(escaped)?\(parameters)", &handle,
                                   SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw CaptureReadError.database(code: code)
        }
        sqlite3_extended_result_codes(handle, 1)
        sqlite3_busy_timeout(handle, 1_000)
        let kept = bundled_sqlite_leave_log(handle)
        guard kept == SQLITE_OK else { sqlite3_close_v2(handle); throw CaptureReadError.database(code: kept) }
        // Opening reads nothing. This does, and it fixes the moment `work` sees.
        // Exclusive mode is what keeps the index in memory; `unix-none` takes no real lock for it.
        let begin = (mode == .logOnly ? "PRAGMA locking_mode=EXCLUSIVE; " : "") + "BEGIN; SELECT count(*) FROM sqlite_master"
        guard sqlite3_exec(handle, begin, nil, nil, nil) == SQLITE_OK else {
            let code = sqlite3_extended_errcode(handle)
            sqlite3_close_v2(handle)
            throw CaptureReadError.database(code: code)
        }
        return handle
    }
}

/// The store's files as they are at one moment. The database and `-shm` are never
/// opened for this: closing a descriptor would drop SQLite's locks on that file.
private struct StoreFiles: Equatable {
    struct Stamp: Equatable { let device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int }
    private let path: String
    private let database: Stamp
    private let log: Stamp?
    private let hasIndex: Bool
    private let hasJournal: Bool

    init(_ path: String) throws {
        self.path = path
        guard let database = try Self.stamp(path) else { throw CaptureReadError.storeMissing }
        self.database = database
        log = try Self.stamp(path + "-wal")
        hasIndex = try Self.stamp(path + "-shm") != nil
        hasJournal = try Self.stamp(path + "-journal") != nil
    }

    func mode() throws -> ReadOnlyStore.Mode {
        // SQLite deletes a log beside an empty database, on a read-only connection too.
        if database.size < 512 { throw CaptureReadError.uncertain("its main file is empty") }
        if hasJournal { throw CaptureReadError.uncertain("it has an unfinished rollback journal") }
        guard let log, log.size > 0 else {
            if hasIndex && log == nil { throw CaptureReadError.uncertain("its log is gone but the log's index is not") }
            return hasIndex ? .indexed : .resting
        }
        guard holdsAFrame(log.size) else { throw CaptureReadError.uncertain("its log is damaged or incomplete") }
        return hasIndex ? .indexed : .logOnly
    }

    /// While the agent writes, sizes and times change but the files stay the same ones.
    func isSameStore(as other: StoreFiles) -> Bool {
        database.device == other.database.device && database.inode == other.database.inode && log?.inode == other.log?.inode
    }

    /// Reads the log's header. SQLite takes no locks on `-wal`, so it is safe to open and close.
    private func holdsAFrame(_ size: Int64) -> Bool {
        let descriptor = Darwin.open(path + "-wal", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var header = [UInt8](repeating: 0, count: 12)
        guard pread(descriptor, &header, 12, 0) == 12 else { return false }
        func number(_ start: Int) -> Int64 { header[start..<start + 4].reduce(0) { $0 << 8 | Int64($1) } }
        return [0x377f_0682, 0x377f_0683].contains(number(0)) && size >= 32 + 24 + number(8) && database.size >= number(8)
    }

    /// nil only when the file is known not to exist.
    static func stamp(_ path: String) throws -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw CaptureReadError.uncertain("its files cannot be looked up")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw CaptureReadError.uncertain("one of its files is a link or has another name")
        }
        return Stamp(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }
}

/// Keeps read-only reads and writable stores of one directory apart within a process.
///
/// Their connections would share one view of `-shm`. If the writable one opened it
/// first, a read could write to it. If a read opened it first, the writable one
/// could not, and its writes would fail. Any number of either kind go together.
/// New reads wait while a writable store is waiting, so overlapping reads cannot
/// keep a Forget out. For the same reason, do not start a read inside a read.
///
/// The exception is a Forget that only has cleaning up left to do, which can take minutes. It lets reads in, and they
/// then use the writable store's view of `-shm`.
final class StoreTurns: @unchecked Sendable {
    static let shared = StoreTurns()
    private let condition = NSCondition()
    private var reads: [String: Int] = [:]
    private var writes: [String: Int] = [:]
    private var waitingWrites: [String: Int] = [:]
    /// Writable stores that let reads in, and the reads that came in that way.
    private var welcoming: [String: Int] = [:]
    private var sharedReads: [String: Int] = [:]

    /// Lasts as long as it is kept.
    final class Turn: @unchecked Sendable {
        /// The read goes beside a writable store.
        let isShared: Bool
        private let end: @Sendable () -> Void
        private let welcome: @Sendable (Int) -> Void
        private let lock = NSLock()
        private var isWelcoming = false
        fileprivate init(isShared: Bool = false, welcome: @escaping @Sendable (Int) -> Void = { _ in }, end: @escaping @Sendable () -> Void) {
            self.isShared = isShared
            self.welcome = welcome
            self.end = end
        }
        /// For a writable store: whether reads in this process may go on beside it.
        func letReadsIn(_ value: Bool) {
            lock.withLock {
                guard value != isWelcoming else { return }
                isWelcoming = value
                welcome(value ? 1 : -1)
            }
        }
        deinit { if isWelcoming { welcome(-1) }; end() }
    }

    func read(_ directory: URL) throws -> Turn {
        let key = Self.key(directory)
        condition.lock(); defer { condition.unlock() }
        // A read that shares keeps the writable view of `-shm` open after the store is closed, so the next one shares too.
        func shares() -> Bool { writes[key] != nil ? welcoming[key] != nil : sharedReads[key] != nil }
        guard wait(3, until: { self.waitingWrites[key] == nil && (self.writes[key] == nil || shares()) }) else { throw CaptureReadError.openForWriting }
        guard shares() else { return turn(\.reads, key) }
        Self.add(1, to: &sharedReads, key)
        return turn(\.reads, key, isShared: true)
    }
    func write(_ directory: URL) throws -> Turn {
        let key = Self.key(directory)
        condition.lock(); defer { condition.unlock() }
        Self.add(1, to: &waitingWrites, key)
        defer { Self.add(-1, to: &waitingWrites, key); condition.broadcast() }
        guard wait(10, until: { self.reads[key] == nil }) else { throw MinniError.database("Store is being read in this process") }
        return turn(\.writes, key)
    }

    private func wait(_ seconds: TimeInterval, until ready: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() { guard condition.wait(until: deadline) else { return ready() } }
        return true
    }
    private func turn(_ kind: ReferenceWritableKeyPath<StoreTurns, [String: Int]> & Sendable, _ key: String, isShared: Bool = false) -> Turn {
        Self.add(1, to: &self[keyPath: kind], key)
        return Turn(isShared: isShared, welcome: { change in
            self.condition.lock(); defer { self.condition.unlock() }
            Self.add(change, to: &self.welcoming, key)
            self.condition.broadcast()
        }, end: {
            self.condition.lock(); defer { self.condition.unlock() }
            Self.add(-1, to: &self[keyPath: kind], key)
            if isShared { Self.add(-1, to: &self.sharedReads, key) }
            self.condition.broadcast()
        })
    }
    private static func add(_ change: Int, to counts: inout [String: Int], _ key: String) {
        let count = counts[key, default: 0] + change
        counts[key] = count > 0 ? count : nil
    }
    private static func key(_ directory: URL) -> String { directory.resolvingSymlinksInPath().standardizedFileURL.path }
}
