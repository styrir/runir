import CPageLayout
import CSQLite
import Darwin
import Foundation

/// Forget, expiry and clearing of one store. Everything runs in short write turns on connections of its own, so that
/// captures and reads go on beside it, and everything can be stopped after any turn and continued later by
/// whichever writer runs then, also after a kill.
///
/// The order of a Forget, which must not change:
/// 1. Check the free disk space, and look for matches with a plain read. Without any, nothing is touched.
/// 2. Record the request (`pending_forget`). From here the store is not read.
/// 3. Clean the copies that restores left.
/// 4. Delete the matching rows. The turn that deletes the last of them also takes the app or site out of the request
///    and notes what is left to do (`cleanup`). Reads go on from here: no query can return a deleted row.
/// 5. Merge the search index, always: it keeps the words of deleted rows until then. Then count what is marked as
///    deleted in it, and go on until that is nothing.
/// 6. Clear unused bytes (`PageClearing`), and look again at what others write meanwhile. A run that was interrupted
///    starts at the beginning, and finds less to write.
/// 7. Empty the log.
/// 8. Put a copy of the clean store in place of the snapshots, which still hold the deleted rows.
/// 9. Delete the notes of steps 2 and 4. Only now is the Forget done.
final class StoreUpkeep: @unchecked Sendable {
    /// Work ended because the store was closed. It continues when a writer opens the store again.
    private struct Stopped: Error {}

    static let textNotCleared = "The items were removed, but their text could not be cleared from the disk yet because the store is in use. Forget them again to finish."
    static let notConfirmed = "Forget removed the items, but could not confirm that every page is clear"

    let directory: URL
    let file: URL
    /// The store's turn among its users in this process, and its lease among processes. Held until the store is closed
    /// and work in the background has ended.
    private var turn: StoreTurns.Turn?
    private var lease: StoreLease?
    /// How long one step waits for another writer, or for a reader to let go of the log.
    var patience: TimeInterval = 10
    /// Longer than the other turns: the store is not shown until these are done.
    var deletionTurn: TimeInterval = 0.08
    /// How long one turn of the clearing looks at pages.
    var clearingTurn: TimeInterval = 0.035
    /// Only for tests: instead of `turnLimit`.
    var mergeTurns: Int?
    /// Tests pretend that the disk is full.
    var freeSpace: (URL) throws -> Int64 = { directory in
        var volume = statfs()
        guard statfs(directory.path, &volume) == 0 else { throw MinniError.database("The free disk space could not be read") }
        return Int64(volume.f_bavail) * Int64(volume.f_bsize)
    }
    var whenRemoved: ((Int) -> Void)?
    /// Tests look at the store between two turns.
    var afterTurn: ((String) -> Void)?

    private let lock = NSLock()
    private var isStopped = false, isWorking = false
    private var isUnfinished = false
    private var nextTry = Date.distantPast
    private var pause: TimeInterval = 0
    private var timer: DispatchSourceTimer?

    init(directory: URL, turn: StoreTurns.Turn, lease: StoreLease) {
        self.directory = directory
        self.turn = turn
        self.lease = lease
        file = directory.appendingPathComponent("minni.sqlite")
    }

    // MARK: In the background

    /// Continues what an earlier writer left, now and whenever another one dies. Opening a store never waits for it.
    func start() {
        let connection = try? StoreConnection(file)
        if let connection, let pending = try? pending(connection) {
            if case .unreadable = pending { quarantine() } else { isUnfinished = pending != .none }
            if (try? cleanup(connection)) ?? nil != nil { isUnfinished = true }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [self] in continueInBackground() }
        self.timer = timer
        timer.resume()
    }

    /// Ends work in the background after its current turn. Never waits.
    func stop() {
        timer?.cancel()
        timer = nil
        lock.withLock {
            isStopped = true
            if !isWorking { (turn, lease) = (nil, nil) }
        }
    }

    var isWorkingInBackground: Bool { lock.withLock { isWorking } }

    private func continueInBackground() {
        // While there is nothing to do this only looks at a file's size. Even a SELECT would write to `-shm`.
        let isDue = lock.withLock {
            isWorking = !isStopped && (isUnfinished || noticeIsDue) && Date() >= nextTry
            return isWorking
        }
        guard isDue else { return }
        defer {
            lock.withLock {
                isWorking = false
                if isStopped { (turn, lease) = (nil, nil) }
            }
        }
        do {
            try withSnapshotMaintenance(wait: false) {
                let connection = try StoreConnection(file)
                if try cleanup(connection)?.step == .copies { try requireFreeSpace(rows: .max) }
                try finish(connection, again: true)
            }
            lock.withLock { pause = 0 }
        } catch is Stopped {
        } catch StoreUpkeepError.locked {
            // Someone is at it. Look again soon, in case that one dies.
        } catch { waitLonger(after: error) }
    }

    /// What failed once often fails again: a full disk, a reader that stays. So each pause before the next try is longer.
    /// A page that could not be confirmed is worth another look only after other writes have changed it, and each look
    /// goes through the whole store.
    private func waitLonger(after error: Error) {
        lock.withLock {
            if case StoreUpkeepError.unclear = error { pause = min(max(600, pause * 2), 86_400) }
            else { pause = min(max(1, pause * 2), 300) }
            nextTry = Date().addingTimeInterval(pause)
        }
    }

    /// `isNew` work starts at once; what is left of older work keeps its pause.
    private func setUnfinished(_ value: Bool, isNew: Bool = false) {
        lock.withLock {
            isUnfinished = value
            if isNew { nextTry = .distantPast; pause = 0 }
        }
    }

