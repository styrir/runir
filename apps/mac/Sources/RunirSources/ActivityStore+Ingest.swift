import Foundation

extension ActivityStore {
    /// Reads everything new from a source. Each batch and its cursor are saved
    /// together, so an interrupted ingest carries on where it stopped and a
    /// repeated one changes nothing. Ingests may overlap: what was read before
    /// another ingest, a reset or a replaced file got in between is dropped, the
    /// input is listed again and read from where things stand now. Throws if the
    /// source cannot list its inputs or the store cannot be written; an input
    /// that is unreadable or will not hold still is reported and the others go on.
    /// Progress per batch gives the input (starting at one) and listing size, or (0, 0) per reconciliation page.
    @discardableResult
    public func ingest(from adapter: some SourceAdapter, progress: (Int, Int) -> Void = { _, _ in }) throws -> IngestReport {
        try Task.checkCancellation()
        var report = IngestReport()
        if adapter.reconcilesFirst { try removeObsolete(by: adapter, into: &report, progress: progress) }
        var retrying: Set<String>?
        // Only a pass over everything at once can say what is left.
        var ledger: CoverageLedger?
        for pause in [0] + Self.retryPauses {
            try Task.checkCancellation()
            usleep(pause)
            // Cursors first, then the listing. A listing older than the cursor could
            // make a file that has grown since look like one that was cut short.
            let saved = try savedCursors(of: adapter.source)
            // The two belong together: every input is judged by this pair, until
            // a conflict gives it a later pair of its own.
            let inputs = try adapter.inputs(), listed = Set(inputs.map(\.id))
            retrying = try read(
                inputs.filter { retrying?.contains($0.id) ?? true }, of: listed, after: saved, from: adapter, into: &report, covering: &ledger,
                progress: progress)
            if retrying?.isEmpty == true { break }
        }
        report.failedInputs += (retrying ?? []).sorted()
        if !adapter.reconcilesFirst { try removeObsolete(by: adapter, into: &report, progress: progress) }
        report.erasure = try erase(waiting: false)
        return report
    }

    /// How long to wait, in microseconds, before trying again what the adapter
    /// said may pass soon. After that it is left for the next ingest.
    static var retryPauses: [useconds_t] { [100_000, 300_000, 900_000] }

    /// Returns the ids of inputs to list and try again shortly.
    private func read(
        _ inputs: [SourceInput], of listed: Set<String>, after cursors: SavedCursors, from adapter: some SourceAdapter,
        into report: inout IngestReport, covering ledger: inout CoverageLedger?, progress: (Int, Int) -> Void,
        finished: (SourceInput, SourceBatch) -> Void = { _, _ in }
    ) throws -> Set<String> {
        var retrying: Set<String> = []
        var refused: [String] = []
        for (index, first) in inputs.enumerated() {
            try Task.checkCancellation()
            if refused.contains(where: first.id.hasPrefix) {
                report.failedInputs.append(first.id)
                continue
            }
            var input = first
            var point = cursors.resumePoint(for: input)
            var pass = Pass(listed: listed)
            var conflicts = 0
            var hasMore = true
            while hasMore {
                try Task.checkCancellation()
                progress(index + 1, inputs.count)
                hasMore = try autoreleasepool {
                    var batch: SourceBatch?
                    var refusal: SourceRefusal?
                    do {
                        batch = try adapter.read(input, after: point.cursor)
                    } catch {
                        refusal = Self.note(error, in: &report)
                    }
                    try Task.checkCancellation()
                    if let read = batch, !pass.begin(read, after: point.cursor) { batch = nil }
                    var isCurrent = input.isStillInPlace
                    try Task.checkCancellation()
                    if isCurrent, let batch {
                        isCurrent = try save(
                            batch, from: adapter.source, input: input, readAt: &point, in: &pass, into: &report, covering: &ledger)
                    }
                    guard isCurrent else {
                        conflicts += 1
                        let saved = try savedCursors(of: adapter.source)
                        let again = try? adapter.inputs().first { $0.id == input.id }
                        // Right after a conflict, "shorter than the cursor" is more
                        // likely an old listing than a shortened file. If it is
                        // one, the next ingest finds it so and starts over.
                        guard conflicts < Self.conflictLimit, let again, !saved.isPastEnd(of: again) else {
                            report.failedInputs.append(input.id)
                            return false
                        }
                        input = again
                        point = saved.resumePoint(for: input)
                        pass = Pass(listed: listed)
                        return true
                    }
                    guard let batch, !(batch.hasMore && batch.next == point.cursor) else {
                        // Unreadable, or it claims there is more but does not move.
                        if case .inputs(let prefix) = refusal?.reach { refused.append(prefix) }
                        if refusal?.mayPassSoon == true {
                            retrying.insert(input.id)
                        } else {
                            report.failedInputs.append(input.id)
                        }
                        return false
                    }
                    conflicts = 0
                    point.cursor = batch.next
                    if !batch.hasMore { finished(input, batch) }
                    return batch.hasMore
                }
            }
        }
        return retrying
    }

