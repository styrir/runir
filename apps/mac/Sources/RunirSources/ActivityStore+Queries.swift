import Foundation

/// Which records to return. Everything left nil matches everything.
public struct ActivityFilter: Sendable {
    public enum ProjectScope: Hashable, Sendable {
        case project(String)
        /// Records no project has been worked out for.
        case unattributed
    }
    /// Milliseconds since 1970 (`Date.milliseconds`), end excluded. Matches
    /// records that overlap it, not only those that start inside it.
    public var timeMs: Range<Int64>?
    /// With `.t3Code` also the records of other sources that name it. One that matches twice is still one record.
    public var sources: Set<SourceID>?
    public var kinds: Set<ActivityKind>?
    public var project: ProjectScope?

    public init(
        timeMs: Range<Int64>? = nil, sources: Set<SourceID>? = nil,
        kinds: Set<ActivityKind>? = nil, project: ProjectScope? = nil
    ) {
        self.timeMs = timeMs
        self.sources = sources
        self.kinds = kinds
        self.project = project
    }

    var sql: (condition: String, values: [SQLiteValue]) {
        var conditions = ["1"]
        var values: [SQLiteValue] = []
        if let timeMs {
            let overlap = ActivityStore.overlapping(timeMs)
            conditions.append(overlap.condition)
            values += overlap.values
        }
        // With a time range, that is what should find the rows: the plus signs
        // keep SQLite from reading a whole source or project instead.
        let column = timeMs == nil ? "" : "+"
        if let sources {
            let isNamed = "\(column)source IN (SELECT value FROM json_each(?))"
            conditions.append(sources.contains(.t3Code) ? "(\(isNamed) OR \(SourceID.isT3Code(column)))" : isNamed)
            values.append(ActivityStore.json(sources.map(\.rawValue)))
        }
        if let kinds {
            conditions.append("\(column)kind IN (SELECT value FROM json_each(?))")
            values.append(ActivityStore.json(kinds.map(\.rawValue)))
        }
        switch project {
        case .project(let id):
            conditions.append("\(column)project_id=?")
            values.append(.text(canonicalName(id)))
        case .unattributed: conditions.append("\(column)project_id IS NULL")
        case nil: break
        }
        return (conditions.joined(separator: " AND "), values)
    }
}

extension ActivityStore {
    /// Matching records, oldest first.
    public func records(matching filter: ActivityFilter = ActivityFilter(), limit: Int? = nil) throws -> [ActivityRecord] {
        let (condition, values) = filter.sql
        // With a time range the indexes must find the rows, not supply the
        // order; the plus sign tells SQLite so.
        let order = filter.timeMs == nil ? "start_ms" : "+start_ms"
        return try readingActivity {
            try $0.query(
                "SELECT \(Self.columns) FROM records r WHERE \(condition) ORDER BY \(order), id LIMIT ?",
                values + [.integer(Int64(limit ?? -1))], Self.record)
        }
    }

    public func record(id: String) throws -> ActivityRecord? {
        try readingActivity { try $0.query("SELECT \(Self.columns) FROM records r WHERE id=?", [.text(id)], Self.record).first }
    }

    public func count(matching filter: ActivityFilter = ActivityFilter()) throws -> Int {
        let (condition, values) = filter.sql
        return try readingActivity { Int(try $0.integer("SELECT count(*) FROM records WHERE \(condition)", values)) }
    }

    /// Records whose text, window title or address contains every word of
    /// `words`, best match first. Case and accents are ignored. The words are
    /// taken literally: there is no query syntax to get wrong.
    public func search(_ words: String, matching filter: ActivityFilter = ActivityFilter(), limit: Int = 100) throws -> [ActivityRecord] {
        let query = Self.literalQuery(words)
        guard !query.isEmpty else { return [] }
        let (condition, values) = filter.sql
        return try searchingActivity {
            try $0.query("""
                SELECT \(Self.columns) FROM records_fts f JOIN records r ON r.row=f.rowid
                WHERE records_fts MATCH ? AND \(condition) ORDER BY f.rank, r.start_ms DESC LIMIT ?
                """, [.text(query)] + values + [.integer(Int64(limit))], Self.record)
        }
    }

    static func literalQuery(_ words: String) -> String { literalTerms(words).joined(separator: " ") }