    /// Leaves room for other writers, and stops here if the store was closed. One that waits looks again every
    /// 10 ms, so this is long enough for it to get its turn.
    private func leaveRoom(_ step: String) throws {
        afterTurn?(step)
        if lock.withLock({ isStopped }) { throw Stopped() }
        usleep(12_000)
    }
    /// The same, and keeps the log short.
    private func leaveRoom(_ step: String, _ connection: StoreConnection) throws {
        try leaveRoom(step)
        guard connection.logSize > Self.logLimit, try !connection.emptyLog(), connection.logSize > Self.logCap else { return }
        // A reader holds the log, and it would only grow.
        guard try emptyLog(connection) else { throw MinniError.database(Self.textNotCleared) }
    }

    /// The log is emptied when it passes the first size. Past the second, work pauses until that succeeds.
    static let logLimit: Int64 = 8 << 20, logCap: Int64 = 64 << 20

    /// Tries for `patience` seconds.
    private func emptyLog(_ connection: StoreConnection) throws -> Bool {
        let end = Date().addingTimeInterval(patience)
        while true {
            if try connection.emptyLog() { return true }
            guard Date() < end else { return false }
            if lock.withLock({ isStopped }) { throw Stopped() }
            usleep(20_000)
        }
    }

    func clearLog() throws {
        guard try emptyLog(StoreConnection(file)) else { throw MinniError.database(Self.textNotCleared) }
    }

    // MARK: What is recorded

    /// The request while rows are being deleted. Rows after `through` came later and stay.
    private struct PendingForget: Codable, Equatable {
        let request: RestoreCopy.Retraction
        var through: [String: Int64] = [:]
        /// Earlier builds kept their place here.
        var after: [String: Int64] = [:]
        /// Integer rowids of conversations whose messages fall in a forgotten range, so emptied
        /// conversations (even with non-overlapping metadata timestamps) are deleted and surviving
        /// cross-range conversations have controlled `annotation_texts` cleared.
        var touchedConversations: [Int64]? = nil
    }

    private enum Pending: Equatable { case none, request(PendingForget), deleted, unreadable }

    /// What stands in the request once the rows are gone. Earlier builds used this word, and then NULL.
    static let deletedMark = "rewrite"

    private func pending(_ connection: StoreConnection) throws -> Pending {
        guard try connection.int("SELECT count(*) FROM pending_forget") > 0 else { return .none }
        guard let work = try connection.text("SELECT work FROM pending_forget LIMIT 1"), work != Self.deletedMark else { return .deleted }
        guard let request = try? JSONDecoder().decode(PendingForget.self, from: Data(work.utf8)) else { return .unreadable }
        return .request(request)
    }

    /// What is left to do after the rows are gone. `unclear` is kept when a page failed a check.
    enum Step: String { case copies, merge, clear, free, replace, unclear }
    struct Cleanup: Equatable {
        var step: Step, page: UInt32 = 1, unclear = 0, reason: String? = nil
    }

    func cleanup(_ connection: StoreConnection) throws -> Cleanup? {
        var found: Cleanup?
        try connection.rows("SELECT step,page,unclear,reason FROM cleanup") { row in
            // A step this build does not know: start at the beginning.
            found = Cleanup(step: Step(rawValue: sqlite3_column_text(row, 0).map { String(cString: $0) } ?? "") ?? .copies,
                            page: UInt32(clamping: sqlite3_column_int64(row, 1)), unclear: Int(sqlite3_column_int64(row, 2)),
                            reason: sqlite3_column_text(row, 3).map { String(cString: $0) })
        }
        return found
    }

    /// Inside a turn.
    private func record(_ cleanup: Cleanup, _ connection: StoreConnection) throws {
        try connection.exec("DELETE FROM cleanup")
        try connection.run("INSERT INTO cleanup VALUES(?,?,?,?)", [cleanup.step.rawValue, Int64(cleanup.page), cleanup.unclear, cleanup.reason])
    }

    /// Whether rows are still to be deleted, or anything after that is left to do.
    func hasUnfinishedForget() throws -> Bool {
        let connection = try StoreConnection(file)
        return try noticeIsDue || pending(connection) != .none || cleanup(connection) != nil
    }

    // A separate signal lets the companion hide its own copy without opening SQLite. It says by its size where a Forget
    // is: empty while deleting, two bytes while cleaning up, one byte when done. Three bytes quarantine a request
    // that this build cannot read. Four mean the request never committed.
    private var notice: URL { directory.appendingPathComponent("capture-forget") }
    private var noticeIsDue: Bool { [0, 2].contains(EventStore.noticeSize(in: directory)) }
    private func quarantine() {
        // Keeps the only copy of the request for a build that can read it. Never lifts the read restriction, and
        // does not try again every second.
        if EventStore.noticeSize(in: directory) != 3 { try? DataDirectory.write(Data(count: 3), to: notice) }
    }

    // MARK: Forget

    /// Returns how many events were deleted, once nothing that this process can reach holds them any more.
    /// `whenRemoved` is called earlier, as soon as they are deleted and the store can be read again.
    func forget(_ request: RestoreCopy.Retraction, preSnapshot: Bool, beforeDeletion: () throws -> Void) throws -> Int {
        do { return try forgetNow(request, preSnapshot: preSnapshot, beforeDeletion: beforeDeletion) }
        catch { waitLonger(after: error); throw error }
    }