    private static func note(_ error: any Error, in report: inout IngestReport) -> SourceRefusal? {
        guard let refusal = error as? SourceRefusal else { return nil }
        if !report.refusals.contains(refusal.reason) { report.refusals.append(refusal.reason) }
        return refusal
    }

    /// How often in a row an input may change under an ingest before it is left
    /// for the next one.
    static var conflictLimit: Int { 5 }

    /// Stores records by id: new ones are inserted, changed ones replaced,
    /// identical ones left alone and forgotten ones ignored.
    @discardableResult
    public func ingest(_ records: [ActivityRecord]) throws -> IngestReport {
        var report = IngestReport()
        try locked {
            try database.transaction {
                var supersedes = false
                for record in records {
                    if try upsert(record, copyRank: 0, in: nil, into: &report) == .replacedRevision { supersedes = true }
                }
                if supersedes { try Self.requireErasure(in: database, forgetting: []) }
            }
        }
        report.erasure = try erase(waiting: false)
        return report
    }

    /// Where reading of an input stopped, or nil if it has not been read, or is
    /// no longer known by this name because something from it was forgotten.
    public func cursor(of source: SourceID, inputID: String) throws -> SourceCursor? {
        try reading { try Self.savedCursor(source, SourceInput(id: inputID), in: $0)?.cursor }
    }

    /// Makes the next ingest read a source from the beginning, for instance
    /// after its adapter learned to extract more. An ingest already under way
    /// starts over too. Forgotten records stay forgotten.
    public func resetCursors(of source: SourceID) throws {
        try locked {
            try database.transaction {
                try database.run("DELETE FROM cursors WHERE source=?", [.text(source.rawValue)])
                try database.run("""
                    INSERT INTO cursor_resets(source, count) VALUES(?, 1) ON CONFLICT(source) DO UPDATE SET count=count+1
                    """, [.text(source.rawValue)])
                try Self.dropCoverage(of: source, in: database)
            }
        }
    }

    /// The cursor a batch is read from, and what must still be true when it is saved.
    private struct ResumePoint {
        var cursor: SourceCursor?
        /// 0 when the input has never been saved.
        var revision: Int64
        let resets: Int64
    }

    /// One input being read from where it stopped to its end.
    private struct Pass {
        /// Every input there is now.
        let listed: Set<String>
        /// What lies before this was read in an earlier pass and is still there.
        private(set) var start: Int64?
        /// The records this pass has come across.
        var seen: Set<String> = []
        /// What was read so far includes something the owner forgot.
        var holdsForgotten = false
        private var restarts = 0

        init(listed: Set<String>) { self.listed = listed }

        /// False if the input changes under the reader so often that it would
        /// never come to an end.
        mutating func begin(_ batch: SourceBatch, after cursor: SourceCursor?) -> Bool {
            let isRestart = batch.start == 0 && (cursor?.position ?? 0) > 0
            if isRestart {
                (seen, holdsForgotten) = ([], false)
                restarts += 1
            }
            if isRestart || start == nil { start = batch.start }
            return restarts <= 3
        }

        /// Whether the stored record stays although `record` came in: it was
        /// made from the same item, closer to the original.
        func keeps(_ stored: OriginalPointer?, rank: Int, over record: ActivityRecord, rank newRank: Int) -> Bool {
            guard case .file(let path, let offset)? = stored, case .file(let newPath, _)? = record.original else { return false }
            if path == newPath {
                // The first place in a file counts. An offset from before the file was rewritten does not.
                return seen.contains(record.id) || start.map { offset < $0 } ?? false
            }
            return listed.contains(path) && (rank, path) < (newRank, newPath)
        }
    }

    private struct SavedCursor {
        let cursor: SourceCursor
        let identity: String?
        let revision: Int64
    }

    private struct SavedCursors {
        let resets: Int64
        let byInput: [String: SavedCursor]

        private subscript(input: SourceInput) -> SavedCursor? { byInput[input.id] ?? input.bareID.flatMap { byInput[$0] } }

        /// As `ActivityStore.saves` gives them.
        var saves: [Int64] { [resets, byInput.values.reduce(0) { $0 + $1.revision }] }

        func isPastEnd(of input: SourceInput) -> Bool {
            guard let saved = self[input], saved.identity == input.identity, let size = input.size else { return false }
            return size < saved.cursor.position
        }

        /// Starts over when the input was replaced or became shorter: the saved
        /// position no longer means anything, and stable ids make re-reading
        /// safe. Only for an input that was listed after these were read.
        func resumePoint(for input: SourceInput) -> ResumePoint {
            let saved = self[input]
            let isUsable = saved?.identity == input.identity && !isPastEnd(of: input)
            return ResumePoint(cursor: isUsable ? saved?.cursor : nil, revision: saved?.revision ?? 0, resets: resets)
        }
    }

    private func savedCursors(of source: SourceID) throws -> SavedCursors {
        try reading { connection in
            // Resets first: one that comes in between then shows when saving.
            let resets = try Self.resets(of: source, in: connection)
            let rows = try connection.query(
                "SELECT \(Self.cursorColumns), input_id FROM cursors WHERE source=?", [.text(source.rawValue)]
            ) { ($0.text(6) ?? "", Self.savedCursor($0)) }
            return SavedCursors(resets: resets, byInput: Dictionary(rows, uniquingKeysWith: { _, last in last }))
        }
    }

