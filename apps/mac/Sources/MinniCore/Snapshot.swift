import Foundation
import CSQLite
import Darwin

@_silgen_name("flock") func fileLock(_ descriptor: Int32, _ operation: Int32) -> Int32

private let snapshotTables = ["events", "summaries", "conversations", "messages", "access_log"]
private let optionalSnapshotTables = ["event_observations", "forgotten_ranges", "forgotten_event_hashes"]
/// Every search table.
let snapshotFTS = ["events_fts", "summaries_fts", "messages_fts"]

public struct SnapshotInfo: Sendable {
    public let name: String
    public let bytes: Int64
    public let created: Date
    public let verified: Bool
}

final class StoreLease {
    private let descriptor: Int32

    init(directory: URL, exclusive: Bool) throws {
        let path = directory.appendingPathComponent("store.lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw MinniError.database("Cannot open store lock") }
        guard fileLock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw MinniError.database("Store is held by MinniApp or another process")
        }
        descriptor = fd
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    /// A shared lease that creates nothing and changes no permission. nil when there is no lock
    /// file, as in a copy: no store was opened for writing here.
    init?(readingIn directory: URL) throws {
        let fd = Darwin.open(directory.appendingPathComponent("store.lock").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CaptureReadError.uncertain("its lock file cannot be opened")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw CaptureReadError.uncertain("its lock file is not a file")
        }
        guard fileLock(fd, LOCK_SH | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw CaptureReadError.restoring
        }
        descriptor = fd
    }

    deinit { _ = fileLock(descriptor, LOCK_UN); Darwin.close(descriptor) }
}

private func snapshotConnection(_ url: URL, flags: Int32) throws -> OpaquePointer {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
        if let handle { sqlite3_close(handle) }
        throw MinniError.database("Cannot open snapshot database")
    }
    sqlite3_busy_timeout(handle, 1_000)
    if flags & SQLITE_OPEN_READONLY != 0 { bundled_sqlite_leave_log(handle) }
    return handle
}

private func scalar(_ sql: String, in db: OpaquePointer) throws -> String {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        throw MinniError.database("Snapshot query failed for \(sql): \(String(cString: sqlite3_errmsg(db)))")
    }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
        throw MinniError.database("Snapshot query returned no value")
    }
    return String(cString: value)
}