    /// Each word as a quoted FTS5 string. Works on Unicode scalars, as SQLite
    /// does: a quote followed by a combining mark is one Swift `Character`, and
    /// not equal to a quote, but it would still end the string.
    static func literalTerms(_ words: String) -> [String] {
        words.unicodeScalars.split { $0.properties.isWhitespace || $0.value == 0 }.map { word in
            var term = String.UnicodeScalarView("\"".unicodeScalars)
            for scalar in word {
                if scalar == "\"" { term.append(scalar) }
                term.append(scalar)
            }
            term.append("\"")
            return String(term)
        }
    }

    // MARK: Projects

    /// Adds a project, or replaces the name and folder of one with the same id.
    public func save(_ project: Project) throws {
        try save(project, automatic: false)
    }

    /// An explicit save or assignment makes the project the owner's to keep.
    func save(_ project: Project, automatic: Bool) throws {
        try locked {
            _ = try database.run("""
                INSERT INTO projects(id, name, root_folder, automatic) VALUES(?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name, root_folder=excluded.root_folder, automatic=excluded.automatic
                WHERE automatic >= excluded.automatic
                  AND (name IS NOT excluded.name OR root_folder IS NOT excluded.root_folder OR automatic <> excluded.automatic)
                """, [.text(project.id), .text(project.name), .text(project.rootFolder), .integer(automatic ? 1 : 0)])
        }
    }

    public func projects() throws -> [Project] {
        try readingActivity {
            try $0.query("SELECT id, name, root_folder FROM projects ORDER BY name, id") {
                Project(id: $0.text(0) ?? "", name: $0.text(1) ?? "", rootFolder: $0.text(2))
            }
        }
    }

    /// Working folders that have records with no project yet: what a resolver
    /// has left to do after an ingest.
    public func unattributedWorkingFolders() throws -> [String] {
        try readingActivity {
            try $0.query("""
                SELECT DISTINCT working_folder FROM records
                WHERE project_id IS NULL AND working_folder IS NOT NULL AND working_folder <> '' ORDER BY working_folder
                """) { $0.text(0) ?? "" }
        }
    }

    /// Sets (or with nil clears) the project of every record from a working
    /// folder. Returns how many records it covers. The project must be saved first.
    @discardableResult
    public func attribute(_ project: ProjectAttribution?, toWorkingFolder folder: String) throws -> Int {
        try setProject(project, where: "working_folder=?", [.text(folder)])
    }

    /// The same for single records, when the folder alone does not decide it.
    @discardableResult
    public func attribute(_ project: ProjectAttribution?, toRecordIDs ids: [String]) throws -> Int {
        try setProject(project, where: "id IN (SELECT value FROM json_each(?))", [Self.json(ids)])
    }

    private func setProject(_ project: ProjectAttribution?, where condition: String, _ values: [SQLiteValue]) throws -> Int {
        try locked {
            if let project {
                guard (0...1).contains(project.confidence) else {
                    throw ActivityStoreError.invalidAttribution("confidence must be between 0 and 1")
                }
                guard try database.integer("SELECT count(*) FROM projects WHERE id=?", [.text(project.projectID)]) == 1 else {
                    throw ActivityStoreError.invalidAttribution("the project has not been saved")
                }
            }
            return try database.run(
                "UPDATE records SET project_id=?, project_confidence=?, project_rule=? WHERE \(condition)",
                [.text(project?.projectID), .real(project?.confidence), .text(project?.rule?.rawValue)] + values)
        }
    }

    // MARK: Shared SQL

    static func overlapping(_ range: Range<Int64>) -> (condition: String, values: [SQLiteValue]) {
        guard !range.isEmpty else { return ("0", []) }
        let start = SQLiteValue.integer(range.lowerBound), end = SQLiteValue.integer(range.upperBound)
        let (early, overflow) = range.lowerBound.subtractingReportingOverflow(21_600_000)
        // A record with no duration belongs to the range it starts in. Written
        // in two parts so that neither reads all earlier history: records that
        // start in the range or up to six hours before it, and records longer
        // than that. The second must repeat the condition of the index
        // `records_timeline_long` word for word, or SQLite will not use it.
        return ("""
            ((start_ms>=? AND start_ms<? AND (end_ms>? OR start_ms>=?)) \
            OR (end_ms - start_ms > 21600000 AND end_ms>? AND start_ms<?))
            """, [.integer(overflow ? .min : early), end, start, start, start, end])
    }

    static func json(_ strings: [String]) -> SQLiteValue {
        // Encoding an array of strings cannot fail.
        .text(String(decoding: try! JSONEncoder().encode(strings), as: UTF8.self))
    }