    private func forgetNow(_ request: RestoreCopy.Retraction, preSnapshot: Bool, beforeDeletion: () throws -> Void) throws -> Int {
        try withSnapshotMaintenance {
            let connection = try StoreConnection(file)
            // One that was interrupted comes first, as far as its rows. What is left after that is done once for both.
            try deletePending(connection)
            try removeLeftovers()

            var searched: [String: Int64] = [:], found: [String: [Int64]] = [:]
            try connection.reading {
                for table in request.tables {
                    searched[table] = try connection.int("SELECT max(rowid) FROM \(table)")
                    found[table] = try matches(request, in: table, after: 0, through: searched[table]!, connection)
                }
            }
            if try found.values.allSatisfy(\.isEmpty) && !isInASnapshotOrCopy(request) {
                if try cleanup(connection) != nil || noticeIsDue { try finish(connection, again: true) }
                whenRemoved?(0)
                return 0
            }

            try requireFreeSpace(rows: Int64(found.values.map(\.count).reduce(0, +)))
            if preSnapshot { _ = try? snapshotNowLocked(keep: keptSnapshots) }
            // Refuse damaged copies before recording a request. Once it is recorded, cleaning every copy must be
            // something that can be continued.
            try withRestoreCopies(RestoreCopy.validate)
            try beforeDeletion()
            try begin(request, connection)
            let removed = try deletePending(connection, found: found, searched: searched)
            try letReadsGoOn()
            whenRemoved?(removed)
            try finish(connection)
            return removed
        }
    }

    private func begin(_ request: RestoreCopy.Retraction, _ connection: StoreConnection) throws {
        try connection.turn(patience: patience) {
            var work = PendingForget(request: request)
            for table in request.tables { work.through[table] = try connection.int("SELECT max(rowid) FROM \(table)") }
            let touched = try request.touchedConversations(in: connection)
            if !touched.isEmpty { work.touchedConversations = touched }
            // Takes the place of an earlier one whose rows are gone. What that left to do is done for both.
            try connection.exec("DELETE FROM pending_forget")
            try connection.run("INSERT INTO pending_forget VALUES(?)", [String(decoding: JSONEncoder().encode(work), as: UTF8.self)])
            try DataDirectory.write(Data(), to: notice)
        }
        setUnfinished(true, isNew: true)
        afterTurn?("record")
    }

    private func matches(_ request: RestoreCopy.Retraction, in table: String, after: Int64, through: Int64, _ connection: StoreConnection) throws -> [Int64] {
        guard after < through else { return [] }
        let (condition, values) = request.condition(table)
        var found: [Int64] = []
        try connection.rows("SELECT rowid FROM \(table) WHERE \(condition) AND +rowid>? AND +rowid<=?", values + [after, through]) {
            found.append(sqlite3_column_int64($0, 0))
        }
        return found.sorted()
    }

    /// Steps 3 and 4. `found` and `searched` save looking for matches again.
    @discardableResult
    private func deletePending(_ connection: StoreConnection, found: [String: [Int64]] = [:], searched: [String: Int64] = [:]) throws -> Int {
        switch try pending(connection) {
        case .none: return 0
        case .unreadable:
            quarantine()
            throw MinniError.database("An interrupted Forget could not be read")
        case .deleted:
            // Left by a build that kept no note of what comes next.
            if try cleanup(connection) == nil { try connection.turn(patience: patience) { try record(Cleanup(step: .merge), connection) } }
            return 0
        case .request(let work):
            turn?.letReadsIn(false)
            var unclear = 0
            try withRestoreCopies { unclear += try RestoreCopy.apply(work.request, to: $0) }
            afterTurn?("copies")
            // Record non-reversible SHA-256 digests of targeted event IDs before deleting any event rows
            // so out-of-range derived summaries cannot resurrect on partial or post-exclusion re-imports.
            try work.request.recordEventHashes(in: connection, patience: patience, through: work.through["events"])
            let touchedConversations = try work.touchedConversations ?? work.request.touchedConversations(in: connection)
            var queue: [(table: String, sql: String, values: [Any?], rows: [Int64])] = []
            for table in work.request.tables {
                guard let through = work.through[table] else { throw MinniError.database("Incomplete Forget") }
                let known = found[table]?.filter { $0 <= through } ?? []
                let rows = try known + matches(work.request, in: table, after: max(searched[table] ?? 0, work.after[table] ?? 0), through: through, connection)
                let (condition, values) = work.request.condition(table)
                // The condition again: by now a number can have come to mean another row.
                queue.append((table, "DELETE FROM \(table) NOT INDEXED WHERE rowid=? AND \(condition)", values, rows))
                if table == "conversations", !touchedConversations.isEmpty {
                    queue.append((
                        "conversations_touched_empty",
                        RestoreCopy.Retraction.deleteEmptyTouchedConversationSQL,
                        [],
                        touchedConversations
                    ))
                    queue.append((
                        "conversations_touched_scrub",
                        RestoreCopy.Retraction.scrubTouchedConversationAnnotationsSQL,
                        [],
                        touchedConversations
                    ))
                }
            }
            var removed = 0, part = 0, next = 0, isDone = false
            while !isDone {
                isDone = try connection.turn(patience: patience) {
                    let end = Date().addingTimeInterval(deletionTurn)
                    while part < queue.count {
                        while next < queue[part].rows.count {
                            let count = try connection.run(queue[part].sql, [queue[part].rows[next]] + queue[part].values)
                            if queue[part].table == "events" { removed += count }
                            next += 1
                            if Date() >= end { return false }
                        }
                        part += 1
                        next = 0
                    }
                    try work.request.recordForgottenRange(in: connection)
                    try connection.run("UPDATE pending_forget SET work=?", [Self.deletedMark])
                    try record(Cleanup(step: .merge, unclear: unclear), connection)
                    return true
                }
                try leaveRoom("delete", connection)
            }
            return removed
        }
    }

