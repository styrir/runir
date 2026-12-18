import Foundation
import CSQLite

public enum ForgetScope: Hashable, Sendable {
    /// `.t3Code` takes the records of other sources that name it, or that T3 Code's links label (Pi, Grok Build), and nothing
    /// else that may have come from there. Only what began before the confirmation goes, on every round: that is the caller's rule, kept by `forget(_:before:)`; a plain `forget(_:)` has no such bound.
    case source(SourceID)
    /// Milliseconds since 1970, end excluded. Takes every record that overlaps
    /// it, including one that started before or ended after.
    case timeMs(Range<Int64>)
    /// Only records attributed to the project when Forget runs.
    case project(String)
}

/// Whether the text of deleted records is gone from the store's file. The
/// records themselves are gone, and cannot be found, in every case.
public enum Erasure: Equatable, Sendable {
    case complete
    /// Another connection was using the store, or another thread is clearing the
    /// file already. The next ingest, the next launch or `finishErasing()` completes it.
    case waiting
    /// SQLite could not rewrite the file, for instance because the disk is full.
    /// Retried at the same moments, but someone may have to act first.
    case failed(code: Int32)

    /// What to tell the owner, or nil if there is nothing left to do. Names no
    /// record, project or path.
    public var explanation: String? {
        let reason: String
        switch self {
        case .complete: return nil
        case .waiting: reason = "Something else is using the store"
        case .failed(let code):
            reason = code & 0xFF == SQLITE_FULL ? "The disk is full" : "The store’s file could not be rewritten (error \(code))"
        }
        return "Forgotten activity is hidden, but its text is still on this disk. \(reason). Rúnir tries again at the next update and the next launch."
    }
}

public struct ForgetResult: Equatable, Sendable {
    public let removed: Int
    public let erasure: Erasure
    package init(removed: Int, erasure: Erasure) { self.removed = removed; self.erasure = erasure }
    public var erased: Bool { erasure == .complete }
}

extension ActivityStore {
    /// Deletes records, their text and their place in the search index, then
    /// rewrites the file so the text cannot be recovered from it. The records
    /// do not come back when their source is read again. Source files are not touched.
    @discardableResult
    public func forget(_ scope: ForgetScope) throws -> ForgetResult {
        let (condition, values) = Self.matching(scope)
        return try remove(where: condition, values, remember: true)
    }

    /// For a Forget that was cut off and is finished later: takes only what begins before the moment the owner
    /// confirmed it, whether it was stored before or after the interruption. Everything since is kept, and is
    /// not remembered as forgotten.
    package func forget(_ scope: ForgetScope, before confirmedMs: Int64) throws -> ForgetResult {
        let (condition, values) = Self.matching(scope)
        return try remove(where: "(\(condition)) AND +start_ms<?", values + [.integer(confirmedMs)], remember: true)
    }

    /// How many matching records begin before that moment, and how many at it or later. Counts the rows themselves,
    /// so also captured ones that screens do not get to see while a Forget of them is unfinished.
    package func count(_ scope: ForgetScope, around confirmedMs: Int64) throws -> (before: Int, since: Int) {
        let (condition, values) = Self.matching(scope)
        return try reading { database in
            func count(_ comparison: String) throws -> Int {
                Int(try database.integer("SELECT count(*) FROM main.records WHERE (\(condition)) AND +start_ms\(comparison)?",
                                         values + [.integer(confirmedMs)]))
            }
            return (try count("<"), try count(">="))
        }
    }

    /// The plus sign before `start_ms` above leaves the choice of index to this.
    private static func matching(_ scope: ForgetScope) -> (condition: String, values: [SQLiteValue]) {
        switch scope {
        case .source(.t3Code): (SourceID.isT3Code(), [])
        case .source(let source): ("source=?", [.text(source.rawValue)])
        case .project(let id): ("project_id=?", [.text(canonicalName(id))])
        case .timeMs(let range): overlapping(range)
        }
    }

