import Foundation
import CSQLite
import CryptoKit

public enum MinniError: Error, CustomStringConvertible { case invalid(String); case database(String)
    public var description: String { switch self { case .invalid(let s), .database(let s): return s } }
}
public enum Clock {
    public static func milliseconds(_ date: Date = Date()) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    /// Making one takes a third of a millisecond, and an import reads thousands of times.
    private final class Formatters: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional = ISO8601DateFormatter(), whole = ISO8601DateFormatter()
        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            whole.formatOptions = [.withInternetDateTime]
        }
        func date(_ value: String) -> Date? { lock.withLock { fractional.date(from: value) ?? whole.date(from: value) } }
        func string(_ date: Date) -> String { lock.withLock { fractional.string(from: date) } }
    }
    private static let formatters = Formatters()
    public static func parse(_ value: String) throws -> Int64 {
        guard let date = formatters.date(value) else { throw MinniError.invalid("Expected ISO 8601 time with offset: \(value)") }
        return milliseconds(date)
    }
    public static func iso(_ ms: Int64) -> String {
        formatters.string(Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}
public enum DataDirectory {
    public static func url() -> URL {
        if let override = ProcessInfo.processInfo.environment["MINNI_DATA_DIR"], !override.isEmpty { return URL(fileURLWithPath: override, isDirectory: true) }
        return standard
    }
    /// Where the agent keeps its data when nothing else is named.
    public static var standard: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Minni", isDirectory: true)
    }
    public static func prepare(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var value = URLResourceValues()
        value.isExcludedFromBackup = true
        var directory = url
        try directory.setResourceValues(value)
        let tokens = url.appendingPathComponent("tokens", isDirectory: true)
        try FileManager.default.createDirectory(at: tokens, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tokens.path)
    }
}

public struct EventInput: Sendable {
    public var id: String; public var ts: Int64; public var app: String; public var bundleID: String
    public var windowTitle: String; public var url: String?; public var kind: String; public var text: String
    public var source: String; public var flags: [String]
    public init(id: String = UUID().uuidString, ts: Int64, app: String, bundleID: String, windowTitle: String, url: String? = nil, kind: String, text: String, source: String = "minni", flags: [String] = []) {
        self.id=id; self.ts=ts; self.app=app; self.bundleID=bundleID; self.windowTitle=windowTitle; self.url=url; self.kind=kind; self.text=text; self.source=source; self.flags=flags
    }
}
public enum CaptureInsertResult: Equatable, Sendable {
    case insertedKeyframe(chars: Int), insertedDelta(chars: Int), nearDuplicate
    case inserted, dedupe
    /// `whileRunning` said that capture has stopped. Nothing was stored.
    case stopped
    public var didInsert: Bool {
        switch self {
        case .insertedKeyframe, .insertedDelta, .inserted: true
        case .nearDuplicate, .dedupe, .stopped: false
        }
    }
}
public struct RecallItem: Codable, Sendable {
    public let id: String; public let type: String; public let ts: String; public let end: String?
    public let app: String?; public let bundleId: String?; public let window: String?; public let url: String?
    public let name: String?; public let text: String; public let source: String; public let flags: [String]
    public var kind: String? = nil
    public var conversationId: String? = nil
    public var anchorId: String? = nil
}
public struct AccessRecord: Sendable {
    /// The log row. Later reads have higher numbers.
    public let id: Int64
    /// When the read was logged, in milliseconds since 1970.
    public let time: Int64
    public let consumerID: String; public let tool: String; public let start: Int64?; public let end: Int64?
    public let resultCount: Int; public let withheldCount: Int
}

public final class EventStore: @unchecked Sendable {
    private var db: OpaquePointer
    private let lock = NSRecursiveLock()
    /// Forget, expiry and snapshots, with connections of their own. It holds the store's lease and its turn among the
    /// users of the store in this process. nil for a store that only reads.
    let upkeep: StoreUpkeep?
    public let directory: URL
    /// True for a store given out by `reading`. Everything that would write throws.
    public let isReadOnly: Bool
    private var readingEnded = false

    /// Reads the store without creating or changing anything; see `ReadOnlyStore` for exactly what
    /// that covers and when it refuses. `work` gets a store that sees one moment, may run more than
    /// once, and must not keep the store or open a writable one on the same directory.
    /// Throws `CaptureReadError.storeMissing` when there is no store. No schema statement runs, so a
    /// query on a table that an older agent did not have fails.
    public static func reading<T>(directory: URL = DataDirectory.url(), _ work: (EventStore) throws -> T) throws -> T {
        try ReadOnlyStore.withConnection(directory: directory, duringCleanup: true) { connection in
            let store = EventStore(reading: connection, directory: directory)
            defer { store.endReading() }
            return try work(store)
        }
    }
    private init(reading connection: OpaquePointer, directory: URL) {
        self.directory = directory
        db = connection
        upkeep = nil
        isReadOnly = true
    }
    private func endReading() { lock.lock(); readingEnded = true; lock.unlock() }
    func requireWritable() throws {
        if isReadOnly { throw MinniError.invalid("The store is open for reading only") }
    }