    /// The rows are gone and no query can return them. Other processes see that by the notice. It stays the same file until
    /// the next Forget: the companion looks at everything again for a new one.
    private func letReadsGoOn() throws {
        if EventStore.noticeSize(in: directory) == 0 { try DataDirectory.write(Data([1, 0]), to: notice) }
        turn?.letReadsIn(true)
    }

    /// For a Forget that was interrupted. `whenRemoved` is called as soon as the rows are gone. Without `waiting` it leaves
    /// the work to another process, or another store of this one, that is at it.
    ///
    /// Never to this store's own background work. That starts when the store is opened, so it is often there first, and it
    /// ends when the store is closed, which is what a caller does next. A store that was just closed can have the lock for
    /// one more turn, so who has it is asked for a second.
    func finishForget(waiting: Bool) throws {
        let end = Date().addingTimeInterval(1)
        while true {
            let isOwn = isWorkingInBackground
            do {
                return try withSnapshotMaintenance(wait: waiting) {
                    let connection = try StoreConnection(file)
                    try deletePending(connection)
                    if try cleanup(connection) != nil { try letReadsGoOn(); whenRemoved?(0) }
                    try finish(connection, again: true)
                }
            } catch StoreUpkeepError.locked where !waiting {
                // Asked before and after: it can have begun or ended in between.
                guard isOwn || isWorkingInBackground || Date() < end else { return }
                usleep(20_000)
            }
        }
    }

    /// Steps 5 to 9, from wherever they were left. With `again`, also a pass that could not confirm every page.
    func finish(_ connection: StoreConnection, again: Bool = false) throws {
        try deletePending(connection)
        defer { turn?.letReadsIn(false) }
        if var cleanup = try cleanup(connection) {
            if cleanup.step == .unclear {
                guard again else { return }
                cleanup = Cleanup(step: .copies)
                try connection.turn(patience: patience) { try record(cleanup, connection) }
            }
            setUnfinished(true)
            try letReadsGoOn()
            if cleanup.step == .copies {
                var unclear = 0
                try withRestoreCopies { unclear += try RestoreCopy.apply(nil, to: $0) }
                cleanup = Cleanup(step: .merge, unclear: unclear)
                try connection.turn(patience: patience) { try record(cleanup, connection) }
            }
            if cleanup.step == .merge {
                let unread = try Self.mergeSearch(connection, patience: patience, turns: mergeTurns) { try leaveRoom("merge", connection) }
                cleanup = Cleanup(step: .clear, page: 0, unclear: cleanup.unclear + unread, reason: unread > 0 ? "the search index still has deleted words" : nil)
                try connection.turn(patience: patience) { try record(cleanup, connection) }
            }
            if cleanup.step == .clear || cleanup.step == .free { cleanup = try clear(from: cleanup) }
            guard try emptyLog(connection) else { throw MinniError.database(Self.textNotCleared) }
            let snapshot = try replaceSnapshots(connection)
            afterTurn?("replace")
            try connection.turn(patience: patience) {
                try connection.exec("DELETE FROM pending_forget")
                if cleanup.unclear == 0 { try connection.exec("DELETE FROM cleanup") }
                else { try record(Cleanup(step: .unclear, unclear: cleanup.unclear, reason: cleanup.reason), connection) }
            }
            afterTurn?("done")
            checkLater(snapshot)
            try close(connection)
            if cleanup.unclear > 0 { throw StoreUpkeepError.unclear(cleanup.reason) }
        } else {
            try close(connection)
        }
        setUnfinished(false)
    }

    /// The last commits are in the log. They hold no captured text, but a kill before this leaves only the notice to
    /// say so.
    private func close(_ connection: StoreConnection) throws {
        guard noticeIsDue else { _ = try connection.emptyLog(); return }
        let neverStarted = EventStore.noticeSize(in: directory) == 0
        guard try emptyLog(connection) else { throw MinniError.database(Self.textNotCleared) }
        if neverStarted { try DataDirectory.write(Data(count: 4), to: notice) }
        else if truncate(notice.path, 1) != 0 { throw MinniError.database("The end of the Forget could not be noted") }
    }

    /// Rewrites each search index, in turns of about 50 ms, until no entry in it carries a deletion mark. Returns how
    /// many indexes could not be brought to that.
    ///
    /// An index is a list of parts on levels. A deletion adds a part that marks words of older ones as deleted, and the marks
    /// hold those words. Merging all parts drops the marks, but only if the result is the oldest part, on the last
    /// level. When that is so depends on FTS5's inner rules and on levels that were left empty years ago, so this does
    /// not go by them: it reads the whole index afterwards and counts the marks. If there are any, it goes again: a small
    /// index is made anew from its rows, in one turn, and a large one is merged in a way that ends on the last level.
    ///
    /// An older agent can delete other rows at the same time, and its marks are none of this Forget's. All that were there
    /// when a merge of everything began are in what that made. FTS5 keeps parts in the order of their age, so that is the
    /// oldest part. But another writer can merge it again with newer ones, and that takes many steps. Until the last one,
    /// the oldest part is only what that merge has written so far, the words early in the alphabet, and the rest is
    /// still in the parts being merged, one level below. So both are read, from one moment: the oldest part, and the parts
    /// that are being merged on the level below it. What was there is nowhere else, so if they have no marks, no part
    /// marks a word that this Forget covers. All others came into being later and can only mark rows that were deleted later.
    ///
    /// Another writer can go on for ever, this cannot. It gives up after six rounds, or after as many turns as `turnLimit`
    /// says for all of them. Then the index counts as one that could not be brought to that.
    static func mergeSearch(_ connection: StoreConnection, patience: TimeInterval, turns: Int? = nil, between: () throws -> Void) throws -> Int {
        var unclear = 0
        for table in snapshotFTS where try connection.hasTable(table) {
            do { if try !dropMarks(table, connection, patience: patience, turns: turns, between: between) { unclear += 1 } }
            catch where isDamage(error) { unclear += 1 }
        }
        return unclear
    }