    /// Completes an erasure that was held up. Safe to call at any time, also while
    /// another thread uses the store. Returns true when no deleted text
    /// is left in the file, false if another connection is still in the way.
    /// Throws if the file cannot be rewritten for any other reason.
    @discardableResult
    public func finishErasing() throws -> Bool {
        switch try erase() {
        case .complete: return true
        case .waiting: return false
        case .failed(let code): throw ActivityStoreError.database(code: code)
        }
    }

    /// Works in steps and lets other writers in between them: at 500,000 records
    /// each takes a few seconds, and all of them together too long to wait for.
    /// Killed anywhere, it leaves the note that an erasure is due, and the next
    /// launch starts over.
    ///
    /// With `waiting` false it leaves the work to another thread that is at it.
    package func erase(waiting: Bool = true) throws -> Erasure {
        if waiting { eraseLock.lock() } else if !eraseLock.try() { return .waiting }
        defer { eraseLock.unlock() }
        return try clearFile()
    }

    /// Only with `eraseLock`.
    private func clearFile() throws -> Erasure {
        do {
            // More may be deleted between the steps; then go round again.
            for _ in 0..<3 {
                guard let generation = try locked({ try Self.pendingErasure(database) }) else { return .complete }
                // FTS5 only marks deleted words as deleted. Rebuilding makes the index
                // from the remaining records alone.
                try step { try database.transaction { try rebuildIndex() } }
                guard try rewriteFile() else { return .waiting }
                try locked { try clearErasures(through: generation) }
            }
            return try locked { try Self.pendingErasure(database) } == nil ? .complete : .waiting
        } catch ActivityStoreError.database(let code) {
            let inUse = [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xFF)
            return inUse ? .waiting : .failed(code: code)
        }
    }

    /// Keeps other writers out while `work` runs, then leaves them a gap as long as
    /// that took, up to half a second. One in this process gets its turn also
    /// when the Mac is too busy to wake it in time. Not for use inside `locked`,
    /// where there is no gap.
    private func step<T>(_ work: () throws -> T) throws -> T {
        let start = ContinuousClock.now
        defer {
            let end = ContinuousClock.now
            usleep(useconds_t(min((end - start) / .microseconds(1), 500_000)))
            while isAwaited, ContinuousClock.now - end < .seconds(5) { usleep(1000) }
        }
        return try locked(work)
    }

    /// Use it inside a transaction. FTS5 collects 1 MB of words before it writes
    /// them, and merges what it wrote over and over. With 16 MB a large index takes
    /// a third of the time. FTS5 has that setting in its source and not in its
    /// documentation, so a version without it is fine too.
    private func rebuildIndex() throws {
        let setting = "INSERT INTO records_fts(records_fts, rank) VALUES('hashsize', "
        let isSet = (try? database.execute(setting + "16777216)")) != nil
        try database.execute("INSERT INTO records_fts(records_fts) VALUES('rebuild')")
        if isSet { try database.execute(setting + "1048576)") }
    }

    /// The latest deletion whose text may still be in the file.
    func pendingErasure() throws -> Int64? {
        try reading(Self.pendingErasure)
    }

    private static func pendingErasure(_ database: SQLiteConnection) throws -> Int64? {
        try database.query("SELECT max(generation) FROM erasures") { $0.integer(0) }.first ?? nil
    }

    /// Returns false if a reader kept the old pages in the write-ahead log.
    func rewriteFile() throws -> Bool {
        // VACUUM writes a new file from the remaining records, into the log.
        // Checkpoints copy it over the old one and then empty the log, which
        // would otherwise still hold the old pages. The first does the bulk
        // without disturbing readers; the second has to keep them out.
        try step {
            try database.execute("VACUUM")
            _ = try database.integer("PRAGMA wal_checkpoint(PASSIVE)")
        }
        return try locked {
            try searching { _ in
                try reading { _ in try database.integer("PRAGMA wal_checkpoint(TRUNCATE)") == 0 }
            }
        }
    }

