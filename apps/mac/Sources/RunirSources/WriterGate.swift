import Darwin
import Foundation

/// Make the folder private and prepare all three locks before publishing a store.
/// With a store already present, a missing lock is never created by an ordinary open.
struct StoreFolder {
    let opening: OpeningLock
    let store: StoreFile
    let isNew: Bool
    let upgradingFromOne: Bool
    let writer: WriterGate

    init(directory: URL, supported: Int) throws {
        OffMain.expect()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard let resolved = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        let folder = String(cString: resolved)
        try StoreFile.checkFolder(folder)
        opening = try OpeningLock(folder: folder)
        store = StoreFile(path: folder + "/activity.sqlite")
        let existing = try store.examine(supported: supported)
        isNew = existing == nil
        upgradingFromOne = existing?.version == 1 && supported >= 2
        var makeLocks = isNew
        if upgradingFromOne, let existing {
            try store.requireIdle(existing.identity)
            makeLocks = try store.versionWithLog(supported: supported) == 1
        }
        if makeLocks { try Self.makePrivate(folder) }
        try StoreLock.prepare(.reader, in: folder, create: makeLocks)
        try StoreLock.prepare(.window, in: folder, create: makeLocks)
        let identity = try StoreLock.prepare(.writer, in: folder, create: makeLocks)
        if upgradingFromOne && makeLocks { try opening.flushLocks() }
        if !makeLocks { try Self.makePrivate(folder) }
        writer = try WriterGate.shared(in: folder, identity: identity)
    }

    /// For an opening that only reads. Makes and changes nothing, and is nil while there is no store.
    init?(reading directory: URL, supported: Int) throws {
        OffMain.expect()
        guard let resolved = realpath(directory.path, nil) else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        defer { free(resolved) }
        let folder = String(cString: resolved)
        try StoreFile.checkFolder(folder)
        opening = try OpeningLock(folder: folder)
        store = StoreFile(path: folder + "/activity.sqlite")
        guard let existing = try store.examine(supported: supported) else { return nil }
        // Before there is a connection: that would count as somebody having the old store open.
        guard existing.version > 1 || supported == 1 else { throw ActivityStoreError.upgradeRequired }
        isNew = false
        upgradingFromOne = false
        try StoreLock.prepare(.reader, in: folder, create: false)
        try StoreLock.prepare(.window, in: folder, create: false)
        writer = try WriterGate.shared(in: folder, identity: StoreLock.prepare(.writer, in: folder, create: false))
    }

    private static func makePrivate(_ folder: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = URL(fileURLWithPath: folder, isDirectory: true)
        try url.setResourceValues(values)
    }
}

/// Lock files stay empty. Only the kernel's lock on the open description matters.
package final class StoreLock {
    enum Name: String, CaseIterable {
        case reader = "activity.reader", window = "activity.window", writer = "activity.writer"
    }

    private let descriptor: Int32
    private static let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC

    @discardableResult
    fileprivate static func prepare(_ name: Name, in folder: String, create: Bool) throws -> StoreFile.Identity {
        let path = folder + "/" + name.rawValue
        if create {
            let fd = open(path, flags | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw CocoaError(.fileWriteUnknown) }
        }
        // Check before opening: even closing a hard link to SQLite's file drops its locks.
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { throw ActivityStoreError.missingLock }
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size == 0 else {
            throw ActivityStoreError.notAnActivityStore
        }
        return StoreFile.Identity(device: info.st_dev, inode: info.st_ino)
    }

    init(_ name: Name, in folder: String) throws {
        let path = folder + "/" + name.rawValue
        try Self.prepare(name, in: folder, create: false)
        descriptor = open(path, Self.flags)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
    }

    deinit { close(descriptor) }

    // Report an actual collision rather than guessing from elapsed time.
    @TaskLocal package static var onContention: (@Sendable () -> Void)?

    static func wait(_ fd: Int32, blocking: Bool = true) throws {
        OffMain.expect()
        var flags = LOCK_EX | LOCK_NB
        while flock(fd, flags) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw ActivityStoreError.unsupportedVolume }
            onContention?()
            guard blocking, pthread_main_np() == 0 else { throw ActivityStoreError.storeBusy }
            flags = LOCK_EX
        }
    }

    func acquire(blocking: Bool = true) throws { try Self.wait(descriptor, blocking: blocking) }

    func release() {
        while flock(descriptor, LOCK_UN) != 0 { precondition(errno == EINTR) }
    }

    /// Only for a lock this never holds itself. Taking it as one of many lets go again at once. A look that
    /// fails says yes, the careful answer.
    var isHeldElsewhere: Bool {
        while flock(descriptor, LOCK_SH | LOCK_NB) != 0 {
            if errno != EINTR { return true }
        }
        release()
        return false
    }
}

/// A second description would wait on the first, even in the same process.
/// Share the recursive lock too, so only the thread inside a step can nest.
final class WriterGate {
    private static let registry = NSLock()
    nonisolated(unsafe) private static let writers = NSMapTable<NSString, WriterGate>.strongToWeakObjects()
    @TaskLocal static var writing = false

    fileprivate static func shared(in folder: String, identity: StoreFile.Identity) throws -> WriterGate {
        let key = "\(identity.device):\(identity.inode)" as NSString
        return try registry.withLock {
            if let writer = writers.object(forKey: key) { return writer }
            let writer = try WriterGate(folder)
            writers.setObject(writer, forKey: key)
            return writer
        }
    }

    private let file: StoreLock
    private let lock = NSRecursiveLock()
    private var depth = 0
    private let queueLock = NSLock()
    private var queue = 0
    var isAwaited: Bool { queueLock.withLock { queue > 0 } }

    private let mark: OwnerMark

    private init(_ folder: String) throws {
        file = try StoreLock(.writer, in: folder)
        mark = try OwnerMark(folder: folder)
    }

    func locked<T>(blocking: Bool = true, _ work: () throws -> T) throws -> T {
        OffMain.expect()
        // Before taking anything. What is nested, or done in a turn, belongs to a step that is under way.
        if !Self.writing, !Self.inTurn { try mark.letTurnPass(blocking: blocking) }
        if !lock.try() {
            guard blocking, pthread_main_np() == 0 else { throw ActivityStoreError.storeBusy }
            queueLock.withLock { queue += 1 }
            lock.lock()
            queueLock.withLock { queue -= 1 }
        }
        defer { lock.unlock() }
        if depth == 0 { try file.acquire(blocking: blocking) }
        depth += 1
        defer {
            depth -= 1
            if depth == 0 { file.release() }
        }
        return try Self.$writing.withValue(true, operation: work)
    }

    // MARK: A hold that belongs to a turn

    /// Set for the work of a turn and for tasks made in it. Opening a store there asks for the opening lock under
    /// the writer lock, and can wait forever for a process that has them the other way round.
    @TaskLocal static var inTurn = false

    /// Keeps other processes out until `letGo`, across suspensions and on any thread. Steps of this process still
    /// go through `locked`, one at a time, and their end no longer lets go of the file. Never waits:
    /// false means that a step is running, here or elsewhere.
    func tryHold() throws -> Bool {
        OffMain.expect()
        guard lock.try() else { return false }
        defer { lock.unlock() }
        if depth == 0 {
            do { try file.acquire(blocking: false) }
            catch ActivityStoreError.storeBusy { return false }
        }
        depth += 1
        return true
    }

    /// Once for each successful `tryHold`, on any thread.
    func letGo() {
        lock.withLock {
            precondition(depth > 0)
            depth -= 1
            if depth == 0 { file.release() }
        }
    }
}