    private static func dropMarks(_ table: String, _ connection: StoreConnection, patience: TimeInterval, turns: Int?, between: () throws -> Void) throws -> Bool {
        // Always one merge. An index in a single part has had its merge, if there is no mark in it.
        if try searchParts(table, connection).count < 2, try isFree(table, connection, afterMerge: false) { return true }
        var turns = try turns ?? turnLimit(searchParts(table, connection))
        // Two rounds do it.
        for round in 1...6 {
            if round > 1, try connection.int("SELECT count(*) FROM (SELECT 1 FROM \(table)_data LIMIT \(smallIndex + 1))") <= smallIndex {
                let marks = try connection.turn(patience: patience) {
                    try connection.exec("INSERT INTO \(table)(\(table)) VALUES('rebuild')")
                    return try searchMarks(table, connection)
                }
                try between()
                if marks == 0 { return true }
            } else {
                guard try mergeOnce(table, connection, patience: patience, turns: &turns, between: between) else { return false }
                if try isFree(table, connection, afterMerge: true) { return true }
            }
        }
        return false
    }

    /// A turn of a merge writes 16 pages or more, so half a turn for each page is eight times what merging all of it takes.
    static func turnLimit(_ parts: Set<SearchPart>) -> Int {
        parts.reduce(400) { $0 + Int(clamping: $1.last &- $1.first &+ 1) / 2 }
    }

    /// Reads the index from one moment: all of it, or after a merge of everything that was there, the parts that can hold
    /// what that merge made.
    private static func isFree(_ table: String, _ connection: StoreConnection, afterMerge: Bool) throws -> Bool {
        try connection.reading {
            let parts = try searchParts(table, connection)
            let oldest = parts.min { ($1.level, $0.index) < ($0.level, $1.index) }
            let made = parts.filter { $0 == oldest || $0.isMerging && $0.level + 1 == oldest?.level }
            return try readSearch(table, afterMerge ? made : parts, connection).marks == 0
        }
    }

    /// In pages of 4 KB. FTS5 moves parts as small as a new one back to the lowest level, where a merge never gets to the last.
    /// Only one far larger than that stays where it is.
    private static let smallIndex: Int64 = 128

    /// Merges all parts that an index has now.
    ///
    /// FTS5's `merge` with a negative number starts that, and with a positive one it goes on. Its documentation says to stop
    /// when a step changes nothing. That is wrong while captures are stored: each adds a part, and when there are as
    /// many new ones as the merge has, a step does nothing and the merge is left half done. So this stops when none of the
    /// parts that were there at the start is left. False if there are no turns left for that.
    private static func mergeOnce(_ table: String, _ connection: StoreConnection, patience: TimeInterval, turns: inout Int, between: () throws -> Void) throws -> Bool {
        var pages = 32, left: Set<SearchPart>?, idle = 0, isDone = false
        while !isDone {
            guard idle < 100 else { throw UnreadableIndex() }
            guard turns > 0 else { return false }
            turns -= 1
            isDone = try connection.turn(patience: patience) {
                let start = Date(), before = connection.totalChanges
                let parts = try searchParts(table, connection)
                if left == nil {
                    guard !parts.isEmpty else { return true }
                    // Parts that are all on one level are merged into the next, which need not be the last. With a part on
                    // another level FTS5 puts them all on the last one first. A word that is added and deleted
                    // again makes such a part, on the lowest level, and leaves nothing else. A single part is not merged at all
                    // without another.
                    if parts.count == 1 || Set(parts.filter { !$0.isMerging }.map(\.level)).count < 2 && parts.contains(where: { $0.level > 0 }) {
                        let column = try connection.text("SELECT name FROM pragma_table_info(?) ORDER BY cid LIMIT 1", [table]) ?? ""
                        try connection.exec("INSERT INTO \(table)(rowid,\(column)) VALUES(0,'a'); INSERT INTO \(table)(\(table),rowid,\(column)) VALUES('delete',0,'a')")
                    }
                    // Small new parts are merged from two on. With the usual four they can get in the way for good.
                    if try connection.int("SELECT v FROM \(table)_config WHERE k='usermerge'") != 2 {
                        try connection.exec("INSERT INTO \(table)(\(table),rank) VALUES('usermerge',2)")
                    }
                    left = parts
                    try connection.exec("INSERT INTO \(table)(\(table),rank) VALUES('merge',\(-pages))")
                } else {
                    left!.formIntersection(parts)
                    // Another writer finished it.
                    if left!.isEmpty { return true }
                    try connection.exec("INSERT INTO \(table)(\(table),rank) VALUES('merge',\(pages))")
                }
                left!.formIntersection(try searchParts(table, connection))
                if left!.isEmpty { return true }
                // Nothing was done although old parts are left: start again with all there are now.
                if connection.totalChanges - before < 2 { (left, idle) = (nil, idle + 1) }
                let took = Date().timeIntervalSince(start)
                if took > 0.06 { pages = max(16, pages / 2) } else if took < 0.02 { pages = min(512, pages * 2) }
                return false
            }
            try between()
        }
        return true
    }