    public init(directory: URL = DataDirectory.url()) throws {
        self.directory = directory
        isReadOnly = false
        try MainThreadRule.check(directory)
        try DataDirectory.prepare(directory)
        let upkeep = StoreUpkeep(directory: directory, turn: try StoreTurns.shared.write(directory),
                                 lease: try StoreLease(directory: directory, exclusive: false))
        self.upkeep = upkeep
        let file = directory.appendingPathComponent("minni.sqlite")
        let exists = FileManager.default.fileExists(atPath: file.path)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (exists ? 0 : SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(file.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw MinniError.database("Cannot open SQLite store")
        }
        db = handle
        bundled_sqlite_keep_log(handle)
        // For opening the store. A write waits in `holdingWriteLock`.
        sqlite3_busy_timeout(db, 5_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // Temporary files would hold captured text in disk blocks that nobody erases.
        try exec("PRAGMA temp_store=MEMORY; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")
        try exec("""
        CREATE TABLE IF NOT EXISTS events(id TEXT PRIMARY KEY, ts_ms INTEGER NOT NULL, app TEXT NOT NULL, bundle_id TEXT NOT NULL, window_title TEXT NOT NULL, url TEXT, kind TEXT NOT NULL CHECK(kind IN ('ax','ocr','clipboard','browser','audio')), text TEXT NOT NULL, text_hash TEXT NOT NULL, source TEXT NOT NULL CHECK(source IN ('minni','pieces-import')), flags TEXT NOT NULL, created_ms INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS events_time ON events(ts_ms); CREATE INDEX IF NOT EXISTS events_source_time ON events(source,ts_ms); CREATE INDEX IF NOT EXISTS events_bundle_latest ON events(bundle_id,ts_ms DESC);
        CREATE INDEX IF NOT EXISTS events_ax_window ON events(bundle_id,window_title,source,kind);
        CREATE INDEX IF NOT EXISTS events_ax_latest ON events(bundle_id,source,kind);
        CREATE TABLE IF NOT EXISTS summaries(id TEXT PRIMARY KEY,t0_ms INTEGER NOT NULL,t1_ms INTEGER NOT NULL,name TEXT NOT NULL,text TEXT NOT NULL,apps TEXT NOT NULL,event_ids TEXT NOT NULL,source TEXT NOT NULL,flags TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS summaries_time ON summaries(t0_ms,t1_ms);
        CREATE TABLE IF NOT EXISTS conversations(id TEXT PRIMARY KEY,name TEXT NOT NULL,type TEXT NOT NULL,created_ms INTEGER NOT NULL,updated_ms INTEGER NOT NULL,annotation_texts TEXT NOT NULL,source TEXT NOT NULL,flags TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS messages(id TEXT PRIMARY KEY,conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,role TEXT NOT NULL,created_ms INTEGER NOT NULL,text TEXT NOT NULL,sentiment TEXT,source TEXT NOT NULL,flags TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS pending_forget(work TEXT);
        CREATE TABLE IF NOT EXISTS cleanup(step TEXT NOT NULL,page INTEGER NOT NULL,unclear INTEGER NOT NULL,reason TEXT);
        CREATE TABLE IF NOT EXISTS access_log(id INTEGER PRIMARY KEY AUTOINCREMENT,ts_ms INTEGER NOT NULL,consumer_id TEXT NOT NULL,tool TEXT NOT NULL,start_ms INTEGER,end_ms INTEGER,result_count INTEGER NOT NULL,withheld_count INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS access_consumer_latest ON access_log(consumer_id,ts_ms DESC);
        CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(text,window_title,url,app,content='events',content_rowid='rowid');
        CREATE VIRTUAL TABLE IF NOT EXISTS summaries_fts USING fts5(name,text,content='summaries',content_rowid='rowid');
        CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(text,content='messages',content_rowid='rowid');
        CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN INSERT INTO events_fts(rowid,text,window_title,url,app) VALUES(new.rowid,new.text,new.window_title,new.url,new.app); END;
        CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN INSERT INTO events_fts(events_fts,rowid,text,window_title,url,app) VALUES('delete',old.rowid,old.text,old.window_title,old.url,old.app); END;
        CREATE TRIGGER IF NOT EXISTS summaries_ai AFTER INSERT ON summaries BEGIN INSERT INTO summaries_fts(rowid,name,text) VALUES(new.rowid,new.name,new.text); END;
        CREATE TRIGGER IF NOT EXISTS summaries_ad AFTER DELETE ON summaries BEGIN INSERT INTO summaries_fts(summaries_fts,rowid,name,text) VALUES('delete',old.rowid,old.name,old.text); END;
        CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN INSERT INTO messages_fts(rowid,text) VALUES(new.rowid,new.text); END;
        CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN INSERT INTO messages_fts(messages_fts,rowid,text) VALUES('delete',old.rowid,old.text); END;
        """)
        // The observation sidecar is an event-owned schema migration. Keep
        // the table and persistent delete trigger in one transaction so an
        // old store cannot be left with only half of the lifecycle contract.
        try exec("BEGIN IMMEDIATE")
        do {
            try exec("""
            CREATE TABLE IF NOT EXISTS event_observations(
                event_id TEXT PRIMARY KEY REFERENCES events(id) ON DELETE CASCADE,
                schema_version INTEGER NOT NULL,
                payload_json TEXT NOT NULL
            );
            CREATE TRIGGER IF NOT EXISTS event_observations_ad
            AFTER DELETE ON events
            BEGIN
                DELETE FROM event_observations WHERE event_id=old.id;
            END;
            CREATE TABLE IF NOT EXISTS forgotten_ranges(
                start_ms INTEGER NOT NULL,
                end_ms INTEGER NOT NULL,
                CHECK(start_ms <= end_ms),
                UNIQUE(start_ms, end_ms)
            );
            CREATE TABLE IF NOT EXISTS forgotten_event_hashes(
                id_hash TEXT PRIMARY KEY
            );
            """)
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
        for suffix in ["-wal", "-shm"] {
            let path = file.path + suffix
            if FileManager.default.fileExists(atPath: path) { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        }
        upkeep.start()
    }
    deinit {
        upkeep?.stop()
        if !isReadOnly { lock.lock(); sqlite3_close(db); lock.unlock() }
    }
    public func importBatch(_ work: () throws -> Void) throws {
        try holdingWriteLock {
            try Self.requireCompleteForget(db)
            try work()
        }
    }
    /// Runs `work` in a transaction that has the write lock before `work` starts, so that what `work`
    /// checks still holds when it writes. `work` may commit early.
    ///
    /// Another process can hold that lock for seconds while it forgets a large app. This waits up to
    /// `writePatience`, and lets go of the store between tries so that reads on other threads go on meanwhile.
    /// Tests shorten it.
    var writePatience: TimeInterval = 10 { didSet { upkeep?.patience = writePatience } }
    private func holdingWriteLock<T>(_ work: () throws -> T) throws -> T {
        try requireWritable()
        try MainThreadRule.check(directory)
        try retryingWhileBusy { try exec("BEGIN IMMEDIATE") }
        defer { lock.unlock() }
        do {
            let result = try work()
            if sqlite3_get_autocommit(db) == 0 { try exec("COMMIT") }
            return result
        } catch {
            if sqlite3_get_autocommit(db) == 0 { try? exec("ROLLBACK") }
            throw error
        }
    }
    /// Returns with `lock` held once `attempt` succeeds; throws without it.
    private func retryingWhileBusy(_ attempt: () throws -> Void) throws {
        let deadline = Date().addingTimeInterval(writePatience)
        while true {
            lock.lock()
            sqlite3_busy_timeout(db, 0)
            defer { sqlite3_busy_timeout(db, 5_000) }
            do { try attempt(); return }
            catch {
                let code = sqlite3_errcode(db)
                lock.unlock()
                guard code == SQLITE_BUSY, Date() < deadline else { throw error }
            }
            usleep(10_000)
        }
    }
    static func noticeSize(in directory: URL) -> off_t? {
        MainThreadRule.expect()
        var info = stat()
        guard lstat(directory.appendingPathComponent("capture-forget").path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info.st_size
    }

    /// Rows are being deleted, or the request for it cannot be read. The store must not be read.
    public static func finishingForget(in directory: URL) -> Bool {
        let size = noticeSize(in: directory)
        return size == 0 || size == 3
    }

    /// The rows of a Forget are gone and the store can be read, but their text is not yet cleared from the disk.
    public static func clearingForget(in directory: URL) -> Bool { noticeSize(in: directory) == 2 }

    public static func unreadableForget(in directory: URL) -> Bool { noticeSize(in: directory) == 3 }

    public static func forgetDidNotStart(in directory: URL) -> Bool { noticeSize(in: directory) == 4 }

    private func exec(_ sql: String) throws {
        try requireWritable()
        lock.lock(); defer { lock.unlock() }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let detail = error.map { String(cString: $0) } ?? "SQLite error"; sqlite3_free(error)
            throw MinniError.database(detail)
        }
    }
    private func readingSnapshot<T>(checkingForget: Bool = true, _ work: () throws -> T) throws -> T {
        try MainThreadRule.check(directory)
        lock.lock(); defer { lock.unlock() }
        guard !readingEnded else { throw MinniError.invalid("The store was used after reading ended") }
        // Pin the marker check and the read to the same commit. Read-only connections
        // already do this at open. Capture inserts inside a write transaction can continue.
        let pin = checkingForget && !isReadOnly && sqlite3_get_autocommit(db) != 0
        if pin { try exec("BEGIN") }
        defer { if pin { try? exec("ROLLBACK") } }
        if pin { try Self.requireCompleteForget(db) }
        return try work()
    }
    @discardableResult private func query<T>(_ sql: String, _ values: [Any?] = [], checkingForget: Bool = true, _ read: (OpaquePointer) throws -> T?) throws -> [T] {
        try readingSnapshot(checkingForget: checkingForget) {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw MinniError.database(String(cString: sqlite3_errmsg(db))) }
            defer { sqlite3_finalize(statement) }
            for (index, value) in values.enumerated() {
                let slot = Int32(index + 1)
                if let value = value as? String { sqlite3_bind_text(statement, slot, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                else if let value = value as? Int64 { sqlite3_bind_int64(statement, slot, value) }
                else if let value = value as? Int { sqlite3_bind_int64(statement, slot, Int64(value)) }
                else { sqlite3_bind_null(statement, slot) }
            }
            var rows: [T] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return rows }
                guard code == SQLITE_ROW else { throw MinniError.database(String(cString: sqlite3_errmsg(db))) }
                if let row = try read(statement) { rows.append(row) }
            }
        }
    }
    private func run(_ sql: String, _ values: [Any?] = []) throws {
        try requireWritable()
        lock.lock()
        // The lock is this thread's, so an open transaction is too.
        let inTransaction = sqlite3_get_autocommit(db) == 0
        if inTransaction { defer { lock.unlock() }; let _: [Int] = try query(sql, values) { _ in nil }; return }
        lock.unlock()
        try holdingWriteLock { let _: [Int] = try query(sql, values) { _ in nil } }
    }
    private func string(_ s: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
    private func json(_ strings: [String]) -> String { let data = (try? JSONEncoder().encode(strings)) ?? Data("[]".utf8); return String(decoding: data, as: UTF8.self) }
    private func strings(_ raw: String?) -> [String] { guard let raw else { return [] }; return (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? [] }
    @discardableResult public func insertCapturedEvent(_ input: EventInput, content: CapturedContent,
                                                       state: CaptureState = CaptureState(),
                                                       ocrObservation: OCRObservationAcquisition? = nil) throws -> Bool {
        try insertCapturedEventResult(input, content: content, state: state,
                                      ocrObservation: ocrObservation).didInsert
    }
    /// Stores gated content if it is still allowed when the store is ready to take it.
    ///
    /// Another process or thread may be writing, so this can wait. Both decisions are made after that
    /// wait, with the write lock held: `settings` is read again and the gate is asked again, and then
    /// `whileRunning` is called with the insert and its commit. It runs them only if capture has not
    /// been paused, locked or stopped, and returns nil otherwise. It can hold whatever makes that
    /// certain, such as the lock that Pause takes, because no waiting is left to do.
    @discardableResult public func insertCapturedEventResult(_ input: EventInput, content: CapturedContent,
                                                             state: CaptureState = CaptureState(),
                                                             ocrObservation: OCRObservationAcquisition? = nil,
                                                             settings: (() throws -> MinniConfig)? = nil,
                                                             whileRunning: (_ insert: () throws -> CaptureInsertResult) throws -> CaptureInsertResult? = { try $0() }) throws -> CaptureInsertResult {
        try requireWritable()
        let permit = content.permit
        guard input.source == "minni", input.text == content.text else { throw MinniError.invalid("Capture content or source differs from gated read") }
        guard !input.flags.contains(where: { $0 == "keyframe" || $0 == "delta" }) else { throw MinniError.invalid("Capture frame tag is store-owned") }
        guard input.app == permit.app.name, input.bundleID == permit.app.bundleID,
              input.windowTitle == permit.window.title, input.url == permit.window.url else { throw MinniError.invalid("Capture metadata differs from permit") }
        if ocrObservation != nil && input.kind != "ocr" {
            throw MinniError.invalid("OCR observation requires an OCR event")
        }
        let storedObservation = try ocrObservation.map {
            try StoredOCRObservationV1(acquisition: $0, maskedText: content.text)
        }
        return try holdingWriteLock {
            let config = try settings?() ?? DataDirectory.loadConfig(at: directory)
            guard case .allowed = CaptureGate(config: config).authorize(app:permit.app,window:permit.window,state:state) else {
                throw MinniError.invalid("Capture permit no longer allowed")
            }
            return try whileRunning {
                let result = input.kind == "ax" || input.kind == "ocr"
                    ? try insertFrame(input, content: content, ocrObservation: ocrObservation, storedObservation: storedObservation)
                    : try insertEvent(input) ? .inserted : .dedupe
                try exec("COMMIT")
                return result
            } ?? .stopped
        }
    }
    /// Decides between a key frame, a delta and a near-duplicate.
    private func insertFrame(_ input: EventInput, content: CapturedContent, ocrObservation: OCRObservationAcquisition?,
                             storedObservation: StoredOCRObservationV1?) throws -> CaptureInsertResult {
        let fullText = ocrObservation.map { TextMask.credentials($0.fullText) } ?? TextMask.credentials(content.text)
        let v1 = ocrObservation != nil
        let lines: [(raw: String, key: String)] = v1
            ? Self.comparisonLines(fullText)
            : Self.normalizedLines(fullText).map { (raw: $0, key: $0) }
        guard !lines.isEmpty else { return .nearDuplicate }
        let title = TextMask.credentials(input.windowTitle)
        let latest: [String] = try query("SELECT window_title FROM events WHERE source='minni' AND kind=? AND bundle_id=? ORDER BY rowid DESC LIMIT 1", [input.kind,input.bundleID]) { self.string($0, 0) }
        let changedTitle = latest.first.map { $0 != title } ?? false
        let lineage: OCRLineage?
        if v1 && !changedTitle {
            lineage = try loadOCRLineage(bundleID: input.bundleID, title: title, kind: input.kind)
        } else {
            lineage = nil
        }
        let keyframe: [(Int64, Int64, String)]
        if v1 {
            keyframe = []
        } else {
            keyframe = try query("SELECT rowid,ts_ms,text FROM events WHERE bundle_id=? AND window_title=? AND source='minni' AND kind=? AND NOT EXISTS (SELECT 1 FROM json_each(events.flags) WHERE value='delta') ORDER BY rowid DESC LIMIT 1", [input.bundleID,title,input.kind]) { s in
                (sqlite3_column_int64(s,0),sqlite3_column_int64(s,1),self.string(s,2) ?? "")
            }
        }
        let hasPriorV1 = lineage != nil
        if v1, !changedTitle, let latestV1Hash = lineage?.latestHash, let storedObservation,
           latestV1Hash == storedObservation.fullFormattedTextSHA256 {
            return .nearDuplicate
        }
        var knownSet = lineage?.knownLines ?? Set<String>()
        func remember(_ text: String) {
            let values = v1 ? Self.comparisonLines(text).map(\.key) : Self.normalizedLines(text)
            for line in values { knownSet.insert(line) }
        }
        if !v1, !changedTitle, let frame = keyframe.first { remember(frame.2) }
        let keyframeTime = v1 ? lineage?.keyframeTime : keyframe.first?.1
        var deltaChars = v1 ? (lineage?.deltaChars ?? 0) : 0
        if !v1, !changedTitle, let frame = keyframe.first {
            let deltas: [String] = try query("SELECT text FROM events WHERE bundle_id=? AND window_title=? AND source='minni' AND kind=? AND rowid>? AND EXISTS (SELECT 1 FROM json_each(events.flags) WHERE value='delta') ORDER BY rowid", [input.bundleID,title,input.kind,frame.0]) { self.string($0,0) }
            for delta in deltas { deltaChars += delta.count; remember(delta) }
        }
        let newLines = lines.filter { !knownSet.contains($0.key) }
        let deltaText = newLines.map(\.raw).joined(separator: "\n")
        let ageExceeded = keyframeTime.map { anchorTime in
            let (age, overflow) = input.ts.subtractingReportingOverflow(anchorTime)
            return overflow || age >= 600_000
        } ?? false
        let (chainChars, chainOverflow) = deltaChars.addingReportingOverflow(deltaText.count)
        let formattingOnlyChange = v1 && hasPriorV1 && newLines.isEmpty
        let due = (v1 && !hasPriorV1) || formattingOnlyChange || keyframeTime == nil || changedTitle ||
            ageExceeded || chainOverflow || chainChars >= fullText.count
        var stored = input
        if due {
            stored.text = fullText
            stored.flags.append("keyframe")
            return try insertEvent(stored, observation: storedObservation) ? .insertedKeyframe(chars: stored.text.count) : .dedupe
        }
        guard !newLines.isEmpty else { return .nearDuplicate }
        stored.text = deltaText
        let deltaKeys = Set(Self.comparisonLines(stored.text).map(\.key))
        let allowedKeys = Set(lines.map(\.key))
        guard deltaKeys.isSubset(of: allowedKeys) else { throw MinniError.invalid("Delta differs from gated lines") }
        stored.flags.append("delta")
        return try insertEvent(stored, observation: storedObservation) ? .insertedDelta(chars: stored.text.count) : .dedupe
    }
    private static func normalizedLines(_ text: String) -> [String] {
        AXTextNormalization.lineBoundaries(text).components(separatedBy: "\n").map { line in
            line.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }.filter { !$0.isEmpty }
    }
    private static func comparisonLines(_ text: String) -> [(raw: String, key: String)] {
        text.components(separatedBy: "\n").compactMap { raw in
            let key = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return key.isEmpty ? nil : (raw: raw, key: key)
        }
    }
    private struct OCRLineage {
        let latestHash: String
        let keyframeTime: Int64
        let knownLines: Set<String>
        let deltaChars: Int
    }
    private struct OCRLineageRow {
        let rowID: Int64
        let eventID: String
        let timestamp: Int64
        let text: String
        let flags: [String]
        let schemaVersion: Int?
        let payload: Data?
    }
    private func loadOCRLineage(bundleID: String, title: String, kind: String) throws -> OCRLineage? {
        let candidateRows: [Int64] = try query("""
            SELECT e.rowid
            FROM events e
            WHERE e.bundle_id=? AND e.window_title=? AND e.source='minni' AND e.kind=?
              AND instr(e.flags, '"keyframe"') > 0
              AND instr(e.flags, '"delta"') = 0
            ORDER BY e.rowid DESC
            LIMIT 1
            """, [bundleID,title,kind]) { statement in
                sqlite3_column_int64(statement, 0)
            }
        guard let candidateRowID = candidateRows.first else { return nil }

        let rows: [OCRLineageRow] = try query("""
            SELECT e.rowid,e.id,e.ts_ms,e.text,e.flags,o.schema_version,o.payload_json
            FROM events e
            LEFT JOIN event_observations o ON o.event_id=e.id
            WHERE e.bundle_id=? AND e.window_title=? AND e.source='minni' AND e.kind=?
              AND e.rowid>=?
            ORDER BY e.rowid
            """, [bundleID,title,kind,candidateRowID]) { statement in
                let schemaVersion: Int? = sqlite3_column_type(statement, 5) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(statement, 5))
                return OCRLineageRow(
                    rowID: sqlite3_column_int64(statement, 0),
                    eventID: self.string(statement, 1) ?? "",
                    timestamp: sqlite3_column_int64(statement, 2),
                    text: self.string(statement, 3) ?? "",
                    flags: self.strings(self.string(statement, 4)),
                    schemaVersion: schemaVersion,
                    payload: self.data(statement, 6))
            }
        guard let firstRow = rows.first, firstRow.rowID == candidateRowID else { return nil }

        var knownLines = Set<String>()
        var deltaChars = 0
        var keyframeTime: Int64?
        var latestHash: String?
        for (index, row) in rows.enumerated() {
            guard row.schemaVersion == StoredOCRObservationV1.currentSchemaVersion,
                  let payload = row.payload,
                  let observation = StoredOCRObservationV1.decodeSupported(payload) else {
                return nil
            }
            if index == 0 {
                guard row.flags.contains("keyframe"), !row.flags.contains("delta") else { return nil }
                keyframeTime = row.timestamp
                for line in Self.comparisonLines(row.text) { knownLines.insert(line.key) }
            } else {
                guard row.flags.contains("delta"), !row.flags.contains("keyframe") else { return nil }
                let (updatedDeltaChars, overflow) = deltaChars.addingReportingOverflow(row.text.count)
                guard !overflow else { return nil }
                deltaChars = updatedDeltaChars
                for line in Self.comparisonLines(row.text) { knownLines.insert(line.key) }
            }
            latestHash = observation.fullFormattedTextSHA256
        }
        guard let keyframeTime, let latestHash else { return nil }
        return OCRLineage(latestHash: latestHash, keyframeTime: keyframeTime,
                          knownLines: knownLines, deltaChars: deltaChars)
    }
    private func data(_ statement: OpaquePointer, _ index: Int32) -> Data? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, index)))
    }
    static func eventIDHash(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func inWriteTransaction<T>(_ work: () throws -> T) throws -> T {
        try requireWritable()
        lock.lock()
        let inTransaction = sqlite3_get_autocommit(db) == 0
        if inTransaction {
            defer { lock.unlock() }
            return try work()
        }
        lock.unlock()
        return try holdingWriteLock { try work() }
    }
    func isForgottenRange(start: Int64, end: Int64) throws -> Bool {
        let low = min(start, end), high = max(start, end)
        return try readingSnapshot {
            let hasTable = try query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='forgotten_ranges'") { _ in 1 }.isEmpty == false
            guard hasTable else { return false }
            return (try query("SELECT EXISTS(SELECT 1 FROM forgotten_ranges WHERE start_ms<=? AND end_ms>=?)", [high, low]) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0) != 0
        }
    }
    func hasForgottenEventReference(_ eventIDs: [String]) throws -> Bool {
        let hashes = Array(Set(eventIDs.filter { !$0.isEmpty }.map(Self.eventIDHash)))
        guard !hashes.isEmpty else { return false }
        return try readingSnapshot {
            let hasTable = try query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='forgotten_event_hashes'") { _ in 1 }.isEmpty == false
            guard hasTable else { return false }
            for chunkStart in stride(from: 0, to: hashes.count, by: 200) {
                let chunk = Array(hashes[chunkStart..<min(chunkStart + 200, hashes.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let hit = (try query("SELECT EXISTS(SELECT 1 FROM forgotten_event_hashes WHERE id_hash IN (\(placeholders)))", chunk) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0) != 0
                if hit { return true }
            }
            return false
        }
    }
    @discardableResult func insertImportedEvent(_ input: EventInput) throws -> Bool {
        try requireWritable()
        guard input.source == "pieces-import" else { throw MinniError.invalid("Import source required") }
        return try inWriteTransaction {
            if try isForgottenRange(start: input.ts, end: input.ts) { return false }
            return try insertEvent(input)
        }
    }
    private func insertEvent(_ input: EventInput, observation: StoredOCRObservationV1? = nil) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard ["ax","ocr","clipboard","browser","audio"].contains(input.kind), ["minni","pieces-import"].contains(input.source) else { throw MinniError.invalid("Invalid event kind or source") }
        let masked = TextMask.credentials(input.text)
        let hash = SHA256.hash(data: Data(masked.utf8)).map { String(format: "%02x", $0) }.joined()
        if input.source == "minni", observation == nil {
            let framed = input.kind == "ax" || input.kind == "ocr"
            let sql = "SELECT window_title,text_hash FROM events WHERE bundle_id=?" +
                (framed ? " AND kind=?" : "") + " ORDER BY ts_ms DESC,rowid DESC LIMIT 1"
            let values: [Any?] = framed ? [input.bundleID,input.kind] : [input.bundleID]
            let latest: [(String,String)] = try query(sql, values) { s in (self.string(s,0) ?? "",self.string(s,1) ?? "") }
            if let latest = latest.first, latest.0 == TextMask.credentials(input.windowTitle) && latest.1 == hash { return false }
        }
        let values: [Any?] = [input.id,input.ts,TextMask.credentials(input.app),input.bundleID,TextMask.credentials(input.windowTitle),input.url.map(TextMask.credentials),input.kind,masked,hash,input.source,json(input.flags),Clock.milliseconds()]
        if let observation {
            let payload = try String(decoding: observation.encodedPayload(), as: UTF8.self)
            // In the caller's transaction, so the event and its sidecar are stored together or not at all.
            try run("INSERT OR IGNORE INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", values)
            guard sqlite3_changes(db) > 0 else { return false }
            try run("INSERT INTO event_observations(event_id,schema_version,payload_json) VALUES(?,?,?)",
                    [input.id, observation.schemaVersion, payload])
            guard sqlite3_changes(db) == 1 else { throw MinniError.database("OCR observation sidecar was not inserted") }
            return true
        }
        try run("INSERT OR IGNORE INTO events VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", values)
        return sqlite3_changes(db) > 0
    }
    public func insertSummary(id: String, start: Int64, end: Int64, name: String, text: String, apps: [String], eventIDs: [String], source: String = "pieces-import", flags: [String] = []) throws {
        try inWriteTransaction {
            if source == "pieces-import", try isForgottenRange(start: start, end: end) { return }
            if try hasForgottenEventReference(eventIDs) { return }
            try run("INSERT OR IGNORE INTO summaries VALUES(?,?,?,?,?,?,?,?,?)", [id,start,end,TextMask.credentials(name),TextMask.credentials(text),json(apps.map(TextMask.credentials)),json(eventIDs),source,json(flags)])
        }
    }
    public func insertConversation(id: String, name: String, type: String, created: Int64, updated: Int64, annotations: [String], flags: [String] = []) throws {
        try inWriteTransaction {
            try run("INSERT OR IGNORE INTO conversations VALUES(?,?,?,?,?,?,?,?)", [id,TextMask.credentials(name),type,created,updated,json(annotations.map(TextMask.credentials)),"pieces-import",json(flags)])
        }
    }
    public func insertMessage(id: String, conversationID: String, role: String, created: Int64, text: String, sentiment: String?, flags: [String] = []) throws {
        try inWriteTransaction {
            if try isForgottenRange(start: created, end: created) { return }
            try run("INSERT OR IGNORE INTO messages VALUES(?,?,?,?,?,?,?,?)", [id,conversationID,role,created,TextMask.credentials(text),sentiment,"pieces-import",json(flags)])
        }
    }
    public func eventIDs() throws -> Set<String> { Set(try query("SELECT id FROM events") { self.string($0, 0) }) }
    public func count(_ table: String) throws -> Int {
        guard ["events","summaries","conversations","messages","access_log","event_observations"].contains(table) else { throw MinniError.invalid("Invalid table") }
        return try query("SELECT count(*) FROM \(table)") { Int(sqlite3_column_int64($0,0)) }.first ?? 0
    }
    /// Storage-only inspection used by source tests and snapshot verification.
    /// This is intentionally separate from RecallItem and is not an MCP wire
    /// projection.
    func storedOCRObservation(eventID: String) throws -> StoredOCRObservationV1? {
        let rows: [(Int, Data?)] = try query("SELECT schema_version,payload_json FROM event_observations WHERE event_id=?", [eventID]) { statement in
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            return (Int(sqlite3_column_int64(statement, 0)), self.data(statement, 1))
        }
        guard let row = rows.first, row.0 == StoredOCRObservationV1.currentSchemaVersion,
              let data = row.1 else { return nil }
        return StoredOCRObservationV1.decodeSupported(data)
    }
    /// Hydrate only the explicit consumer-safe metadata projection. The raw
    /// sidecar remains storage-only and is never used as a wire dictionary.
    func recallOCRObservation(eventID: String) throws -> OCRObservationRecallMetadata? {
        try storedOCRObservation(eventID: eventID)?.recallMetadata
    }
    func storedOCRObservationPayload(eventID: String) throws -> String? {
        try query("SELECT payload_json FROM event_observations WHERE event_id=?", [eventID]) { self.string($0,0) }.first
    }
    public func capturedCount(start: Int64, end: Int64) throws -> Int {
        try query("SELECT count(*) FROM events WHERE source='minni' AND ts_ms BETWEEN ? AND ?", [start,end]) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
    }
    /// Bundle IDs Minni itself captured, with each one's latest app name (Pieces imports excluded).
    public func capturedApps() throws -> [(bundleID: String, name: String)] {
        try query("SELECT bundle_id, app, MAX(ts_ms) FROM events WHERE source='minni' AND bundle_id<>'' GROUP BY lower(bundle_id)") { s in
            (bundleID: self.string(s,0) ?? "", name: self.string(s,1) ?? "")
        }
    }
    /// Latest Minni capture time per lowercased bundle ID, for the Apps window.
    public func lastCapturedByApp() throws -> [String: Int64] {
        let rows: [(String, Int64)] = try query("SELECT lower(bundle_id), MAX(ts_ms) FROM events WHERE source='minni' AND bundle_id<>'' GROUP BY lower(bundle_id)") { s in
            (self.string(s,0) ?? "", sqlite3_column_int64(s,1))
        }
        return Dictionary(rows, uniquingKeysWith: max)
    }
    public func recentCaptureChoices(limit: Int = 500) throws -> (apps: [String], domains: [String]) {
        let rows: [(String,String?)] = try query("SELECT app,url FROM events WHERE source='minni' ORDER BY ts_ms DESC,rowid DESC LIMIT ?", [max(1,min(limit,1_000))]) { s in
            (self.string(s,0) ?? "",self.string(s,1))
        }
        return (Array(Set(rows.map(\.0).filter { !$0.isEmpty })).sorted(),
                Array(Set(rows.compactMap { $0.1.flatMap(CaptureGate.host) })).sorted())
    }
    /// Deletes what is older than 30 days, and reads of it older than 90. Snapshots keep it until they are replaced.
    public func retentionPurge(now: Int64 = Clock.milliseconds()) throws {
        try requireWritable()
        try MainThreadRule.check(directory)
        try Self.sayingWhy { try upkeep!.expire(now: now) }
    }
    public func purge(now: Int64 = Clock.milliseconds()) throws {
        try retractingMutation(.purge(now: now), preSnapshot: true)
    }
    public func forgetLast(minutes: Int, now: Int64 = Clock.milliseconds()) throws {
        guard minutes > 0, let delta = Int64(exactly: minutes), delta <= Int64.max / 60_000 else { throw MinniError.invalid("minutes out of range") }
        let interval = delta * 60_000
        guard now >= Int64.min + interval else { throw MinniError.invalid("minutes out of range") }
        try forgetRange(start: now - interval, end: now, allSources: false)
    }
    /// Runs `work`, which forgets something or finishes a Forget. `whenRemoved` gets the number of events as soon as the items are
    /// deleted and reads can go on, which is well before the Forget returns.
    public func tellingWhenRemoved<T>(_ whenRemoved: @escaping (Int) -> Void, _ work: () throws -> T) rethrows -> T {
        upkeep?.whenRemoved = whenRemoved
        defer { upkeep?.whenRemoved = nil }
        return try work()
    }
    /// The Forget functions return when nothing the store keeps holds the items any more: not the store, its log, its
    /// snapshots nor the copies of a restore. They throw if that could not be finished; a writer then finishes it in the background.
    @discardableResult public func forgetRange(start: Int64, end: Int64, allSources: Bool = true) throws -> Int {
        guard start <= end else { throw MinniError.invalid("start after end") }
        return try retractingMutation(.range(start: start, end: end, allSources: allSources))
    }
    @discardableResult public func forgetApp(_ value: String, allSources: Bool = false, start: Int64? = nil, end: Int64? = nil) throws -> Int {
        if let start, let end, start > end { throw MinniError.invalid("start after end") }
        return try retractingMutation(.app(value: value, start: start, end: end, allSources: allSources))
    }
    static func isOn(_ domain: String, url: String?) -> Bool {
        guard let host = url.flatMap(CaptureGate.host) else { return false }
        return host == domain.lowercased() || host.hasSuffix("." + domain.lowercased())
    }
    /// How many captured events `forgetApp` would remove. Reads no text.
    public func capturedCount(app value: String, start: Int64, end: Int64) throws -> Int {
        try query("SELECT count(*) FROM events WHERE source='minni' AND ts_ms BETWEEN ? AND ? AND (lower(bundle_id)=lower(?) OR lower(app)=lower(?))", [start,end,value,value]) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
    }
    /// How many captured events `forgetDomain` would remove. Reads no text.
    public func capturedCount(site domain: String, start: Int64, end: Int64) throws -> Int {
        try query("SELECT url,count(*) FROM events WHERE source='minni' AND ts_ms BETWEEN ? AND ? AND url IS NOT NULL GROUP BY url", [start,end]) { s in
            Self.isOn(domain, url: self.string(s,0)) ? Int(sqlite3_column_int64(s,1)) : 0
        }.reduce(0, +)
    }
    /// Every site with captured events and the time of its latest one, latest first. Reads no text.
    public func capturedSites() throws -> [(host: String, lastCaptured: Int64)] {
        var latest: [String: Int64] = [:]
        try query("SELECT url,max(ts_ms) FROM events WHERE source='minni' AND url IS NOT NULL GROUP BY url") { s -> Int? in
            if let host = self.string(s,0).flatMap(CaptureGate.host) { latest[host] = max(latest[host] ?? .min, sqlite3_column_int64(s,1)) }
            return nil
        }
        return latest.map { (host: $0.key, lastCaptured: $0.value) }.sorted { ($1.lastCaptured, $0.host) < ($0.lastCaptured, $1.host) }
    }
    @discardableResult public func forgetDomain(_ domain: String, allSources: Bool = false, start: Int64? = nil, end: Int64? = nil) throws -> Int {
        if let start, let end, start > end { throw MinniError.invalid("start after end") }
        return try retractingMutation(.domain(domain: domain, start: start, end: end, allSources: allSources))
    }
    public func clearAll(allSources: Bool) throws {
        try retractingMutation(.clear(allSources: allSources), preSnapshot: true)
    }
    public func timeline(start: Int64, end: Int64, includeRaw: Bool, apps: [String] = [], limit: Int = 100, cursor: (Int64,String)? = nil, includeWithheld: Bool = true) throws -> [RecallItem] {
        guard start <= end else { throw MinniError.invalid("start after end") }
        let cap = max(1,min(limit,500))
        var summarySQL = "SELECT id,t0_ms,t1_ms,name,text,apps,source,flags FROM summaries s WHERE s.t0_ms <= ? AND s.t1_ms >= ?"
        var summaryValues: [Any?] = [end,start]
        if !includeWithheld { summarySQL += " AND NOT \(withholdingPredicate(alias:"s"))" }
        if !apps.isEmpty { summarySQL += " AND EXISTS (SELECT 1 FROM json_each(s.apps) WHERE value IN (\(Array(repeating:"?",count:apps.count).joined(separator:","))))"; summaryValues += apps }
        if let cursor { summarySQL += " AND (s.t0_ms > ? OR (s.t0_ms = ? AND s.id > ?))"; summaryValues += [cursor.0,cursor.0,cursor.1] }
        summarySQL += " ORDER BY s.t0_ms,s.id LIMIT ?"; summaryValues.append(cap)
        var result: [RecallItem] = try query(summarySQL,summaryValues) { s in
            let appList = self.strings(self.string(s,5))
            let ts = sqlite3_column_int64(s,1)
            return RecallItem(id:self.string(s,0) ?? "",type:"summary",ts:Clock.iso(ts),end:Clock.iso(sqlite3_column_int64(s,2)),app:appList.first,bundleId:nil,window:nil,url:nil,name:self.string(s,3),text:self.string(s,4) ?? "",source:self.string(s,6) ?? "",flags:self.strings(self.string(s,7)))
        }
        if includeRaw {
            var eventSQL = "SELECT id,ts_ms,app,bundle_id,window_title,url,kind,text,source,flags,rowid FROM events e WHERE e.ts_ms BETWEEN ? AND ?"
            var eventValues: [Any?] = [start,end]
            if !includeWithheld { eventSQL += " AND NOT \(withholdingPredicate(alias:"e",event:true))" }
            if !apps.isEmpty { eventSQL += " AND e.app IN (\(Array(repeating:"?",count:apps.count).joined(separator:",")))"; eventValues += apps }
            if let cursor { eventSQL += " AND (e.ts_ms > ? OR (e.ts_ms = ? AND e.id > ?))"; eventValues += [cursor.0,cursor.0,cursor.1] }
            eventSQL += " ORDER BY e.ts_ms,e.id LIMIT ?"; eventValues.append(cap)
            let events: [RecallItem] = try query(eventSQL,eventValues) { s in
                try self.eventItem(s)
            }
            result += events
        }
        return Array(result.sorted { $0.ts == $1.ts ? $0.id < $1.id : $0.ts < $1.ts }.prefix(cap))
    }
    private func summary(id: String) throws -> RecallItem? {
        try query("SELECT id,t0_ms,t1_ms,name,text,apps,source,flags FROM summaries WHERE id=?", [id]) { s in
            let apps = self.strings(self.string(s,5))
            return RecallItem(id:self.string(s,0) ?? "",type:"summary",ts:Clock.iso(sqlite3_column_int64(s,1)),end:Clock.iso(sqlite3_column_int64(s,2)),app:apps.first,bundleId:nil,window:nil,url:nil,name:self.string(s,3),text:self.string(s,4) ?? "",source:self.string(s,6) ?? "",flags:self.strings(self.string(s,7)))
        }.first
    }
    public func event(id: String, includeWithheld: Bool = true) throws -> RecallItem? {
        let sql = "SELECT id,ts_ms,app,bundle_id,window_title,url,kind,text,source,flags,rowid FROM events e WHERE e.id=?" + (includeWithheld ? "" : " AND NOT \(withholdingPredicate(alias:"e",event:true))")
        return try query(sql, [id]) { s in
            try self.eventItem(s)
        }.first
    }
    private func deltaAnchorID(bundle: String, title: String, kind: String, beforeRowID: Int64, includeWithheld: Bool) throws -> String? {
        // Strictly inspect the immediate preceding non-delta keyframe so a withheld keyframe
        // produces nil for cloud callers rather than attaching an older unrelated visible keyframe.
        let sql = "SELECT e.id, CASE WHEN \(withholdingPredicate(alias:"e",event:true)) THEN 1 ELSE 0 END FROM events e WHERE e.bundle_id=? AND e.window_title=? AND e.source='minni' AND e.kind=? AND e.rowid<? AND NOT EXISTS (SELECT 1 FROM json_each(e.flags) WHERE value='delta') ORDER BY e.rowid DESC LIMIT 1"
        let row: (String, Bool)? = try query(sql, [bundle,title,kind,beforeRowID]) { s in
            (self.string(s,0) ?? "", sqlite3_column_int(s,1) != 0)
        }.first
        guard let row, !row.0.isEmpty else { return nil }
        return (includeWithheld || !row.1) ? row.0 : nil
    }
    private func eventItem(_ s: OpaquePointer, resolveAnchor: Bool = true) throws -> RecallItem {
        let bundle = string(s,3), title = string(s,4), kind = string(s,6)
        let flags = strings(string(s,9))
        var item = RecallItem(id:string(s,0) ?? "",type:"event",ts:Clock.iso(sqlite3_column_int64(s,1)),end:nil,
                              app:string(s,2),bundleId:bundle,window:title,url:string(s,5),name:nil,
                              text:string(s,7) ?? "",source:string(s,8) ?? "",flags:flags,kind:kind)
        if resolveAnchor, flags.contains("delta"), let bundle, let title, let kind {
            item.anchorId = try deltaAnchorID(bundle: bundle, title: title, kind: kind, beforeRowID: sqlite3_column_int64(s,10), includeWithheld: true)
        }
        return item
    }
    private func message(id: String) throws -> RecallItem? {
        try query("SELECT m.id,m.created_ms,m.text,m.source,m.flags,c.name,c.id FROM messages m JOIN conversations c ON c.id=m.conversation_id WHERE m.id=?", [id]) { s in
            var item = RecallItem(id:self.string(s,0) ?? "",type:"message",ts:Clock.iso(sqlite3_column_int64(s,1)),end:nil,app:nil,bundleId:nil,window:nil,url:nil,name:self.string(s,5),text:self.string(s,2) ?? "",source:self.string(s,3) ?? "",flags:self.strings(self.string(s,4)))
            item.conversationId = self.string(s,6); return item
        }.first
    }
    private struct EligibleSearchCandidate {
        let scoreMicro: Int64
        let tsMs: Int64
        let typeOrder: Int
        let deltaRowID: Int64?
        var item: RecallItem
    }
    /// Corpus-independent per-document relevance scorer computed strictly over already-eligible rows.
    /// No withheld or ineligible row can affect IDF, average document length, scores, or tie order.
    private struct SearchScorer {
        let orderedTerms: [String]
        let uniqueTerms: [String]
        let termSet: Set<String>

        init?(query: String) {
            let tokens = Self.tokens(query)
            guard !tokens.isEmpty else { return nil }
            orderedTerms = tokens
            uniqueTerms = Array(Set(tokens)).sorted()
            termSet = Set(uniqueTerms)
        }

        var ftsPhrase: String {
            orderedTerms.map { "\"\($0)\"" }.joined(separator: " AND ")
        }

        static func tokens(_ text: String) -> [String] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        }

        private static func containsContiguousPhrase(_ phrase: [String], in tokens: [String]) -> Bool {
            guard phrase.count > 1, tokens.count >= phrase.count else { return false }
            let lastStart = tokens.count - phrase.count
            for start in 0...lastStart {
                if tokens[start] != phrase[0] { continue }
                var matched = true
                for offset in 1..<phrase.count {
                    if tokens[start + offset] != phrase[offset] { matched = false; break }
                }
                if matched { return true }
            }
            return false
        }

        func score(body: String, title: String? = nil, auxiliary: [String] = []) -> Int64 {
            let bodyTokens = Self.tokens(body)
            let titleTokens = title.map(Self.tokens) ?? []
            var allCount = bodyTokens.count + titleTokens.count
            var termCounts: [String: Int] = [:]
            var titleCounts: [String: Int] = [:]
            for token in bodyTokens where termSet.contains(token) {
                termCounts[token, default: 0] += 1
            }
            for token in titleTokens where termSet.contains(token) {
                termCounts[token, default: 0] += 1
                titleCounts[token, default: 0] += 1
            }
            for extra in auxiliary {
                let tokens = Self.tokens(extra)
                allCount += tokens.count
                for token in tokens where termSet.contains(token) {
                    termCounts[token, default: 0] += 1
                }
            }
            let dl = Double(max(1, allCount))
            let k1 = 1.2
            let b = 0.75
            let refDL = 64.0
            let lengthNorm = k1 * (1.0 - b + b * (dl / refDL))
            var total = 0.0
            var matchedTitleTerms = 0
            for term in uniqueTerms {
                let tf = Double(termCounts[term] ?? 0)
                if tf > 0 {
                    total += (tf * (k1 + 1.0)) / (tf + lengthNorm)
                }
                if (titleCounts[term] ?? 0) > 0 {
                    matchedTitleTerms += 1
                }
            }
            if matchedTitleTerms > 0 {
                total += 0.5 * (Double(matchedTitleTerms) / Double(uniqueTerms.count))
            }
            if orderedTerms.count > 1 {
                let inTitle = Self.containsContiguousPhrase(orderedTerms, in: titleTokens)
                let inBody = inTitle ? false : Self.containsContiguousPhrase(orderedTerms, in: bodyTokens)
                if inTitle {
                    total += 1.25
                } else if inBody {
                    total += 1.0
                }
            }
            return Int64((total * 1_000_000.0).rounded())
        }
    }
    public func search(_ term: String, start: Int64? = nil, end: Int64? = nil, includeRaw: Bool, apps: [String] = [], limit: Int = 100, offset: Int = 0, includeWithheld: Bool = true) throws -> [RecallItem] {
        guard !term.isEmpty else { throw MinniError.invalid("Empty query") }
        guard let scorer = SearchScorer(query: term) else { throw MinniError.invalid("Query needs a word") }
        let phrase = scorer.ftsPhrase
        let cap = max(1,min(limit,500))
        guard offset >= 0, offset <= 100_000 else { throw MinniError.invalid("Search cursor out of range") }
        return try readingSnapshot {
            var hits: [EligibleSearchCandidate] = []
            var sql = "SELECT s.id,s.t0_ms,s.t1_ms,s.name,s.text,s.apps,s.source,s.flags FROM summaries_fts JOIN summaries s ON s.rowid=summaries_fts.rowid WHERE summaries_fts MATCH ?"
            var values: [Any?] = [phrase]
            if !includeWithheld { sql += " AND NOT \(withholdingPredicate(alias:"s"))" }
            if let start { sql += " AND s.t1_ms >= ?"; values.append(start) }
            if let end { sql += " AND s.t0_ms <= ?"; values.append(end) }
            if !apps.isEmpty { sql += " AND EXISTS (SELECT 1 FROM json_each(s.apps) WHERE value IN (\(Array(repeating:"?",count:apps.count).joined(separator:","))))"; values += apps }
            let summaries: [EligibleSearchCandidate] = try query(sql, values) { s in
                let appList = self.strings(self.string(s,5))
                let t0 = sqlite3_column_int64(s,1)
                let name = self.string(s,3) ?? ""
                let text = self.string(s,4) ?? ""
                let item = RecallItem(id:self.string(s,0) ?? "",type:"summary",ts:Clock.iso(t0),end:Clock.iso(sqlite3_column_int64(s,2)),app:appList.first,bundleId:nil,window:nil,url:nil,name:name,text:text,source:self.string(s,6) ?? "",flags:self.strings(self.string(s,7)))
                let score = scorer.score(body: text, title: name)
                return EligibleSearchCandidate(scoreMicro: score, tsMs: t0, typeOrder: 0, deltaRowID: nil, item: item)
            }
            hits += summaries
            if includeRaw {
                sql = "SELECT e.id,e.ts_ms,e.app,e.bundle_id,e.window_title,e.url,e.kind,e.text,e.source,e.flags,e.rowid FROM events_fts JOIN events e ON e.rowid=events_fts.rowid WHERE events_fts MATCH ?"
                values = [phrase]
                if !includeWithheld { sql += " AND NOT \(withholdingPredicate(alias:"e",event:true))" }
                if let start { sql += " AND e.ts_ms >= ?"; values.append(start) }
                if let end { sql += " AND e.ts_ms <= ?"; values.append(end) }
                if !apps.isEmpty { sql += " AND e.app IN (\(Array(repeating:"?",count:apps.count).joined(separator:",")))"; values += apps }
                let events: [EligibleSearchCandidate] = try query(sql, values) { s in
                    let tsMs = sqlite3_column_int64(s,1)
                    let rowID = sqlite3_column_int64(s,10)
                    let item = try self.eventItem(s, resolveAnchor: false)
                    let aux = [item.app, item.url].compactMap { $0 }
                    let score = scorer.score(body: item.text, title: item.window, auxiliary: aux)
                    let deltaRowID: Int64? = item.flags.contains("delta") ? rowID : nil
                    return EligibleSearchCandidate(scoreMicro: score, tsMs: tsMs, typeOrder: 1, deltaRowID: deltaRowID, item: item)
                }
                hits += events
                if apps.isEmpty {
                    sql = "SELECT m.id,m.created_ms,m.text,m.source,m.flags,c.name,c.id FROM messages_fts JOIN messages m ON m.rowid=messages_fts.rowid JOIN conversations c ON c.id=m.conversation_id WHERE messages_fts MATCH ?"
                    values = [phrase]
                    if !includeWithheld { sql += " AND NOT \(withholdingPredicate(alias:"m")) AND NOT \(withholdingPredicate(alias:"c"))" }
                    if let start { sql += " AND m.created_ms >= ?"; values.append(start) }
                    if let end { sql += " AND m.created_ms <= ?"; values.append(end) }
                    let messages: [EligibleSearchCandidate] = try query(sql, values) { s in
                        let createdMs = sqlite3_column_int64(s,1)
                        let text = self.string(s,2) ?? ""
                        var item = RecallItem(id:self.string(s,0) ?? "",type:"message",ts:Clock.iso(createdMs),end:nil,app:nil,bundleId:nil,window:nil,url:nil,name:self.string(s,5),text:text,source:self.string(s,3) ?? "",flags:self.strings(self.string(s,4)))
                        item.conversationId = self.string(s,6)
                        let score = scorer.score(body: text)
                        return EligibleSearchCandidate(scoreMicro: score, tsMs: createdMs, typeOrder: 2, deltaRowID: nil, item: item)
                    }
                    hits += messages
                }
            }
            hits.sort { lhs, rhs in
                if lhs.scoreMicro != rhs.scoreMicro { return lhs.scoreMicro > rhs.scoreMicro }
                if lhs.tsMs != rhs.tsMs { return lhs.tsMs > rhs.tsMs }
                if lhs.item.id != rhs.item.id { return lhs.item.id < rhs.item.id }
                return lhs.typeOrder < rhs.typeOrder
            }
            var page = Array(hits.dropFirst(offset).prefix(cap))
            for idx in page.indices {
                if let rowID = page[idx].deltaRowID,
                   let bundle = page[idx].item.bundleId,
                   let title = page[idx].item.window,
                   let kind = page[idx].item.kind {
                    page[idx].item.anchorId = try deltaAnchorID(
                        bundle: bundle, title: title, kind: kind, beforeRowID: rowID, includeWithheld: includeWithheld
                    )
                }
            }
            return page.map(\.item)
        }
    }
    public func item(id: String) throws -> RecallItem? {
        let matches = try [event(id:id),summary(id:id),message(id:id)].compactMap { $0 }
        guard matches.count <= 1 else { throw MinniError.invalid("Ambiguous id; use typed lookup") }
        return matches.first
    }
    public func conversation(id: String, limit: Int = 500, cursor: (Int64,String)? = nil, includeWithheld: Bool = true) throws -> [RecallItem] {
        var sql = "SELECT m.id,m.created_ms,m.text,m.source,m.flags,c.name,c.id FROM messages m JOIN conversations c ON c.id=m.conversation_id WHERE c.id=?" + (includeWithheld ? "" : " AND NOT \(withholdingPredicate(alias:"m")) AND NOT \(withholdingPredicate(alias:"c"))")
        var values: [Any?] = [id]
        if let cursor { sql += " AND (m.created_ms > ? OR (m.created_ms = ? AND m.id > ?))"; values += [cursor.0,cursor.0,cursor.1] }
        sql += " ORDER BY m.created_ms,m.id LIMIT ?"; values.append(max(1,min(limit,500)))
        return try query(sql, values) { s in
            var item = RecallItem(id:self.string(s,0) ?? "",type:"message",ts:Clock.iso(sqlite3_column_int64(s,1)),end:nil,app:nil,bundleId:nil,window:nil,url:nil,name:self.string(s,5),text:self.string(s,2) ?? "",source:self.string(s,3) ?? "",flags:self.strings(self.string(s,4)))
            item.conversationId = self.string(s,6); return item
        }
    }
    private func withholdingPredicate(alias: String, event: Bool = false) -> String {
        let flags = "EXISTS (SELECT 1 FROM json_each(\(alias).flags) WHERE value IN ('local-only','audio','contains-excluded-source'))"
        return event ? "(\(alias).kind='audio' OR \(flags))" : flags
    }
    public func withheldEvents(ids: [String]) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let sql = "SELECT count(*) FROM events e WHERE e.id IN (\(Array(repeating:"?",count:ids.count).joined(separator:","))) AND \(withholdingPredicate(alias:"e",event:true))"
        return try query(sql,ids.map { $0 as Any? }) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
    }
    public func withheldTimeline(start: Int64, end: Int64, includeRaw: Bool, apps: [String]) throws -> Int {
        var sql = "SELECT count(*) FROM summaries s WHERE s.t0_ms <= ? AND s.t1_ms >= ? AND \(withholdingPredicate(alias:"s"))"
        var values: [Any?] = [end,start]
        if !apps.isEmpty { sql += " AND EXISTS (SELECT 1 FROM json_each(s.apps) WHERE value IN (\(Array(repeating:"?",count:apps.count).joined(separator:","))))"; values += apps }
        var total = try query(sql,values) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
        if includeRaw {
            sql = "SELECT count(*) FROM events e WHERE e.ts_ms BETWEEN ? AND ? AND \(withholdingPredicate(alias:"e",event:true))"
            values = [start,end]
            if !apps.isEmpty { sql += " AND e.app IN (\(Array(repeating:"?",count:apps.count).joined(separator:",")))"; values += apps }
            total += try query(sql,values) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
        }
        return total
    }
    public func withheldSearch(_ term: String, start: Int64?, end: Int64?, includeRaw: Bool, apps: [String]) throws -> Int {
        guard let scorer = SearchScorer(query: term) else { throw MinniError.invalid("Query needs a word") }
        let phrase = scorer.ftsPhrase
        var sql = "SELECT count(*) FROM summaries_fts JOIN summaries s ON s.rowid=summaries_fts.rowid WHERE summaries_fts MATCH ? AND \(withholdingPredicate(alias:"s"))"
        var values: [Any?] = [phrase]
        if let start { sql += " AND s.t1_ms >= ?"; values.append(start) }
        if let end { sql += " AND s.t0_ms <= ?"; values.append(end) }
        if !apps.isEmpty { sql += " AND EXISTS (SELECT 1 FROM json_each(s.apps) WHERE value IN (\(Array(repeating:"?",count:apps.count).joined(separator:","))))"; values += apps }
        var total = try query(sql,values) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
        if includeRaw {
            sql = "SELECT count(*) FROM events_fts JOIN events e ON e.rowid=events_fts.rowid WHERE events_fts MATCH ? AND \(withholdingPredicate(alias:"e",event:true))"
            values = [phrase]
            if let start { sql += " AND e.ts_ms >= ?"; values.append(start) }
            if let end { sql += " AND e.ts_ms <= ?"; values.append(end) }
            if !apps.isEmpty { sql += " AND e.app IN (\(Array(repeating:"?",count:apps.count).joined(separator:",")))"; values += apps }
            total += try query(sql,values) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
            if apps.isEmpty {
                sql = "SELECT count(*) FROM messages_fts JOIN messages m ON m.rowid=messages_fts.rowid JOIN conversations c ON c.id=m.conversation_id WHERE messages_fts MATCH ? AND (\(withholdingPredicate(alias:"m")) OR \(withholdingPredicate(alias:"c")))"
                values = [phrase]
                if let start { sql += " AND m.created_ms >= ?"; values.append(start) }
                if let end { sql += " AND m.created_ms <= ?"; values.append(end) }
                total += try query(sql,values) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
            }
        }
        return total
    }
    public func withheldConversation(id: String) throws -> Int {
        try query("SELECT count(*) FROM messages m JOIN conversations c ON c.id=m.conversation_id WHERE m.conversation_id=? AND (\(withholdingPredicate(alias:"m")) OR \(withholdingPredicate(alias:"c")))",[id]) { Int(sqlite3_column_int64($0,0)) }.first ?? 0
    }
    public func log(consumer: String, tool: String, start: Int64?, end: Int64?, count: Int, withheld: Int) throws {
        try run("INSERT INTO access_log(ts_ms,consumer_id,tool,start_ms,end_ms,result_count,withheld_count) VALUES(?,?,?,?,?,?,?)", [Clock.milliseconds(),consumer,tool,start,end,count,withheld])
    }
    /// Every logged read, oldest first.
    public func accessRecords() throws -> [AccessRecord] { try accessRecords("ORDER BY id", []) }
    /// The latest reads, newest first, up to 1,000. `consumerID` limits them to one reader.
    /// Pass the last id as an exclusive cursor. New inserts cannot shift an older page.
    public func recentAccessRecords(limit: Int, consumerID: String? = nil, before: Int64? = nil) throws -> [AccessRecord] {
        var conditions: [String] = [], values: [Any?] = []
        if let before { conditions.append("id < ?"); values.append(before) }
        if let consumerID { conditions.append("consumer_id = ?"); values.append(consumerID) }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        return try accessRecords(filter + " ORDER BY id DESC LIMIT ?", values + [max(1, min(limit, 1_000))])
    }
    private func accessRecords(_ clause: String, _ values: [Any?]) throws -> [AccessRecord] {
        try query("SELECT id,ts_ms,consumer_id,tool,start_ms,end_ms,result_count,withheld_count FROM access_log \(clause)", values) { s in
            AccessRecord(id:sqlite3_column_int64(s,0),time:sqlite3_column_int64(s,1),consumerID:self.string(s,2) ?? "",tool:self.string(s,3) ?? "",start:sqlite3_column_type(s,4) == SQLITE_NULL ? nil : sqlite3_column_int64(s,4),end:sqlite3_column_type(s,5) == SQLITE_NULL ? nil : sqlite3_column_int64(s,5),resultCount:Int(sqlite3_column_int(s,6)),withheldCount:Int(sqlite3_column_int(s,7)))
        }
    }
    /// Includes removed readers. The covering index has both fields needed for the totals.
    public func accessReaders() throws -> [(consumerID: String, count: Int, lastRead: Int64)] {
        try query("SELECT consumer_id,count(*),max(ts_ms) FROM access_log GROUP BY consumer_id ORDER BY consumer_id") {
            (self.string($0, 0) ?? "", Int(sqlite3_column_int64($0, 1)), sqlite3_column_int64($0, 2))
        }
    }
    public func latestAccessTimes(consumerIDs: [String]) throws -> [String: Int64] {
        var result: [String: Int64] = [:]
        for id in consumerIDs {
            result[id] = try query("SELECT ts_ms FROM access_log WHERE consumer_id=? ORDER BY ts_ms DESC LIMIT 1", [id]) {
                sqlite3_column_int64($0, 0)
            }.first
        }
        return result
    }
}