    private static let cursorColumns = "position, state, input_identity, revision, stamp, digest"

    private static func savedCursor(_ row: SQLiteRow) -> SavedCursor {
        SavedCursor(
            cursor: SourceCursor(position: row.integer(0) ?? 0, state: row.text(1), stamp: row.text(4), digest: row.text(5)),
            identity: row.text(2), revision: row.integer(3) ?? 0)
    }

    private static func savedCursor(_ source: SourceID, _ input: SourceInput, in connection: SQLiteConnection) throws -> SavedCursor? {
        try connection.query(
            "SELECT \(cursorColumns) FROM cursors WHERE source=? AND input_id IN (?,?) ORDER BY input_id=? DESC",
            [.text(source.rawValue), .text(input.id), .text(input.bareID), .text(input.id)], savedCursor).first
    }

    private static func resets(of source: SourceID, in connection: SQLiteConnection) throws -> Int64 {
        try connection.integer("SELECT count FROM cursor_resets WHERE source=?", [.text(source.rawValue)])
    }

    /// Returns false, having changed nothing, if the cursor moved since the
    /// batch was read: its content may be older than what is stored now.
    /// `grouped` leaves the transaction to the caller, and writing what is left
    /// of the source to the end of it.
    private func save(
        _ batch: SourceBatch, from source: SourceID, input: SourceInput,
        readAt point: inout ResumePoint, in pass: inout Pass, into report: inout IngestReport,
        covering ledger: inout CoverageLedger?, grouped: Bool = false
    ) throws -> Bool {
        var result = report
        var reached = pass
        result.skipped += batch.skipped
        result.failed += batch.failed
        result.unsupported += batch.unsupported
        let expected = point
        func isCurrent(_ connection: SQLiteConnection) throws -> Bool {
            let revision = try Self.savedCursor(source, input, in: connection)?.revision ?? 0
            return try revision == expected.revision && Self.resets(of: source, in: connection) == expected.resets
        }
        // The stored records the session's standing may have left behind. Otherwise the cursor's state tells.
        let held = batch.start == 0 || expected.cursor?.state == nil ? batch.session : nil
        // Nothing new. Saving it anyway would only get in another ingest's way.
        if batch.records.isEmpty && batch.next == point.cursor {
            guard try grouped ? isCurrent(database) : reading(isCurrent) else { return false }
            // The cursor stays as it is: one without a state is not to learn the file's path again.
            if let held, try !(grouped ? Self.behind(held, of: source, in: database) : reading { try Self.behind(held, of: source, in: $0) }).isEmpty {
                func settle() throws -> Bool {
                    guard try isCurrent(database) else { return false }
                    if try bringInLine(held, of: source, input, pass, into: &result) { try Self.requireErasure(in: database, forgetting: []) }
                    return true
                }
                guard try grouped ? settle() : locked({ try database.transaction(settle) }) else { return false }
            }
            report = result
            ledger?.reached(input, hasMore: batch.hasMore)
            return true
        }
        func write() throws -> Bool {
            try Task.checkCancellation()
            guard try isCurrent(database) else { return false }
            var supersedes = try held.map { try bringInLine($0, of: source, input, reached, into: &result) } ?? false
            for record in batch.records {
                // An adapter may only speak for its own source.
                guard record.source == source else { result.failed += 1; continue }
                let outcome = try upsert(
                    record, copyRank: batch.copyRanks[record.sourceReference] ?? 0, in: reached, of: batch.session, into: &result)
                if outcome == .replacedRevision { supersedes = true }
                if outcome == .forgotten {
                    reached.holdsForgotten = true
                } else if batch.start != nil {
                    reached.seen.insert(record.id)
                }
            }
            if supersedes { try Self.requireErasure(in: database, forgetting: []) }
            // While a file has forgotten lines in it, nothing is kept that
            // came out of it: no folder or branch from its header, and no
            // hash, against which a guess at a short message could be tried.
            // Nor its path.
            let isBare = reached.holdsForgotten && batch.next.stamp != nil
            try database.run(
                "DELETE FROM cursors WHERE source=? AND input_id IN (?,?)",
                [.text(source.rawValue), .text(input.id), .text(input.bareID)])
            try database.run("""
                INSERT INTO cursors(source, input_id, input_identity, position, state, revision, stamp, digest)
                VALUES(?,?,?,?,?,?,?,?)
                """, [.text(source.rawValue), .text(reached.holdsForgotten ? input.bareID ?? input.id : input.id), .text(input.identity),
                      .integer(batch.next.position), .text(isBare ? nil : batch.next.state), .integer(expected.revision + 1),
                      .text(batch.next.stamp), .text(isBare ? nil : batch.next.digest)])
            ledger?.saved(input, hasMore: batch.hasMore)
            if !grouped {
                if ledger == nil { try Self.dropCoverage(of: source, in: database) } else { try ledger!.write(in: database) }
            }
            return true
        }
        let isSaved = try grouped ? write() : locked { try database.transaction(write) }
        guard isSaved else { return false }
        point.revision += 1
        (report, pass) = (result, reached)
        return true
    }