    /// The index is not in the form that the bundled library writes. Never taken for an empty or clean one.
    private struct UnreadableIndex: Error {}
    /// Trying again does not help. The rest of the Forget is done, and this is reported.
    private static func isDamage(_ error: Error) -> Bool {
        error is UnreadableIndex || (error as? SQLiteFailure).map { $0.code & 0xFF == SQLITE_CORRUPT } ?? false
    }

    /// How many entries of an index carry a deletion mark. Reads every page of it, all from one moment.
    static func searchMarks(_ table: String, _ connection: StoreConnection) throws -> UInt64 { try readSearch(table, connection).marks }

    static func readSearch(_ table: String, _ connection: StoreConnection) throws -> (entries: UInt64, marks: UInt64) {
        try readSearch(table, searchParts(table, connection), connection)
    }
    private static func readSearch(_ table: String, _ parts: Set<SearchPart>, _ connection: StoreConnection) throws -> (entries: UInt64, marks: UInt64) {
        // The positions of words in all columns are kept, which is the form this can read.
        guard try connection.int("SELECT count(*) FROM sqlite_schema WHERE name=? AND lower(sql) LIKE '%detail%'", [table]) == 0 else { throw UnreadableIndex() }
        var entries: UInt64 = 0, marks: UInt64 = 0
        for part in parts where part.last > 0 {
            var reader = search_reader(), next = Int64(part.number) << 37 + Int64(part.first)
            let last = Int64(part.number) << 37 + Int64(part.last)
            try connection.rows("SELECT id,block FROM \(table)_data WHERE id BETWEEN ? AND ? ORDER BY id", [next, last]) { row in
                guard sqlite3_column_int64(row, 0) == next, let start = sqlite3_column_blob(row, 1),
                      search_read_leaf(start.assumingMemoryBound(to: UInt8.self), UInt32(sqlite3_column_bytes(row, 1)), &reader) != 0 else { throw UnreadableIndex() }
                next += 1
            }
            guard next == last + 1, search_is_at_end(&reader) != 0 else { throw UnreadableIndex() }
            entries += reader.entries
            marks += reader.marks
        }
        return (entries, marks)
    }

    /// A part of a search index: its number, and its last page, which tells it from a later one with the same number.
    struct SearchPart: Hashable {
        let number: UInt64, last: UInt64
        let level: Int, index: UInt64, first: UInt64, isMerging: Bool
        static func == (a: Self, b: Self) -> Bool { a.number == b.number && a.last == b.last }
        func hash(into hasher: inout Hasher) { hasher.combine(number); hasher.combine(last) }
    }