    static let columns = """
        r.source, r.source_reference, r.session_id, r.kind, r.detail, r.start_ms, r.end_ms, \
        r.working_folder, r.branch, r.started_from, r.app_name, r.app_id, r.window_title, r.address, \
        r.original_path, r.original_offset, r.original_row, r.project_id, r.project_confidence, r.text, r.id, r.project_rule, \
        r.withholding, r.source_revision, r.prompt_origin, r.prompt_automated
        """

    static func record(_ row: SQLiteRow) -> ActivityRecord {
        var original: OriginalPointer?
        if let path = row.text(14) {
            if let offset = row.integer(15) { original = .file(path: path, offset: offset) }
            if let key = row.text(16) { original = .row(database: path, id: key) }
        }
        var project: ProjectAttribution?
        if let id = row.text(17), let confidence = row.real(18) {
            project = ProjectAttribution(projectID: id, confidence: confidence, rule: row.text(21).flatMap(ProjectResolver.Rule.init))
        }
        // Unreadable reasons still withhold.
        let withholding = row.text(22).map {
            Set((try? JSONDecoder().decode([String].self, from: Data($0.utf8)))?.map { WithholdingReason(rawValue: $0) } ?? [.localOnly])
        } ?? []
        return ActivityRecord(
            storedID: row.text(20) ?? "", source: SourceID(rawValue: row.text(0) ?? ""), sourceReference: row.text(1) ?? "",
            sessionID: row.text(2), kind: ActivityKind(rawValue: row.text(3) ?? ""), detail: row.text(4),
            startMs: row.integer(5) ?? 0, endMs: row.integer(6) ?? 0,
            workingFolder: row.text(7), branch: row.text(8), startedFrom: row.text(9),
            appName: row.text(10), appID: row.text(11), windowTitle: row.text(12), address: row.text(13),
            original: original, promptOrigin: row.text(24).map { PromptOrigin(rawValue: $0) ?? .unknown },
            isAutomatedPrompt: row.integer(25) == 1, text: row.text(19) ?? "", withholding: withholding,
            sourceRevision: row.text(23), project: project)
    }
}

extension ActivityStore {
    /// Development snapshots only. A live writer must supply its own reader.
    ///
    /// Reads whatever state the store was left in and changes nothing. With no log, or an empty one, the file is
    /// whole and is read as `immutable`, which creates no sidecar. With a log, which is what an app that is running
    /// or ended abruptly leaves, the log is read too: through its index if there is one (`readonly_shm`, which
    /// writes nothing, the index included), or through an index built in memory if the abrupt end lost it. A read
    /// with no live writer must see the same files afterwards, with the same sizes and times; one with a live
    /// writer sees the store's file and log change meanwhile, and has only to see the same store.
    package static func timelineSnapshot(directory: URL, time: Range<Date>) throws
        -> (records: [ActivityRecord], names: [String: String]) {
        guard let resolved = realpath(directory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/activity.sqlite"
        let file = StoreFile(path: path)
        func size(_ name: String) -> Int {
            var info = stat()
            return lstat(name, &info) == 0 ? Int(info.st_size) : 0
        }
        /// Size and time of the file and its log, to see that a read of a resting store left them alone.
        func signature() -> [Int64] {
            [path, path + "-wal"].flatMap { name -> [Int64] in
                var info = stat()
                guard lstat(name, &info) == 0 else { return [-1, -1] }
                return [Int64(info.st_size), Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)]
            }
        }
        let identity = try file.inspect()
        let access: SQLiteConnection.Access = size(path + "-wal") == 0 ? .mainFileOnly
            : FileManager.default.fileExists(atPath: path + "-shm") ? .sharedLog : .logOnly
        let before = signature()
        let db = try SQLiteConnection(path: path, access: access, busyTimeoutMs: 0)
        let version = Int(try db.integer("PRAGMA user_version"))
        try StoreSchema.check(
            applicationID: db.integer("PRAGMA application_id"), version: version,
            supported: StoreSchema.migrations.count)
        guard version >= 2 else { throw ActivityStoreError.upgradeRequired }
        let records = try CaptureCleanup(directory: directory).visible(db) { try timelineRecords(in: time, database: $0) }
        let names = try db.query("SELECT id, name FROM projects") { ($0.text(0) ?? "", $0.text(1) ?? "") }
        guard try file.inspect() == identity else { throw ActivityStoreError.notAnActivityStore }
        if access != .sharedLog { guard signature() == before else { throw ActivityStoreError.notAnActivityStore } }
        return (records, Dictionary(names, uniquingKeysWith: { first, _ in first }))
    }
}