    /// Those of the session's records that do not say what it says now.
    private static func behind(
        _ session: SessionStanding, of source: SourceID, in database: SQLiteConnection
    ) throws -> [(record: ActivityRecord, rank: Int)] {
        try database.query("""
            SELECT \(columns), r.copy_rank FROM records r
            WHERE source=? AND source_reference>=? AND source_reference<? AND session_id=?
                AND (working_folder IS NOT ? OR source_revision IS NOT ?)
            """, [.text(source.rawValue), .text(session.references.lowerBound), .text(session.references.upperBound), .text(session.id),
                  .text(session.folder), .text(session.revision)]) { (record($0), Int($0.integer(26) ?? 0)) }
    }

    /// Returns whether words went that have to be erased.
    private func bringInLine(
        _ session: SessionStanding, of source: SourceID, _ input: SourceInput, _ pass: Pass, into report: inout IngestReport
    ) throws -> Bool {
        var supersedes = false
        for (record, rank) in try Self.behind(session, of: source, in: database) {
            // Where a copy was read says nothing of the session's folder. Nor does this file of one that is there twice.
            var isOwn = rank == 0
            if case .file(let path, _)? = record.original, path != input.id, pass.listed.contains(path) { isOwn = false }
            let settled = try session.settle(record, isOwn ? session.folder : record.workingFolder, session.revision)
            guard settled.workingFolder != record.workingFolder || settled.sourceRevision != record.sourceRevision else { continue }
            if try upsert(settled, copyRank: rank, in: nil, into: &report) == .replacedRevision { supersedes = true }
        }
        return supersedes
    }

    private enum Upserted {
        case done
        /// Nothing was stored.
        case forgotten
        /// It replaced another revision of the item, whose text must then be
        /// erased from the file like any deleted one.
        case replacedRevision
    }

    private func upsert(
        _ record: ActivityRecord, copyRank: Int, in pass: Pass?, of session: SessionStanding? = nil, into report: inout IngestReport
    ) throws -> Upserted {
        let id = SQLiteValue.text(record.id)
        if try database.integer("SELECT count(*) FROM forgotten WHERE id=?", [id]) > 0 {
            report.forgotten += 1
            return .forgotten
        }
        let stored = try database.query("SELECT \(Self.columns), r.copy_rank FROM records r WHERE id=?", [id]) {
            (record: Self.record($0), rank: Int($0.integer(26) ?? 0))
        }.first
        var (record, copyRank) = (record, copyRank)
        if let stored, let session {
            // Whichever of the two stays, it is also kept from what the other one is. This is the only place where one of
            // them gives way, so nothing that was said of an item is lost with the record it was said of.
            let stays = stored.rank < copyRank
                || pass?.keeps(stored.record.original, rank: stored.rank, over: record, rank: copyRank) ?? false
            let (one, other) = stays ? (stored.record, record) : (record, stored.record)
            record = try session.settle(one, one.workingFolder, other.sourceRevision)
            if stays { copyRank = stored.rank }
        } else if let stored, let pass, pass.keeps(stored.record.original, rank: stored.rank, over: record, rank: copyRank) {
            report.unchanged += 1
            return .done
        }
        let existing = stored?.record
        var incoming = record
        // A replay of the same original keeps its derived label until the pass has all the evidence.
        var samePath = true
        if let existing, incoming.source == "pi" || incoming.source == "grok-build",
           case .file(let before, _)? = existing.original, case .file(let after, _)? = incoming.original {
            samePath = before.utf8.elementsEqual(after.utf8)
            if samePath, existing.sessionID == incoming.sessionID, incoming.startedFrom == nil {
                incoming.startedFrom = existing.startedFrom
            }
        }
        // The project is the resolver's to set, so it survives an update unless
        // the folder it was worked out from changed.
        incoming.project = existing?.workingFolder == record.workingFolder ? existing?.project : nil
        // The reference must follow the source's spelling, which `==` ignores.
        if let existing, samePath, existing == incoming, stored?.rank == copyRank,
           existing.sourceReference.utf8.elementsEqual(incoming.sourceReference.utf8) {
            report.unchanged += 1
            return .done
        }
        var path: String?, offset: Int64?, row: String?
        switch incoming.original {
        case .file(let file, let position): (path, offset) = (file, position)
        case .row(let database, let key): (path, row) = (database, key)
        case nil: break
        }
        try database.run("""
            INSERT INTO records(id, source, source_reference, session_id, kind, detail, start_ms, end_ms,
                working_folder, branch, started_from, app_name, app_id, window_title, address,
                original_path, original_offset, original_row, project_id, project_confidence, text, withholding,
                source_revision, prompt_origin, prompt_automated, copy_rank)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
                source_reference=excluded.source_reference, session_id=excluded.session_id, kind=excluded.kind, detail=excluded.detail,
                start_ms=excluded.start_ms, end_ms=excluded.end_ms,
                working_folder=excluded.working_folder, branch=excluded.branch, started_from=excluded.started_from,
                app_name=excluded.app_name, app_id=excluded.app_id,
                window_title=excluded.window_title, address=excluded.address,
                original_path=excluded.original_path, original_offset=excluded.original_offset,
                original_row=excluded.original_row,
                project_id=excluded.project_id, project_confidence=excluded.project_confidence,
                project_rule=CASE WHEN excluded.project_id IS NOT NULL THEN records.project_rule END, text=excluded.text,
                withholding=excluded.withholding, source_revision=excluded.source_revision,
                prompt_origin=excluded.prompt_origin, prompt_automated=excluded.prompt_automated, copy_rank=excluded.copy_rank
            """, [
                id, .text(incoming.source.rawValue), .text(incoming.sourceReference), .text(incoming.sessionID),
                .text(incoming.kind.rawValue), .text(incoming.detail), .integer(incoming.startMs), .integer(incoming.endMs),
                .text(incoming.workingFolder), .text(incoming.branch), .text(incoming.startedFrom),
                .text(incoming.appName), .text(incoming.appID), .text(incoming.windowTitle), .text(incoming.address),
                .text(path), .integer(offset), .text(row),
                .text(incoming.project?.projectID), .real(incoming.project?.confidence), .text(incoming.text),
                incoming.withholding.isEmpty ? .text(nil) : Self.json(incoming.withholding.map(\.rawValue).sorted()),
                .text(incoming.sourceRevision),
                .text(incoming.promptOrigin?.rawValue), .integer(incoming.isAutomatedPrompt ? 1 : 0), .integer(Int64(copyRank))
            ])
        if existing == nil { report.inserted += 1 } else { report.updated += 1 }
        return existing != nil && existing?.sourceRevision != incoming.sourceRevision ? .replacedRevision : .done
    }