    /// The parts of a search index, from the record in which FTS5 keeps them. The bundled library writes it as
    /// `fts5StructureWrite` in its source does. Anything else is an error, never an empty list.
    static func searchParts(_ table: String, _ connection: StoreConnection) throws -> Set<SearchPart> {
        var bytes: [UInt8] = []
        try connection.rows("SELECT block FROM \(table)_data WHERE id=10") { row in
            if let start = sqlite3_column_blob(row, 0) { bytes = Array(UnsafeRawBufferPointer(start: start, count: Int(sqlite3_column_bytes(row, 0)))) }
        }
        let damaged = UnreadableIndex()
        var at = 4
        func number() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<9 {
                guard at < bytes.count else { throw damaged }
                let byte = bytes[at]
                at += 1
                if index == 8 { return value << 8 | UInt64(byte) }
                value = value << 7 | UInt64(byte & 0x7f)
                if byte & 0x80 == 0 { break }
            }
            return value
        }
        // A newer form with more numbers for each part, for tables without content.
        let isLong = bytes.count >= 8 && bytes[4..<8].elementsEqual([0xff, 0, 0, 1])
        if isLong { at += 4 }
        let levels = try number(), count = try number()
        _ = try number()
        var parts: Set<SearchPart> = []
        for level in 0..<levels {
            let merging = try number()
            for index in 0..<(try number()) {
                let part = try number(), first = try number()
                parts.insert(SearchPart(number: part, last: try number(), level: Int(level), index: index, first: first, isMerging: index < merging))
                if isLong { for _ in 0..<5 { _ = try number() } }
            }
        }
        guard at == bytes.count, parts.count == count else { throw damaged }
        return parts
    }

    private func clear(from start: Cleanup) throws -> Cleanup {
        let own = try StoreConnection(file)
        var result = Cleanup(step: .replace, unclear: start.unclear, reason: start.reason)
        func save(_ cleanup: Cleanup) throws {
            guard try own.run("UPDATE cleanup SET step=?,page=?,unclear=?,reason=? WHERE step IN ('clear','free')",
                              [cleanup.step.rawValue, Int64(cleanup.page), cleanup.unclear, cleanup.reason]) == 1 else { throw Stopped() }
        }
        do {
            let clearing = try PageClearing(own)
            clearing.turnLength = clearingTurn
            // What a killed run had found unclear is found again: this one starts at the beginning.
            let end = try clearing.run(patience: patience, save: {
                let step: Step = $0.isDone ? .replace : $0.stage == .freeList ? .free : .clear
                try save(Cleanup(step: step, page: $0.stage == .freeListFirst ? 0 : $0.page, unclear: start.unclear + $0.unclear, reason: start.reason))
            }, between: { try leaveRoom("clear") })
            result.unclear += end.unclear
        } catch let error where error is PageClearing.Refusal || error is PageClearing.Mismatch {
            result.unclear = max(1, result.unclear)
            result.reason = "\(error)"
            try own.turn(patience: patience) { try save(result) }
        }
        return result
    }

    // MARK: Space and leftovers

    private var storeSize: Int64 {
        var info = stat()
        return lstat(file.path, &info) == 0 ? info.st_size : 0
    }

    /// What a Forget of `rows` rows can need for a while. The search index is written anew before the old one goes, a part
    /// at a time, and the log takes up to about `logCap`. Pages that the store shares with a snapshot, because that is a
    /// clone, take new room when they change, and the old ones are only freed when the snapshot goes, at the end. The
    /// search index always changes, which is less than half of a store; each deleted row changes up to ten pages more.
    static func spaceNeeded(store: Int64, shared: Int64, rows: Int64) -> Int64 {
        let changed = rows > store / 40_960 ? store : store / 2 + rows * 40_960
        return 250_000_000 + store / 10 + min(shared, changed)
    }

    /// How much of a file takes no room of its own, because a clone has the same blocks.
    static func sharedSize(_ file: URL) -> Int64 {
        var request = attrlist(), answer = [UInt8](repeating: 0, count: 32), info = stat()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        guard lstat(file.path, &info) == 0, getattrlist(file.path, &request, &answer, answer.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return 0 }
        // Its length in four bytes, then the size.
        let own = answer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
        return max(0, min(info.st_size, Int64(info.st_blocks) * 512) - own)
    }

    private func requireFreeSpace(rows: Int64) throws {
        let needed = Self.spaceNeeded(store: storeSize, shared: Self.sharedSize(file), rows: rows)
        guard try freeSpace(directory) < needed else { return }
        let megabytes = (Double(needed) / 1_000_000).rounded(.up)
        throw MinniError.invalid("There is too little free space on the disk to forget this. Rúnir needs about \(Int(megabytes)) MB. Nothing was removed.")
    }

    /// Files that a crash left while a snapshot was made or restored. Nobody is using them: this holds both locks.
    private func removeLeftovers() throws {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("minni.sqlite.restore-partial"))
        try removeSnapshots { $0.contains(".partial") }
    }

    /// A copy that cannot be read counts as a match: then it is replaced or reported.
    private func isInASnapshotOrCopy(_ request: RestoreCopy.Retraction) throws -> Bool {
        for snapshot in try snapshotFiles() where Self.holds(request, snapshot) { return true }
        var found = false
        try withRestoreCopies { found = found || Self.holds(request, $0) }
        return found
    }

    private static func holds(_ request: RestoreCopy.Retraction, _ file: URL) -> Bool {
        // Nothing but a log beside it can hold more than the file itself, so without one nothing is written.
        let log = (try? FileManager.default.attributesOfItem(atPath: file.path + "-wal")[.size] as? Int) ?? 0
        do {
            let connection = try StoreConnection(reading: file, isAlone: log == 0)
            return try request.tables.contains { table in
                guard try connection.hasTable(table) else { return false }
                let (condition, values) = request.condition(table)
                return try connection.int("SELECT EXISTS(SELECT 1 FROM \(table) WHERE \(condition))", values) != 0
            }
        } catch { return true }
    }

    // MARK: Expiry and the first clean

    /// Deletes what is past its time, in short turns. Does not clear the pages it was on.
    func expire(now: Int64) throws {
        let connection = try StoreConnection(file)
        let request = RestoreCopy.Retraction.purge(now: now)
        for table in request.tables {
            let (condition, values) = request.condition(table)
            var rows = 64, count = 1
            while count > 0 {
                guard try connection.int("SELECT EXISTS(SELECT 1 FROM \(table) WHERE \(condition))", values) != 0 else { break }
                count = try connection.turn(patience: patience) {
                    switch try pending(connection) {
                    case .request, .unreadable: throw CaptureReadError.finishingForget
                    case .none, .deleted: break
                    }
                    let start = Date()
                    let count = try connection.run("DELETE FROM \(table) WHERE rowid IN (SELECT rowid FROM \(table) WHERE \(condition) LIMIT \(rows))", values)
                    let took = Date().timeIntervalSince(start)
                    if took > 0.06 { rows = max(1, rows / 2) } else if took < 0.02 { rows = min(2_048, rows * 2) }
                    return count
                }
                try leaveRoom("expire", connection)
            }
        }
    }

    /// Asks for one clean of a store that was written by builds which leave deleted text behind. The work is done in the
    /// background. `user_version` says that it was asked for; nothing else uses that number in this store.
    func cleanOnce() throws {
        let connection = try StoreConnection(file)
        guard try connection.int("PRAGMA user_version") == 0 else { return }
        try connection.turn(patience: patience) {
            guard try connection.int("PRAGMA user_version") == 0 else { return }
            try connection.exec("PRAGMA user_version=1")
            if try cleanup(connection) == nil { try record(Cleanup(step: .copies), connection) }
        }
        setUnfinished(true, isNew: true)
    }
}

enum StoreUpkeepError: Error, CustomStringConvertible {
    /// Another thread or process is making a snapshot or forgetting.
    case locked
    /// Everything else is done. The Forget stays open and is tried again.
    case unclear(String?)
    var description: String {
        switch self {
        case .locked: "Cannot lock snapshots"
        case .unclear(let reason): StoreUpkeep.notConfirmed + (reason.map { " (\($0))" } ?? "") + ". It tries again later."
        }
    }
}

extension RestoreCopy.Retraction {
    /// Messages before the conversations they belong to.
    var tables: [String] {
        switch self {
        case .clear(true): ["messages", "conversations", "summaries", "events"]
        case .clear(false): ["summaries", "events"]
        case .range(_, _, true): ["messages", "conversations", "summaries", "events"]
        case .range(_, _, false): ["summaries", "events"]
        case .purge: ["access_log", "events"]
        default: ["events"]
        }
    }