private func tableExists(_ table: String, in db: OpaquePointer) throws -> Bool {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", -1, &statement, nil) == SQLITE_OK,
          let statement else { throw MinniError.database("Snapshot schema query failed") }
    defer { sqlite3_finalize(statement) }
    _ = table.withCString { sqlite3_bind_text(statement, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    switch sqlite3_step(statement) {
    case SQLITE_ROW: return true
    case SQLITE_DONE: return false
    default: throw MinniError.database("Snapshot schema query failed")
    }
}

private func tableCounts(_ db: OpaquePointer) throws -> [String: Int64] {
    var result: [String: Int64] = [:]
    for table in snapshotTables {
        guard let count = Int64(try scalar("SELECT count(*) FROM \(table)", in: db)) else {
            throw MinniError.database("Invalid snapshot count")
        }
        result[table] = count
    }
    for table in optionalSnapshotTables {
        guard try tableExists(table, in: db) else { continue }
        guard let count = Int64(try scalar("SELECT count(*) FROM \(table)", in: db)) else {
            throw MinniError.database("Invalid snapshot count")
        }
        result[table] = count
    }
    return result
}

func verifySnapshot(_ url: URL, expected: [String: Int64]? = nil) throws -> [String: Int64] {
    let db = try snapshotConnection(url, flags: SQLITE_OPEN_READONLY)
    defer { sqlite3_close(db) }
    guard try scalar("PRAGMA quick_check", in: db) == "ok" else {
        throw MinniError.database("Snapshot quick_check failed")
    }
    let counts = try tableCounts(db)
    if let expected, counts != expected { throw MinniError.database("Snapshot row counts differ") }
    for table in snapshotFTS {
        var statement: OpaquePointer?
        let sql = "SELECT rowid FROM \(table) WHERE \(table) MATCH 'snapshot' LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw MinniError.database("Snapshot FTS query failed")
        }
        let code = sqlite3_step(statement)
        sqlite3_finalize(statement)
        guard code == SQLITE_ROW || code == SQLITE_DONE else {
            throw MinniError.database("Snapshot FTS query failed")
        }
    }
    return counts
}

private func snapshotName(_ name: String) -> Bool {
    name.range(of: #"^minni-[0-9]{8}T[0-9]{6}Z\.sqlite$"#, options: .regularExpression) != nil
}

private func snapshotArtifactName(_ name: String) -> Bool {
    for suffix in ["", ".partial", "-wal", "-shm", "-journal", ".partial-wal", ".partial-shm", ".partial-journal"] {
        if name.hasSuffix(suffix), snapshotName(String(name.dropLast(suffix.count))) { return true }
    }
    return false
}

private func snapshotStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return formatter.string(from: date)
}

func snapshotBackupTimeLimit(estimatedBytes: Double) -> TimeInterval {
    max(60, ceil(estimatedBytes / Double(128 * 1_024 * 1_024)) * 60)
}

extension StoreUpkeep {
    private var snapshotsDirectory: URL { directory.appendingPathComponent("snapshots", isDirectory: true) }

    private func prepareSnapshotsDirectory() throws {
        try FileManager.default.createDirectory(at: snapshotsDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshotsDirectory.path)
    }

    func withSnapshotMaintenance<T>(wait: Bool = true, _ body: () throws -> T) throws -> T {
        let path = directory.appendingPathComponent("snapshot.lock").path
        let fd = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw MinniError.database("Cannot open snapshot lock") }
        defer { _ = fileLock(fd, LOCK_UN); Darwin.close(fd) }
        // The lease that this holds keeps a restore from beginning.
        guard fileLock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else { throw StoreUpkeepError.locked }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        return try body()
    }

    func snapshotNow(keep: Int) throws -> SnapshotInfo {
        try withSnapshotMaintenance { try snapshotNowLocked(keep: keep) }
    }

    // Hooks and timeout override allow deterministic backup failure tests.
    func snapshotNowLocked(keep: Int = 3, at requestedDate: Date? = nil, stepPages: Int32 = 64,
                           stepHook: (() -> Void)? = nil, verificationHook: (() throws -> Void)? = nil,
                           backupTimeLimitOverride: TimeInterval? = nil) throws -> SnapshotInfo {
        let start = Date()
        var partial: URL?
        var failureStage = "setup"
        do {
            guard keep > 0 else { throw MinniError.invalid("snapshotKeep must be positive") }
            try prepareSnapshotsDirectory()
            var date = requestedDate ?? Date()
            var name = "minni-\(snapshotStamp(date)).sqlite"
            var final = snapshotsDirectory.appendingPathComponent(name)
            if requestedDate == nil && FileManager.default.fileExists(atPath: final.path) {
                let nextSecond = floor(date.timeIntervalSince1970) + 1
                Thread.sleep(forTimeInterval: max(0.01, nextSecond - date.timeIntervalSince1970 + 0.01))
                date = Date()
                name = "minni-\(snapshotStamp(date)).sqlite"
                final = snapshotsDirectory.appendingPathComponent(name)
            }
            guard !FileManager.default.fileExists(atPath: final.path) else {
                throw MinniError.invalid("Snapshot already exists for this second")
            }
            let pending = snapshotsDirectory.appendingPathComponent(name + ".partial")
            partial = pending
            let fd = Darwin.open(pending.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
            guard fd >= 0 else { throw MinniError.database("Cannot create partial snapshot") }
            Darwin.close(fd)
            let source = try snapshotConnection(directory.appendingPathComponent("minni.sqlite"), flags: SQLITE_OPEN_READONLY)
            defer { sqlite3_close(source) }
            guard sqlite3_exec(source, "BEGIN", nil, nil, nil) == SQLITE_OK else {
                throw MinniError.database("Cannot begin snapshot read transaction")
            }
            // Reading counts pins one WAL snapshot for every bounded backup step.
            try EventStore.requireCompleteForget(source, withCleanup: true)
            let expected = try tableCounts(source)
            failureStage = "backup"
            guard let pageCount = Double(try scalar("PRAGMA page_count", in: source)),
                  let pageSize = Double(try scalar("PRAGMA page_size", in: source)) else {
                throw MinniError.database("Cannot size snapshot backup")
            }
            let destination = try snapshotConnection(pending, flags: SQLITE_OPEN_READWRITE)
            let backup = sqlite3_backup_init(destination, "main", source, "main")
            guard let backup else {
                sqlite3_close(destination)
                throw MinniError.database("Snapshot backup init failed")
            }
            let deadline = Date().addingTimeInterval(backupTimeLimitOverride ?? snapshotBackupTimeLimit(estimatedBytes: pageCount * pageSize))
            var result: Int32 = SQLITE_OK
            repeat {
                result = sqlite3_backup_step(backup, stepPages)
                stepHook?()
                if result == SQLITE_BUSY || result == SQLITE_LOCKED { usleep(5_000) }
                if Date() > deadline && result != SQLITE_DONE { result = SQLITE_ABORT; break }
            } while result == SQLITE_OK || result == SQLITE_BUSY || result == SQLITE_LOCKED
            let finish = sqlite3_backup_finish(backup)
            let journalMode = result == SQLITE_DONE && finish == SQLITE_OK
                ? try? scalar("PRAGMA journal_mode=DELETE", in: destination) : nil
            let close = sqlite3_close(destination)
            guard result == SQLITE_DONE, finish == SQLITE_OK, journalMode?.lowercased() == "delete", close == SQLITE_OK else {
                throw MinniError.database("Snapshot backup failed")
            }
            guard sqlite3_exec(source, "ROLLBACK", nil, nil, nil) == SQLITE_OK else {
                throw MinniError.database("Cannot release snapshot read transaction")
            }
            for suffix in ["-wal", "-shm", "-journal"] {
                let sidecar = pending.path + suffix
                if FileManager.default.fileExists(atPath: sidecar) { try FileManager.default.removeItem(atPath: sidecar) }
            }
            failureStage = "verification"
            try verificationHook?()
            _ = try verifySnapshot(pending, expected: expected)
            failureStage = "promotion"
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
            try FileManager.default.moveItem(at: pending, to: final)
            partial = nil
            let info = try snapshotInfo(final)
            failureStage = "retention"
            try retainNewest(keep)
            appendSnapshotPerf(start: start, bytes: info.bytes, result: "ok")
            return info
        } catch {
            let bytes = partial.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value } ?? 0
            if let partial {
                for suffix in ["", "-wal", "-shm", "-journal"] {
                    try? FileManager.default.removeItem(atPath: partial.path + suffix)
                }
            }
            appendSnapshotPerf(start: start, bytes: bytes, result: "failed:\(failureStage)")
            throw error
        }
    }

    private func snapshotInfo(_ url: URL) throws -> SnapshotInfo {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let verified = (try? verifySnapshot(url)) != nil
        return SnapshotInfo(name: url.lastPathComponent, bytes: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                            created: attributes[.creationDate] as? Date ?? Date.distantPast, verified: verified)
    }

    func snapshots() throws -> [SnapshotInfo] {
        guard FileManager.default.fileExists(atPath: snapshotsDirectory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: snapshotsDirectory, includingPropertiesForKeys: nil)
            .filter { snapshotName($0.lastPathComponent) }
            .map(snapshotInfo)
            .sorted { $0.name > $1.name }
    }

    func snapshotIfDue(intervalHours: Int, keep: Int, now: Date) throws -> SnapshotInfo? {
        guard intervalHours > 0 else { throw MinniError.invalid("snapshotIntervalHours must be positive") }
        return try withSnapshotMaintenance {
            let newest = try snapshots().first { $0.verified }
            if let newest, now.timeIntervalSince(newest.created) < Double(intervalHours) * 3_600 { return nil }
            return try snapshotNowLocked(keep: keep)
        }
    }

    private func retainNewest(_ keep: Int) throws {
        let verified = try snapshots().filter(\.verified)
        for old in verified.dropFirst(keep) {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = snapshotsDirectory.appendingPathComponent(old.name + suffix)
                if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
            }
        }
    }

    func removeSnapshots(where isGoing: (String) -> Bool) throws {
        guard FileManager.default.fileExists(atPath: snapshotsDirectory.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: snapshotsDirectory, includingPropertiesForKeys: nil)
        where snapshotArtifactName(file.lastPathComponent) && isGoing(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
    }

    func snapshotFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: snapshotsDirectory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: snapshotsDirectory, includingPropertiesForKeys: nil).filter { snapshotName($0.lastPathComponent) }
    }

    var keptSnapshots: Int { (try? DataDirectory.loadConfig(at: directory).snapshotKeep) ?? 3 }

    /// Step 8 of a Forget. The log is empty and no writer can write, so the file alone is the whole store, and a clone
    /// of it takes no time and no space. Only when the new snapshot is in place do the older ones go.
    func replaceSnapshots(_ connection: StoreConnection) throws -> URL {
        let start = Date()
        try prepareSnapshotsDirectory()
        var date = start, final: URL
        repeat {
            final = snapshotsDirectory.appendingPathComponent("minni-\(snapshotStamp(date)).sqlite")
            date += 1
        } while FileManager.default.fileExists(atPath: final.path)
        let partial = URL(fileURLWithPath: final.path + ".partial")
        try removeSnapshots { $0.contains(".partial") }

        var problem: Int32 = 0, isCloned = false
        let end = Date().addingTimeInterval(patience)
        while !isCloned && problem == 0 {
            guard Date() <= end else { throw MinniError.database(Self.textNotCleared) }
            // A capture can come in between the two. Then the log is not empty, and this tries again.
            guard try connection.emptyLog() else { usleep(10_000); continue }
            isCloned = try connection.turn(patience: patience) {
                guard connection.logSize == 0 else { return false }
                guard clonefile(file.path, partial.path, UInt32(CLONE_NOFOLLOW)) == 0 else { problem = errno; return false }
                return true
            }
        }
        if !isCloned {
            // The disk cannot clone. Copy the store the slower way; captures go on meanwhile.
            guard problem == ENOTSUP || problem == EXDEV else { throw MinniError.database("The new snapshot could not be made") }
            try copyStore(to: partial)
        }
        do {
            // The notes about this Forget are in the copy too. And a snapshot is one file without a log.
            let copy = try StoreConnection(partial, keepsLog: false)
            try copy.exec("DELETE FROM pending_forget; DELETE FROM cleanup")
            guard try copy.text("PRAGMA journal_mode=DELETE")?.lowercased() == "delete" else { throw MinniError.database("The new snapshot could not be finished") }
        }
        // A clone has the store's date. `snapshotIfDue` goes by this one.
        try FileManager.default.setAttributes([.posixPermissions: 0o600, .creationDate: start, .modificationDate: start], ofItemAtPath: partial.path)
        try FileManager.default.moveItem(at: partial, to: final)
        try removeSnapshots { $0 != final.lastPathComponent }
        let size = (try? FileManager.default.attributesOfItem(atPath: final.path)[.size] as? NSNumber)?.int64Value ?? 0
        appendSnapshotPerf(start: start, bytes: size, result: "ok")
        return final
    }

    private func copyStore(to partial: URL) throws {
        let source = try snapshotConnection(file, flags: SQLITE_OPEN_READONLY), target = try snapshotConnection(partial, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close(source); sqlite3_close(target) }
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else { throw MinniError.database("Snapshot backup init failed") }
        var code: Int32 = SQLITE_OK
        while code == SQLITE_OK || code == SQLITE_BUSY || code == SQLITE_LOCKED {
            code = sqlite3_backup_step(backup, 256)
            if code != SQLITE_OK { usleep(5_000) }
        }
        guard sqlite3_backup_finish(backup) == SQLITE_OK, code == SQLITE_DONE else { throw MinniError.database("Snapshot backup failed") }
    }

    /// Checking a large snapshot takes many seconds, so a Forget does not wait for it. If it is bad, another is taken,
    /// now or, if the store is closed by then, when the next one is due: only a checked one counts. The bad one stays
    /// until there is a better one.
    func checkLater(_ snapshot: URL) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard FileManager.default.fileExists(atPath: snapshot.path), (try? verifySnapshot(snapshot)) == nil,
                  FileManager.default.fileExists(atPath: snapshot.path), let self else { return }
            _ = try? self.withSnapshotMaintenance {
                guard FileManager.default.fileExists(atPath: snapshot.path) else { return }
                _ = try self.snapshotNowLocked(keep: self.keptSnapshots)
                try FileManager.default.removeItem(at: snapshot)
            }
        }
    }

    func withRestoreCopies(_ work: (URL) throws -> Void) throws {
        for folder in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where folder.lastPathComponent.hasPrefix("pre-restore-") {
            let folderValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard folderValues.isDirectory == true, folderValues.isSymbolicLink != true else {
                throw MinniError.database("A restore copy could not be cleaned; forget is incomplete")
            }
            let copy = folder.appendingPathComponent("minni.sqlite")
            guard FileManager.default.fileExists(atPath: copy.path) else {
                // An empty folder holds no data; anything else without a store is kept and blocks.
                if (try FileManager.default.contentsOfDirectory(atPath: folder.path)).isEmpty {
                    try FileManager.default.removeItem(at: folder)
                    continue
                }
                throw MinniError.database("A restore copy could not be cleaned; forget is incomplete")
            }
            guard try copy.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw MinniError.database("A restore copy could not be cleaned; forget is incomplete")
            }
            do { try work(copy) }
            catch { throw MinniError.database("A restore copy could not be cleaned; forget is incomplete: \(error)") }
        }
    }

    private func appendSnapshotPerf(start: Date, bytes: Int64, result: String) {
        let line = String(format: "snapshot_ms=%.1f snapshot_bytes=%lld snapshot_result=%@\n",
                          Date().timeIntervalSince(start) * 1_000, bytes, result)
        let path = directory.appendingPathComponent("perf.log").path
        let fd = Darwin.open(path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = line.withCString { Darwin.write(fd, $0, strlen($0)) }
    }
}