    private func removeObsolete(by adapter: some SourceAdapter, into report: inout IngestReport, progress: (Int, Int) -> Void) throws {
        for pause in [0] + Self.retryPauses {
            try Task.checkCancellation()
            usleep(pause)
            do {
                report.removed = try removeObsolete(by: adapter, progress: progress)
                report.deletionCheckFailed = false
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch is DeletionsNotReported {
                return
            } catch let error as ActivityStoreError {
                throw error
            } catch {
                report.deletionCheckFailed = true
                let refusal = Self.note(error, in: &report)
                if refusal?.reach == .source { throw error }
                if refusal?.mayPassSoon != true { return }
            }
        }
    }

    /// Removes nothing unless every page was answered and the pass confirmed.
    /// Another ingest may meanwhile have stored an item that now has one of
    /// these references. That one was not asked about and stays.
    private func removeObsolete(by adapter: some SourceAdapter, progress: (Int, Int) -> Void) throws -> Int {
        var obsolete: [HeldItem] = []
        var last = ""
        var pass: Reconciliation?
        let saves = try reading { try Self.saves(of: adapter.source, in: $0) }
        while true {
            try Task.checkCancellation()
            let page = try reading {
                try $0.query("""
                    SELECT source_reference, source_revision FROM records WHERE source=? AND source_reference>?
                    ORDER BY source_reference LIMIT 5000
                    """, [.text(adapter.source.rawValue), .text(last)]) { HeldItem(reference: $0.text(0) ?? "", revision: $0.text(1)) }
            }
            guard let end = page.last?.reference else { break }
            let current = try pass ?? adapter.reconciliation()
            pass = current
            progress(0, 0)
            let gone = try current.obsolete(page)
            obsolete += page.filter { gone.contains($0.reference) }
            last = end
        }
        let source = SQLiteValue.text(adapter.source.rawValue)
        if try pass == nil && reading({ try $0.integer("SELECT count(*) FROM cursors WHERE source=?", [source]) }) > 0 {
            // No records, but an input may be gone.
            pass = try adapter.reconciliation()
        }
        guard let pass else { return 0 }
        return try withExtendedLifetime(pass) {
            let isGone = "source=? AND input_id NOT IN (SELECT value FROM json_each(?))"
            let current = try pass.currentInputs.map { [source, Self.json(Array(try $0()))] }
            try Task.checkCancellation()
            try pass.confirm()
            try Task.checkCancellation()
            let hasGone = try current.map { values in
                try reading { try $0.integer("SELECT count(*) FROM cursors WHERE \(isGone)", values) } > 0
            } ?? false
            guard !obsolete.isEmpty || hasGone else { return 0 }
            let items = String(decoding: try JSONEncoder().encode(obsolete.map { [$0.reference, $0.revision] }), as: UTF8.self)
            let removed = try locked {
                try database.transaction {
                    try Task.checkCancellation()
                    // Without a revision there is no telling whether it is the same item.
                    if obsolete.contains(where: { $0.revision == nil }) {
                        guard try Self.saves(of: adapter.source, in: database) == saves else { throw Self.savedMeanwhile }
                    }
                    let removed = obsolete.isEmpty ? 0 : try delete(
                        where: """
                            row IN (SELECT r.row FROM json_each(?) item CROSS JOIN records r
                                ON r.source=? AND r.source_reference=json_extract(item.value, '$[0]')
                                AND r.source_revision IS json_extract(item.value, '$[1]'))
                            """, [.text(items), source], remember: false)
                    if let current, try database.run("DELETE FROM cursors WHERE \(isGone)", current) > 0 {
                        // Their ids are to leave the file as well.
                        try database.run("INSERT INTO erasures DEFAULT VALUES")
                    }
                    return removed
                }
            }
            _ = try erase(waiting: false)
            return removed
        }
    }

    /// Changes whenever an ingest saves something from this source.
    static func saves(of source: SourceID, in connection: SQLiteConnection) throws -> [Int64] {
        let revisions = try connection.integer("SELECT ifnull(sum(revision), 0) FROM cursors WHERE source=?", [.text(source.rawValue)])
        return [try resets(of: source, in: connection), revisions]
    }
    private static let savedMeanwhile = SourceRefusal(
        reason: "Another ingest saved items while deletions were being checked", mayPassSoon: true)
}

/// Each file can be read independently. Capture has a different reconciliation
/// order and must never participate in this pass.
package protocol SessionAdapter: SourceAdapter {
    /// The format in its cursors' stamps, or nil if it cannot be told that way
    /// whether a file has been read. All files then count as unread until the
    /// pass has looked at them.
    var fileFormat: Int? { get }
    /// For an adapter that has several, all of them.
    var fileFormats: [Int] { get }
}
extension SessionAdapter {
    package var fileFormat: Int? { nil }
    package var fileFormats: [Int] { fileFormat.map { [$0] } ?? [] }
}
extension ClaudeCodeAdapter: SessionAdapter { package var fileFormat: Int? { Self.format } }
extension CodexSessionAdapter: SessionAdapter { package var fileFormat: Int? { Self.format } }
extension PiSessionAdapter: SessionAdapter { package var fileFormat: Int? { Self.format } }
/// Its summaries are not in the stamp. They say what the lines mean, not that there are more: a pass looks at every
/// file anyway and reads one again whose summary says something else.
extension GrokBuildAdapter: SessionAdapter { package var fileFormats: [Int] { Self.formats } }

extension ActivityStore {
    private struct SessionFile {
        let adapter: any SessionAdapter
        let limit: SessionReadLimit
        let input: SourceInput
        var point: ResumePoint
        var pass: Pass
        var finished = false
        var retry = false
    }