    /// Only for erasures seen before the rewrite began: a later deletion's text
    /// may have missed it.
    func clearErasures(through generation: Int64) throws {
        try database.run("DELETE FROM erasures WHERE generation<=?", [.integer(generation)])
    }

    /// Part of every transaction that deletes records. `forgotten` holds the
    /// folders of records the owner forgot: the resolver then drops
    /// what it had learned from those alone and keeps the rest.
    static func requireErasure(in database: SQLiteConnection, forgetting forgotten: [String?]) throws {
        try ProjectResolver.forget(database, removed: forgotten)
        try database.execute("INSERT INTO erasures DEFAULT VALUES")
    }

    func remove(where condition: String, _ values: [SQLiteValue], remember: Bool) throws -> ForgetResult {
        // Claimed first, or an ingest that gets in right after the deletion would do the
        // clearing and be held up by it. The deletion itself does not wait for another's.
        var isClaimed = eraseLock.try()
        defer { if isClaimed { eraseLock.unlock() } }
        let removed = try step {
            try database.transaction { try delete(where: condition, values, remember: remember) }
        }
        if !isClaimed { eraseLock.lock(); isClaimed = true }
        return ForgetResult(removed: removed, erasure: try clearFile())
    }

    /// Use it inside a transaction, and `erase` after.
    func delete(where condition: String, _ values: [SQLiteValue], remember: Bool) throws -> Int {
        if remember {
            // Sorted, because ids are hashes: otherwise each one lands on another page.
            // The plus keeps SQLite from sorting by looking up every record there is.
            try database.run("INSERT OR IGNORE INTO forgotten(id) SELECT id FROM records WHERE \(condition) ORDER BY +id", values)
            // A cursor can hold the session's folder and branch, and a hash that
            // covers these records' words. The inputs they came from start over.
            try database.run("""
                DELETE FROM cursors WHERE (source, input_id) IN (SELECT source, original_path FROM records WHERE \(condition))
                """, values)
            // Any other file of the source may have a copy. Without state and
            // hash it is still known to be read for as long as nobody writes to it.
            // See `SourceInput.bareID` for what it is called from now on.
            let sources = "(SELECT DISTINCT source FROM records WHERE \(condition))"
            try database.run("""
                UPDATE OR REPLACE cursors SET state=NULL, digest=NULL, input_id='~' || input_identity
                WHERE stamp IS NOT NULL AND input_identity IS NOT NULL AND source IN \(sources)
                """, values)
            // Drops what an ingest has in hand now: its cursor would bring both back.
            try database.run("""
                INSERT INTO cursor_resets(source, count) SELECT DISTINCT source, 1 FROM records WHERE \(condition)
                ON CONFLICT(source) DO UPDATE SET count=count+1
                """, values)
        }
        // Deletions by the source are routine, and leave the evidence be.
        let affected = remember ? try database.query(
            "SELECT DISTINCT working_folder FROM records WHERE \(condition)",
            values) { $0.text(0) } : []
        let removed = try deleteRecords(where: condition, values)
        if removed > 0 { try Self.requireErasure(in: database, forgetting: affected) }
        return removed
    }

    /// A trigger takes each deleted record out of the text index. That costs several
    /// times what indexing a record does, so when over an eighth of them go the
    /// index is made again from the rest, with the trigger away until then. All in the caller's
    /// transaction: nobody else sees the store without it, also after a crash.
    private func deleteRecords(where condition: String, _ values: [SQLiteValue]) throws -> Int {
        let deletion = "DELETE FROM records WHERE \(condition)"
        let going = try database.integer("SELECT count(*) FROM records WHERE \(condition)", values)
        guard try going * 8 > database.integer("SELECT count(*) FROM records"),
              let trigger = try database.query("SELECT sql FROM main.sqlite_schema WHERE type='trigger' AND name='records_delete'", [], { $0.text(0) }).first ?? nil
        else { return try database.run(deletion, values) }
        try database.execute("DROP TRIGGER main.records_delete")
        let removed = try database.run(deletion, values)
        try database.execute(trigger)
        try rebuildIndex()
        return removed
    }
}