    /// Which rows of a table this covers. The same words find the rows and delete them, in the store, its snapshots
    /// and its copies. `is_on_site` is a function of `StoreConnection`.
    func condition(_ table: String) -> (String, [Any?]) {
        var parts: [String] = [], values: [Any?] = []
        func scope(_ allSources: Bool, _ start: Int64? = nil, _ end: Int64? = nil) {
            if !allSources { parts.append("source='minni'") }
            if let start { parts.append("ts_ms>=?"); values.append(start) }
            if let end { parts.append("ts_ms<=?"); values.append(end) }
        }
        switch self {
        case .range(let start, let end, let all):
            let sourceFilter = all ? "" : "source='minni' AND "
            switch table {
            case "messages":
                return ("\(sourceFilter)created_ms>=? AND created_ms<=?", [start, end])
            case "conversations":
                let msgSource = all ? "" : "m.source='minni' AND "
                return ("(\(sourceFilter)min(created_ms,updated_ms)<=? AND max(created_ms,updated_ms)>=? AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id=conversations.id AND NOT (\(msgSource)m.created_ms>=? AND m.created_ms<=?)))", [end, start, start, end])
            case "summaries":
                let evSource = all ? "" : "e.source='minni' AND "
                return ("((\(sourceFilter)min(t0_ms,t1_ms)<=? AND max(t0_ms,t1_ms)>=?) OR (CASE WHEN json_valid(event_ids) THEN EXISTS (SELECT 1 FROM json_each(event_ids) j JOIN events e ON e.id=j.value WHERE \(evSource)e.ts_ms>=? AND e.ts_ms<=?) ELSE 0 END))", [end, start, start, end])
            default:
                scope(all, start, end)
            }
        case .app(let value, let start, let end, let all):
            scope(all, start, end)
            parts.append("(lower(bundle_id)=lower(?) OR lower(app)=lower(?))")
            values += [value, value]
        case .domain(let domain, let start, let end, let all):
            scope(all, start, end)
            parts.append("url IS NOT NULL AND is_on_site(url,?)")
            values.append(domain)
        case .clear(let all): scope(all)
        case .purge(let now):
            if table == "events" { scope(false) }
            parts.append("ts_ms<?")
            values.append(now - (table == "events" ? 30 : 90) * 86_400_000)
        }
        return (parts.isEmpty ? "1" : parts.joined(separator: " AND "), values)
    }

    static let deleteEmptyTouchedConversationSQL = "DELETE FROM conversations NOT INDEXED WHERE rowid=? AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id=conversations.id)"
    static let scrubTouchedConversationAnnotationsSQL = "UPDATE conversations SET annotation_texts='[]' WHERE rowid=? AND annotation_texts<>'[]'"

    func touchedConversations(in connection: StoreConnection) throws -> [Int64] {
        guard case .range(let start, let end, true) = self,
              try connection.hasTable("conversations"),
              try connection.hasTable("messages") else { return [] }
        var ids: [Int64] = []
        try connection.rows("SELECT DISTINCT c.rowid FROM conversations c JOIN messages m ON m.conversation_id=c.id WHERE m.created_ms>=? AND m.created_ms<=?", [start, end]) {
            ids.append(sqlite3_column_int64($0, 0))
        }
        return ids.sorted()
    }

    /// Scrubs cross-range conversation annotations and atomically removes all-in-range conversations
    /// (cascading their in-range messages via FK) before deleting surviving conversations' in-range
    /// messages, so a crash/retry on a restore copy still discovers every uncleaned conversation.
    func cleanTouchedConversationsBeforeMessageDelete(in connection: StoreConnection, rows: [Int64], between: () throws -> Void) throws {
        guard case .range(let start, let end, true) = self, !rows.isEmpty else { return }
        for offset in stride(from: 0, to: rows.count, by: 1_000) {
            let chunk = rows[offset..<min(offset + 1_000, rows.count)]
            try connection.turn(patience: 0) {
                for row in chunk {
                    _ = try connection.run(Self.scrubTouchedConversationAnnotationsSQL, [row])
                    _ = try connection.run(
                        "DELETE FROM conversations WHERE rowid=? AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id=conversations.id AND NOT (m.created_ms>=? AND m.created_ms<=?))",
                        [row, start, end]
                    )
                }
            }
            try between()
        }
    }

    func recordEventHashes(in connection: StoreConnection, patience: TimeInterval, through: Int64? = nil) throws {
        guard case .range = self,
              try connection.hasTable("events"),
              try connection.hasTable("forgotten_event_hashes") else { return }
        let (condition, values) = self.condition("events")
        let sql = through == nil
            ? "SELECT id FROM events WHERE \(condition)"
            : "SELECT id FROM events WHERE \(condition) AND +rowid<=?"
        let queryValues = through.map { values + [$0] } ?? values
        var hashes: [String] = []
        try connection.rows(sql, queryValues) { row in
            if let ptr = sqlite3_column_text(row, 0) {
                hashes.append(EventStore.eventIDHash(String(cString: ptr)))
            }
        }
        guard !hashes.isEmpty else { return }
        for start in stride(from: 0, to: hashes.count, by: 500) {
            let chunk = hashes[start..<min(start + 500, hashes.count)]
            try connection.turn(patience: patience) {
                for digest in chunk {
                    _ = try connection.run("INSERT OR IGNORE INTO forgotten_event_hashes(id_hash) VALUES(?)", [digest])
                }
            }
        }
    }

    func recordForgottenRange(in connection: StoreConnection) throws {
        guard case .range(let start, let end, true) = self,
              try connection.hasTable("forgotten_ranges") else { return }
        _ = try connection.run("INSERT OR IGNORE INTO forgotten_ranges(start_ms,end_ms) VALUES(?,?)", [start, end])
    }
}