extension EventStore {
    /// Throws while rows of a Forget are being deleted. `withCleanup`: also until the search index, the unused parts of
    /// pages and the snapshots are cleared, for whoever reads those.
    static func requireCompleteForget(_ db: OpaquePointer, withCleanup: Bool = false) throws {
        if try tableExists("pending_forget", in: db),
           try scalar("SELECT EXISTS(SELECT 1 FROM pending_forget" + (withCleanup ? ")" : " WHERE work IS NOT NULL AND work<>'\(StoreUpkeep.deletedMark)')"), in: db) != "0" {
            throw CaptureReadError.finishingForget
        }
        if withCleanup, try tableExists("cleanup", in: db),
           try scalar("SELECT EXISTS(SELECT 1 FROM cleanup WHERE step<>'\(StoreUpkeep.Step.unclear.rawValue)')", in: db) != "0" {
            throw CaptureReadError.finishingForget
        }
    }

    private func writable() throws -> StoreUpkeep {
        try requireWritable()
        try MainThreadRule.check(directory)
        return upkeep!
    }
    public func snapshotNow(keep: Int = 3) throws -> SnapshotInfo { try writable().snapshotNow(keep: keep) }
    public func snapshots() throws -> [SnapshotInfo] { try writable().snapshots() }
    public func snapshotIfDue(intervalHours: Int = 6, keep: Int = 3, now: Date = Date()) throws -> SnapshotInfo? {
        try writable().snapshotIfDue(intervalHours: intervalHours, keep: keep, now: now)
    }
    /// Finishes an interrupted Forget and waits for it. Never starts a new deletion.
    /// With `waiting` false it returns if another process is already finishing it.
    public func finishForget(waiting: Bool) throws {
        let upkeep = try writable()
        try Self.sayingWhy { try upkeep.finishForget(waiting: waiting) }
    }
    public func finishForget() throws { try finishForget(waiting: true) }
    /// Asks for the one clean that a store needs after builds that left deleted text in its file. Returns at once; the
    /// work goes on in the background, also after a restart. Only for the capture agent, and only once the agent itself
    /// is a build that clears: an older one keeps leaving text behind, and the store would not be clean.
    public func cleanOnce() throws {
        let upkeep = try writable()
        try Self.sayingWhy { try upkeep.cleanOnce() }
    }
    /// The library's own errors keep their one public type.
    static func sayingWhy<T>(_ work: () throws -> T) throws -> T {
        do { return try work() }
        catch let error as StoreUpkeepError { throw MinniError.database(error.description) }
        catch let error as SQLiteFailure { throw MinniError.database(error.description) }
    }
    @discardableResult
    func retractingMutation(_ request: RestoreCopy.Retraction, preSnapshot: Bool = false, beforeDeletion: () throws -> Void = {}) throws -> Int {
        let upkeep = try writable()
        return try Self.sayingWhy { try upkeep.forget(request, preSnapshot: preSnapshot, beforeDeletion: beforeDeletion) }
    }
    /// For tests: `check` gets the name of each step after each of its turns, when others can write.
    package func watching(_ check: @escaping (String) -> Void) { upkeep?.afterTurn = check }
    /// For tests: so short that no Forget of more than a few rows is done in one turn.
    package func deleteInShortTurns() { upkeep?.deletionTurn = 0.001 }
    package func hasPendingForget() throws -> Bool { try writable().hasUnfinishedForget() }
    @discardableResult func clearLog() throws -> Bool { try writable().clearLog(); return true }
}