    /// Only a completed read can supply a new link. A missing T3 store (including a clean quit)
    /// leaves existing labels alone. A successful snapshot can withdraw a key even for a pruned file.
    private struct T3Links {
        let store: T3Store
        var pi: [String] = []
        var grok: [[String]] = []

        mutating func finished(_ source: SourceID, _ input: SourceInput, _ batch: SourceBatch) {
            guard input.isFile else { return }
            if source == "pi", store.pi.contains(Data(input.id.utf8)) { pi.append(input.id) }
            if source == "grok-build", let session = batch.session?.id, store.grokBuild.contains(session),
               session.utf8.allSatisfy({ $0 < 128 }) {
                let suffix = "/\(session)/updates.jsonl".utf8
                if input.id.utf8.suffix(suffix.count).elementsEqual(suffix) { grok.append([input.id, session]) }
            }
        }

        func apply(in db: SQLiteConnection, sources: Set<SourceID>) throws {
            if sources.contains("pi") {
                try db.run("""
                    UPDATE records SET started_from=NULL WHERE source='pi' AND started_from='t3-code'
                    AND original_path NOT IN (SELECT value FROM json_each(?))
                    """, [ActivityStore.json(store.pi.map { String(decoding: $0, as: UTF8.self) })])
                if !pi.isEmpty {
                    try db.run("""
                        UPDATE records SET started_from='t3-code' WHERE source='pi' AND started_from IS NULL
                        AND original_offset IS NOT NULL AND original_path IN (SELECT value FROM json_each(?))
                        """, [ActivityStore.json(pi)])
                }
            }
            if sources.contains("grok-build") {
                try db.run("""
                    UPDATE records SET started_from=NULL WHERE source='grok-build' AND started_from='t3-code'
                    AND session_id NOT IN (SELECT value FROM json_each(?))
                    """, [ActivityStore.json(Array(store.grokBuild))])
                if !grok.isEmpty {
                    // A fork can hold an event from another session. Only the owning file and session together count.
                    let pairs = String(decoding: try JSONEncoder().encode(grok), as: UTF8.self)
                    try db.run("""
                        UPDATE records SET started_from='t3-code' WHERE source='grok-build' AND started_from IS NULL
                        AND original_offset IS NOT NULL AND copy_rank=0 AND (original_path, session_id) IN
                            (SELECT json_extract(value,'$[0]'), json_extract(value,'$[1]') FROM json_each(?))
                        """, [.text(pairs)])
                }
            }
        }
    }

