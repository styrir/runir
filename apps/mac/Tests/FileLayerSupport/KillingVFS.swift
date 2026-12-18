import Darwin
import Foundation
import CSQLite

/// Kills this process just before SQLite changes a file for the n-th time, as
/// a crash or a forced quit would. Only for a child process of a test.
///
/// It stands in for SQLite's default file layer and passes everything on to it,
/// so the store under test needs no change. Several threads may use it.
public enum KillingVFS {
    public struct Target: Codable {
        /// Which change to die before, counted from 1. 0 only counts.
        public var change: Int
        /// Count only writes to the database itself, which is where SQLite
        /// copies its log back to, and not those to the log.
        public var mainFileOnly: Bool
        public init(change: Int, mainFileOnly: Bool) { self.change = change; self.mainFileOnly = mainFileOnly }
    }

    nonisolated(unsafe) public private(set) static var changes = 0
    /// How many temporary files SQLite opened.
    nonisolated(unsafe) public private(set) static var temporaryFiles = 0
    nonisolated(unsafe) private static var target = Target(change: 0, mainFileOnly: false)
    nonisolated(unsafe) private static var original = sqlite3_vfs_find(nil)!
    nonisolated(unsafe) private static var methods: [UnsafeMutableRawPointer: UnsafePointer<sqlite3_io_methods>] = [:]
    private static let lock = NSRecursiveLock()
    nonisolated(unsafe) private static var mainFiles: Set<UnsafeMutableRawPointer> = []

    public static func install(_ target: Target) {
        self.target = target
        let vfs = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        vfs.initialize(to: original.pointee)
        vfs.pointee.zName = UnsafePointer(strdup("killing"))
        vfs.pointee.pNext = nil
        vfs.pointee.xOpen = { _, name, file, flags, outFlags in
            let temporary = SQLITE_OPEN_DELETEONCLOSE | SQLITE_OPEN_TEMP_DB | SQLITE_OPEN_TEMP_JOURNAL | SQLITE_OPEN_TRANSIENT_DB | SQLITE_OPEN_SUBJOURNAL
            if name == nil || flags & temporary != 0 { KillingVFS.lock.withLock { KillingVFS.temporaryFiles += 1 } }
            let code = KillingVFS.original.pointee.xOpen(KillingVFS.original, name, file, flags, outFlags)
            if let file, code == SQLITE_OK { KillingVFS.wrap(file, isMain: flags & SQLITE_OPEN_MAIN_DB != 0) }
            return code
        }
        vfs.pointee.xDelete = { _, name, sync in
            KillingVFS.change(isMain: false)
            return KillingVFS.original.pointee.xDelete(KillingVFS.original, name, sync)
        }
        sqlite3_vfs_register(vfs, 1)
    }

    private static func change(isMain: Bool) {
        guard isMain || !target.mainFileOnly else { return }
        let isDue = lock.withLock { changes += 1; return changes == target.change }
        guard isDue else { return }
        kill(getpid(), SIGKILL)
        // On a busy Mac the call can return before the end comes, and the change would still be made.
        while true { pause() }
    }

    private static func wrap(_ file: UnsafeMutablePointer<sqlite3_file>, isMain: Bool) {
        guard let own = file.pointee.pMethods else { return }
        lock.lock(); defer { lock.unlock() }
        let key = UnsafeMutableRawPointer(file)
        methods[key] = own
        if isMain { mainFiles.insert(key) } else { mainFiles.remove(key) }
        let wrapped = UnsafeMutablePointer<sqlite3_io_methods>.allocate(capacity: 1)
        wrapped.initialize(to: own.pointee)
        wrapped.pointee.xWrite = { file, bytes, count, offset in KillingVFS.changing(file).xWrite(file, bytes, count, offset) }
        wrapped.pointee.xTruncate = { file, size in KillingVFS.changing(file).xTruncate(file, size) }
        wrapped.pointee.xSync = { file, flags in KillingVFS.changing(file).xSync(file, flags) }
        file.pointee.pMethods = UnsafePointer(wrapped)
    }

    /// Counts a change to the file and gives SQLite's own functions for it.
    private static func changing(_ file: UnsafeMutablePointer<sqlite3_file>?) -> sqlite3_io_methods {
        let key = UnsafeMutableRawPointer(file!)
        let (own, isMain) = lock.withLock { (methods[key]!, mainFiles.contains(key)) }
        change(isMain: isMain)
        return own.pointee
    }
}
