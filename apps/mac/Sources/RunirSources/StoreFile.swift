import Darwin
import Foundation

/// Makes sure the file the store is about to write is its own.
///
/// `activity.sqlite` only ever appears complete: it is built under a name
/// nobody else uses and then moved into place. So whatever else is found at
/// that path, even an empty file, belongs to someone else and is left alone.
///
/// SQLite's companion files cannot be handled that way: SQLite creates and
/// overwrites them itself. What protects them is the folder, which is the
/// store's own and closed to other users, and a check that an existing
/// companion is private and starts the way SQLite's do. That tells other
/// programs' files apart, not a forgery or another database's log.
struct StoreFile {
    let path: String

    /// Which file was checked, to notice if another takes its place.
    struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    /// Throws unless the folder is this user's, on a local file system: SQLite's
    /// log needs memory shared between processes. Changes nothing.
    static func checkFolder(_ folder: String) throws {
        var info = stat(), volume = statfs()
        guard lstat(folder, &info) == 0, statfs(folder, &volume) == 0 else { throw CocoaError(.fileReadUnknown) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw ActivityStoreError.notAnActivityStore }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw ActivityStoreError.unsupportedVolume }
    }

    /// Looks at whatever is there and throws unless it is a store this build
    /// can use, or nothing at all, which returns nil. Changes nothing, so what
    /// is refused stays exactly as it was.
    func examine(supported: Int) throws -> (identity: Identity, version: Int)? {
        guard let main = try status(of: path) else {
            for suffix in ["-wal", "-shm", "-journal"] where try status(of: path + suffix) != nil {
                throw ActivityStoreError.notAnActivityStore
            }
            return nil
        }
        try requireOwn(main)
        // If this process has the store open, it was all checked then, and
        // closing one of its files again would drop SQLite's locks.
        let active = OpenStore.version(Identity(device: main.st_dev, inode: main.st_ino))
        let version = try active ?? checkHeader(supported: supported)
        return (try inspect(readingIndex: active == nil), version)
    }

    /// Only under the opening lock, before opening any SQLite connection.
    /// The bundled Unix VFS holds a shared lock on byte 128 of the log index
    /// (UNIX_SHM_DMS) for the life of a WAL user. F_GETLK ignores our own
    /// locks, and even closing a second descriptor would release them.
    func requireIdle(_ identity: Identity) throws {
        OffMain.expect()
        guard OpenStore.version(identity) == nil else { throw ActivityStoreError.oldStoreInUse }
        let fd = open(path + "-shm", O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return }
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        var query = flock()
        query.l_type = Int16(F_WRLCK)
        query.l_whence = Int16(SEEK_SET)
        query.l_start = 128
        query.l_len = 1
        guard fcntl(fd, F_GETLK, &query) == 0 else { throw CocoaError(.fileReadUnknown) }
        guard query.l_type == F_UNLCK else { throw ActivityStoreError.oldStoreInUse }
    }

    /// A killed upgrade may be committed only in the log. Only a genuine
    /// version-one store may acquire missing lock files. Called after requireIdle.
    func versionWithLog(supported: Int) throws -> Int {
        guard let log = try status(of: path + "-wal"), log.st_size > 0 else { return 1 }
        let db = try SQLiteConnection(path: path, access: .logOnly, busyTimeoutMs: 0)
        let version = Int(try db.integer("PRAGMA user_version"))
        try StoreSchema.check(applicationID: db.integer("PRAGMA application_id"), version: version, supported: supported)
        return version
    }

    /// Calls `build` with a new private file and moves the result into place.
    /// Only for an empty place in a folder that is private already.
    func create(_ build: (String) throws -> Void) throws {
        let draft = "\(path).new-\(UUID().uuidString)"
        defer { for suffix in ["", "-wal", "-shm", "-journal"] { unlink(draft + suffix) } }
        // Private from the start; SQLite gives -wal and -shm the same permissions.
        let descriptor = open(draft, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        close(descriptor)
        try build(draft)
        // Never replaces a file, should one have turned up after all.
        if renamex_np(draft, path, UInt32(RENAME_EXCL)) != 0 {
            switch errno {
            case EEXIST: throw ActivityStoreError.notAnActivityStore
            case ENOTSUP: throw ActivityStoreError.unsupportedVolume
            default: throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    /// Throws unless the store's files look like ours from the outside: regular
    /// files of this user with no other name, and companions SQLite wrote.
    /// `readingIndex` also looks inside `-shm`. Only do that when nothing in
    /// this process has the store open: closing the file drops SQLite's locks.
    func inspect(readingIndex: Bool = false) throws -> Identity {
        guard let main = try status(of: path) else { throw CocoaError(.fileNoSuchFile) }
        try requireOwn(main)
        // The store uses a write-ahead log from its first moment, never a journal.
        guard try status(of: path + "-journal") == nil else { throw ActivityStoreError.notAnActivityStore }
        if let log = try status(of: path + "-wal") {
            try requireOwn(log, isPrivate: true)
            if log.st_size > 0, let start = beginning(of: path + "-wal", count: 32), !Self.isLogHeader(start) {
                throw ActivityStoreError.notAnActivityStore
            }
        }
        if let index = try status(of: path + "-shm") {
            try requireOwn(index, isPrivate: true)
            // SQLite cuts it to 3 bytes when the first user opens it, then adds pages. It adds one by writing its
            // last byte: a process killed on the way leaves the file one byte short, and SQLite starts it again.
            guard index.st_size == 3 || index.st_size % 4096 == 0 || index.st_size % 4096 == 4095 else { throw ActivityStoreError.notAnActivityStore }
            if readingIndex, index.st_size > 0, let start = beginning(of: path + "-shm", count: 136), !Self.isIndexHeader(start) {
                throw ActivityStoreError.notAnActivityStore
            }
        }
        return Identity(device: main.st_dev, inode: main.st_ino)
    }

    /// Throws unless the database says it is a store this build can use. Reads
    /// the file itself: to SQLite the main file without its log looks damaged
    /// whenever the log is only partly copied back, and opening it with its log
    /// could change a file that is then refused. A step up in version that is
    /// still in the log is not seen here; migrating looks again.
    private func checkHeader(supported: Int) throws -> Int {
        guard let header = beginning(of: path, count: 100), header.count == 100,
              header.starts(with: Array("SQLite format 3\0".utf8)) else { throw ActivityStoreError.notAnActivityStore }
        func number(at offset: Int) -> Int {
            Int(Int32(bitPattern: header[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }))
        }
        try StoreSchema.check(applicationID: Int64(number(at: 68)), version: number(at: 60), supported: supported)
        return number(at: 60)
    }

    private func requireOwn(_ info: stat, isPrivate: Bool = false) throws {
        // The companions get the store's own permissions, so others are not its.
        guard !isPrivate || info.st_mode & 0o077 == 0 else { throw ActivityStoreError.notAnActivityStore }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw ActivityStoreError.notAnActivityStore
        }
    }

    private func status(of path: String) throws -> stat? {
        var info = stat()
        if lstat(path, &info) == 0 { return info }
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        return nil
    }

    /// Nil if the file is gone: another process closed the store.
    private func beginning(of path: String, count: Int) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? nil : [] }
        defer { close(descriptor) }
        var bytes = [UInt8](repeating: 0, count: count)
        let length = read(descriptor, &bytes, count)
        return Array(bytes.prefix(max(length, 0)))
    }

    /// The 32-byte start of a write-ahead log, as described in SQLite's file
    /// format: magic number, version, and a checksum over the first 24 bytes.
    static func isLogHeader(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 32 else { return bytes.isEmpty }
        func number(at offset: Int, bigEndian: Bool) -> UInt32 {
            let value = bytes[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return bigEndian ? value : value.byteSwapped
        }
        let magic = number(at: 0, bigEndian: true)
        guard magic & ~1 == 0x377F_0682, number(at: 4, bigEndian: true) == 3_007_000 else { return false }
        var first: UInt32 = 0, second: UInt32 = 0
        for offset in stride(from: 0, to: 24, by: 8) {
            first &+= number(at: offset, bigEndian: magic & 1 == 1) &+ second
            second &+= number(at: offset + 4, bigEndian: magic & 1 == 1) &+ first
        }
        return first == number(at: 24, bigEndian: true) && second == number(at: 28, bigEndian: true)
    }

    /// The start of the log's index: a version in this Mac's byte order, or
    /// zeros when SQLite has made the file and not used it yet.
    static func isIndexHeader(_ bytes: [UInt8]) -> Bool {
        let version = withUnsafeBytes(of: UInt32(3_007_000)) { Array($0) }
        return bytes.prefix(4).elementsEqual(version.prefix(bytes.count)) || bytes.allSatisfy { $0 == 0 }
    }
}

/// Lets one store at a time, in any process, be created and checked in a folder.
/// Otherwise one could look at files another is half-way through setting up.
final class OpeningLock {
    private var descriptor: Int32

    init(folder: String) throws {
        precondition(!WriterGate.writing, "Open the store before taking the writer lock")
        // Not in a release build: a task made in a turn can outlive it, and then it does no harm.
        assert(!WriterGate.inTurn, "Open the store before the turn, and keep colours out of it")
        OffMain.expect()
        descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        do { try StoreLock.wait(descriptor) }
        catch { release(); throw error }
    }

    @TaskLocal static var fullSync: @Sendable (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) }

    /// A killed upgrade can leave any of the three behind. Flush them all, then their names,
    /// before a version that requires them can commit. Refuse if the drive cannot confirm it.
    func flushLocks() throws {
        for name in StoreLock.Name.allCases {
            let file = openat(descriptor, name.rawValue, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw ActivityStoreError.lockSyncFailed }
            defer { close(file) }
            guard Self.fullSync(file) == 0 else { throw ActivityStoreError.lockSyncFailed }
        }
        guard Self.fullSync(descriptor) == 0 else { throw ActivityStoreError.lockSyncFailed }
    }

    deinit { release() }

    func release() {
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
    }
}

/// Which stores this process has open. A value stands for one opening and must
/// outlive the store's connections.
final class OpenStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active: [StoreFile.Identity: (version: Int, count: Int)] = [:]
    private let key: StoreFile.Identity

    static func version(_ identity: StoreFile.Identity) -> Int? {
        lock.withLock { active[identity]?.version }
    }

    init(_ identity: StoreFile.Identity, version: Int) {
        key = identity
        Self.lock.withLock { Self.active[key, default: (version, 0)].count += 1 }
    }

    deinit {
        Self.lock.withLock {
            Self.active[key]?.count -= 1
            if Self.active[key]?.count == 0 { Self.active[key] = nil }
        }
    }
}