    /// Read ahead by one batch per reader. Only this task owns the passes,
    /// checks revisions and commits. A read ahead of a conflict is discarded.
    /// Every group is saved with what is then left of each source, see
    /// `CoverageLedger`. A source that could not be listed keeps what it had.
    /// `listed` gets every file, the one changed last first, before any is read.
    /// `clearing` is called before deleted text is cleared from the file, which can take a minute.
    @discardableResult
    @concurrent package func ingestSessions(
        _ adapters: [any SessionAdapter], readers: Int = 4, priority: TaskPriority = .userInitiated,
        limits: [SourceID: SessionReadLimit] = [:], t3Home: URL? = nil,
        progress: @Sendable (Int, Int, Date?) async -> Void = { _, _, _ in },
        listed: @Sendable ([SourceInput]) -> Void = { _ in }, clearing: @Sendable () async -> Void = {}
    ) async throws -> [SourceID: IngestReport] {
        var links = t3Home.flatMap(T3Store.read(below:)).map { T3Links(store: $0) }
        var files: [SessionFile] = []
        var reports: [SourceID: IngestReport] = [:]
        var ledgers: [SourceID: CoverageLedger] = [:]
        var stalled = Set<SourceID>()
        func failed(_ source: SourceID, _ error: Error) {
            stalled.insert(source)
            reports[source]!.failedInputs.append(source.rawValue)
            _ = Self.note(error, in: &reports[source]!)
        }
        var remaining: Int64 = 0
        for adapter in adapters {
            try Task.checkCancellation()
            reports[adapter.source] = IngestReport()
            let saved = try savedCursors(of: adapter.source)
            var ledger = CoverageLedger(source: adapter.source, saves: saved.saves)
            let limit = limits[adapter.source] ?? SessionReadLimit(.seconds(30))
            let inputs: [SourceInput]
            do {
                guard !limit.busy else { throw SourceRefusal(reason: "Previous read is still stalled") }
                inputs = try await limit.call(priority: priority) { try adapter.inputs() }
            } catch {
                try Task.checkCancellation()
                failed(adapter.source, error)
                continue
            }
            let listed = Set(inputs.map(\.id))
            for input in inputs {
                let point = saved.resumePoint(for: input)
                ledger.list(input, after: point.cursor, formats: adapter.fileFormats)
                remaining += max(0, (input.size ?? 0) - (point.cursor?.position ?? 0))
                files.append(SessionFile(adapter: adapter, limit: limit, input: input, point: point, pass: Pass(listed: listed)))
            }
            ledgers[adapter.source] = ledger
        }
        files.sort { ($0.input.modified ?? .distantFuture) > ($1.input.modified ?? .distantFuture) }
        listed(files.map(\.input))
        // About 24 KB per record in the measured sessions. Estimate from unread
        // bytes so we don't have to parse the files to choose the writer budget.
        let restore = try sessionWriteBudget(remaining)
        // Without the gate: a reader whose pass was ended by a turn is refused it, and would keep the large budget.
        defer { if let restore { try? database.set(restore) } }

        var pending: [(Int, SourceBatch)] = []
        var records = 0, front = 0, completed = 0
        var last = ContinuousClock.now
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let week = calendar.date(byAdding: .day, value: -6, to: today)!
        var marks = [today, week]
        func commit() async throws {
            guard !pending.isEmpty else { return }
            // Do not hold the writer lock across filesystem calls.
            let grouped = Dictionary(grouping: pending.map(\.0)) { files[$0].adapter.source }
            for (source, indices) in grouped where !stalled.contains(source) {
                let inputs = indices.map { files[$0].input }
                do {
                    let changed = try await files[indices[0]].limit.call(priority: priority) { inputs.indices.filter { !inputs[$0].isStillInPlace } }
                    for offset in changed {
                        let index = indices[offset]
                        files[index].retry = true
                        ledgers[source]?.leave(files[index].input)
                        front = min(front, index)
                    }
                } catch {
                    try Task.checkCancellation()
                    failed(source, error)
                }
            }
            try locked {
                try database.transaction {
                    var hasMoved = false
                    for (index, batch) in pending {
                        try Task.checkCancellation()
                        var file = files[index]
                        guard !file.retry else { continue }
                        let source = file.adapter.source
                        guard !stalled.contains(source) else { continue }
                        let revision = file.point.revision
                        if file.pass.begin(batch, after: file.point.cursor),
                           try save(batch, from: source, input: file.input, readAt: &file.point,
                                    in: &file.pass, into: &reports[source]!, covering: &ledgers[source], grouped: true) {
                            hasMoved = hasMoved || file.point.revision != revision
                            file.point.cursor = batch.next
                            if !batch.hasMore {
                                file.pass.seen.removeAll()
                                links?.finished(source, file.input, batch)
                            }
                        } else {
                            file.retry = true
                            ledgers[source]?.leave(file.input)
                            front = min(front, index)
                        }
                        files[index] = file
                    }
                    if hasMoved { for source in ledgers.keys { try ledgers[source]!.write(in: database) } }
                }
            }
            pending.removeAll(keepingCapacity: true)
            records = 0
            last = .now
        }
        try await withThrowingTaskGroup(of: (Int, Result<[SourceBatch], Error>).self) { group in
            func schedule(_ index: Int, after cursor: SourceCursor?) {
                let adapter = files[index].adapter, input = files[index].input, limit = files[index].limit
                let skip = stalled.contains(adapter.source)
                group.addTask(priority: priority) {
                    if skip { return (index, .success([])) }
                    do {
                        let batches = try await limit.call(priority: priority) {
                            var batches = [SourceBatch](), after = cursor
                            // Keep reading while the writer saves the previous group.
                            repeat {
                                try Task.checkCancellation()
                                let batch = try autoreleasepool { try adapter.read(input, after: after) }
                                guard !batch.hasMore || batch.next != after else { throw CocoaError(.fileReadCorruptFile) }
                                batches.append(batch)
                                after = batch.next
                                if !batch.hasMore || batch.next.position - (cursor?.position ?? 0) >= 16 << 20 { break }
                            } while batches.count < 16
                            return batches
                        }
                        return (index, .success(batches))
                    } catch { return (index, .failure(error)) }
                }
            }
            var next = min(max(1, readers), files.count)
            for index in 0..<next { schedule(index, after: files[index].point.cursor) }
            while let (index, result) = try await group.next() {
                try Task.checkCancellation()
                var more = false
                let source = files[index].adapter.source
                switch result {
                case .success(let batches) where !files[index].retry && !stalled.contains(source):
                    for batch in batches {
                        pending.append((index, batch))
                        records += batch.records.count
                    }
                    if let batch = batches.last, batch.hasMore {
                        more = true
                        schedule(index, after: batch.next)
                    }
                case .failure(let error as SourceRefusal) where error.reach == .source:
                    failed(source, error)
                default:
                    files[index].retry = true
                    if !stalled.contains(source) { ledgers[source]?.leave(files[index].input) }
                }
                if !more {
                    files[index].finished = true
                    completed += 1
                    if next < files.count {
                        schedule(next, after: files[next].point.cursor)
                        next += 1
                    }
                    while front < files.count && files[front].finished && !files[front].retry { front += 1 }
                }
                let newest = front < files.count ? files[front].input.modified ?? .distantFuture : nil
                let crossed = marks.first.map { (newest ?? .distantPast) < $0 } ?? false
                if crossed { marks.removeAll { (newest ?? .distantPast) < $0 } }
                if crossed || records >= 2000 || pending.count >= 128 || .now - last >= .milliseconds(400) || group.isEmpty {
                    try await commit()
                    let through = front < files.count ? files[front].input.modified ?? .distantFuture : nil
                    await progress(completed, files.count, stalled.isEmpty ? through : .distantFuture)
                }
            }
        }
        try Task.checkCancellation()
        for adapter in adapters {
            let source = adapter.source
            if stalled.contains(source) { continue }
            // Unreadable or replaced inputs get the normal re-list, retry and
            // refusal handling. Other sources keep their successful groups.
            let retry = files.filter { $0.retry && $0.adapter.source == source }
            if !retry.isEmpty {
                let tried = Dictionary(retry.map { ($0.input.id, $0.input) }, uniquingKeysWith: { $1 }), ids = Set(tried.keys)
                let saved = try savedCursors(of: source)
                let prior = reports[source]!, known = ledgers[source]
                do {
                    (reports[source], ledgers[source], links) = try await retry[0].limit.call(priority: priority) { [links] in
                        var report = prior, ledger = known, links = links
                        let inputs = try adapter.inputs(), listed = Set(inputs.map(\.id))
                        let failed = try self.read(inputs.filter { ids.contains($0.id) }, of: listed, after: saved,
                                                   from: adapter, into: &report, covering: &ledger, progress: { _, _ in }) {
                            links?.finished(source, $0, $1)
                        }
                        report.failedInputs += ids.subtracting(listed).union(failed).sorted()
                        for id in Set(report.failedInputs.dropFirst(prior.failedInputs.count)) {
                            guard let input = tried[id] else { continue }
                            ledger?.fail(input, listed: inputs.first { $0.id == id })
                        }
                        return (report, ledger, links)
                    }
                } catch {
                    try Task.checkCancellation()
                    failed(source, error)
                    continue
                }
            }
            try removeObsolete(by: adapter, into: &reports[source]!, progress: { _, _ in })
        }
        // What came of the files tried again, and of a pass without a group. Writes nothing if nothing changed.
        try locked {
            try database.transaction {
                for source in ledgers.keys { try ledgers[source]!.write(in: database) }
                if let links {
                    try database.stoppable({ Task.isCancelled }) {
                        try links.apply(in: database, sources: Set(reports.keys))
                    }
                }
                try Task.checkCancellation()
            }
        }
        if try pendingErasure() != nil { await clearing() }
        let erasure = try erase(waiting: false)
        for source in reports.keys { reports[source]!.erasure = erasure }
        return reports
    }

    private func sessionWriteBudget(_ bytes: Int64) throws -> String? {
        guard bytes > 240_000_000 else { return nil }
        return try locked {
            let cache = try database.integer("PRAGMA cache_size")
            let pages = try database.integer("PRAGMA wal_autocheckpoint")
            let size = try database.integer("PRAGMA page_size")
            let empty = try database.integer("SELECT EXISTS(SELECT 1 FROM records)") == 0
            let kb: Int64 = empty || bytes > 2_400_000_000 ? 262144 : 65536
            try database.execute("PRAGMA cache_size=-\(kb); PRAGMA wal_autocheckpoint=\(kb * 1024 / size)")
            return "PRAGMA cache_size=\(cache); PRAGMA wal_autocheckpoint=\(pages)"
        }
    }
}