public enum SnapshotRestore {
    /// A snapshot made before a Forget holds what it forgot. Those are replaced when the Forget is done, and until then
    /// none is restored. A store that cannot be read does not prevent its own replacement.
    private static func requireFinishedForget(_ directory: URL) throws {
        let problem = MinniError.invalid("The store is not finished with a Forget or its first clean, so no snapshot can be restored yet. The capture agent finishes it while it runs.")
        if [0, 2, 3].contains(EventStore.noticeSize(in: directory)) { throw problem }
        let live = directory.appendingPathComponent("minni.sqlite")
        guard FileManager.default.fileExists(atPath: live.path), let db = try? snapshotConnection(live, flags: SQLITE_OPEN_READONLY) else { return }
        defer { sqlite3_close(db) }
        do { try EventStore.requireCompleteForget(db, withCleanup: true) }
        catch is CaptureReadError { throw problem }
        catch { return }
    }

    public static func restore(_ name: String, directory: URL = DataDirectory.url()) throws {
        guard snapshotName(name) else { throw MinniError.invalid("Invalid snapshot name") }
        try DataDirectory.prepare(directory)
        let lease = try StoreLease(directory: directory, exclusive: true)
        _ = lease
        let manager = directory.appendingPathComponent("snapshots", isDirectory: true)
        let source = manager.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: source.path) else { throw MinniError.invalid("Snapshot not found") }
        try requireFinishedForget(directory)
        let expected = try verifySnapshot(source)
        let live = directory.appendingPathComponent("minni.sqlite")
        let staged = directory.appendingPathComponent("minni.sqlite.restore-partial")
        guard !FileManager.default.fileExists(atPath: staged.path) else { throw MinniError.database("Restore staging file exists") }
        try FileManager.default.copyItem(at: source, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        _ = try verifySnapshot(staged, expected: expected)
        let pre = directory.appendingPathComponent("pre-restore-\(snapshotStamp(Date()))", isDirectory: true)
        guard !FileManager.default.fileExists(atPath: pre.path) else { throw MinniError.database("Pre-restore directory exists") }
        try FileManager.default.createDirectory(at: pre, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var moved: [(URL, URL)] = []
        do {
            for suffix in ["", "-wal", "-shm"] {
                let current = URL(fileURLWithPath: live.path + suffix)
                if FileManager.default.fileExists(atPath: current.path) {
                    let old = pre.appendingPathComponent(current.lastPathComponent)
                    try FileManager.default.moveItem(at: current, to: old)
                    moved.append((old, current))
                }
            }
            try FileManager.default.moveItem(at: staged, to: live)
            _ = try verifySnapshot(live, expected: expected)
        } catch {
            var rollbackFailed = false
            if FileManager.default.fileExists(atPath: live.path) {
                do { try FileManager.default.removeItem(at: live) } catch { rollbackFailed = true }
            }
            for (old, current) in moved.reversed() {
                do { try FileManager.default.moveItem(at: old, to: current) } catch { rollbackFailed = true }
            }
            if rollbackFailed {
                throw MinniError.database("Restore failed and rollback was incomplete; prior store is in \(pre.lastPathComponent)")
            }
            throw error
        }
        if moved.isEmpty { try? FileManager.default.removeItem(at: pre) }
        // Keep the replaced store: it may hold newer data. Forgets are applied to it;
        // discarding it requires the device-owner-gated CLI command.
    }
}
