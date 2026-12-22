import Foundation
import CSQLite

/// T3 Code's own store in a test run: which of its threads ran in which session. It names one of the invented Pi sessions,
/// by its file, and one of the invented Grok Build sessions, by its id, and holds a further thread that belongs to no
/// session. Only the tables and columns that say this are made, with T3's own names and types. Everything in them is invented.
enum InventedT3Store {
    /// Call it once the sessions are written.
    static func write(_ run: TestRunFolder) throws {
        // What T3 calls the program that ran the thread, and what that program itself calls the session.
        let links = [(driver: "pi", session: try piFile(run)), (driver: "grok", session: try grokSession(run))]
        try FileManager.default.createDirectory(at: run.t3Data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(run.t3Store.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              bundled_sqlite_keep_log(db) == SQLITE_OK else { throw failure(db) }
        try execute(db, "PRAGMA journal_mode=WAL")
        try execute(db, "BEGIN")
        try execute(db, "CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL, deleted_at TEXT)")
        try execute(db, """
            CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, provider_session_id TEXT,
            driver TEXT, provider_instance_id TEXT, payload_json TEXT NOT NULL)
            """)
        try execute(db, """
            CREATE TABLE orchestration_v2_projection_provider_session_bindings (provider_session_id TEXT NOT NULL, thread_id TEXT NOT NULL,
            PRIMARY KEY (provider_session_id, thread_id))
            """)
        for link in links {
            // T3's own ids are not the program's.
            let thread = "invented-thread-\(link.driver)", session = "invented-provider-session-\(link.driver)"
            let payload = InventedJSON.line(["nativeThreadRef": ["driver": link.driver, "strength": "strong", "nativeId": link.session]])
            try execute(db, "INSERT INTO orchestration_v2_projection_threads VALUES(?,?,NULL)", thread, "Invented thread in \(link.driver)")
            try execute(db, "INSERT INTO orchestration_v2_projection_provider_threads VALUES(?,?,?,?,?,?)",
                        "invented-provider-thread-\(link.driver)", thread, session, link.driver, link.driver, payload)
            try execute(db, "INSERT INTO orchestration_v2_projection_provider_session_bindings VALUES(?,?)", session, thread)
        }
        try execute(db, "INSERT INTO orchestration_v2_projection_threads VALUES(?,?,NULL)", "invented-thread-alone", "Invented thread without a session")
        try execute(db, "COMMIT")
    }

    /// The first of the Pi session files, with the path the app finds it by.
    private static func piFile(_ run: TestRunFolder) throws -> String {
        run.piSessions.path + "/" + (try first(".jsonl", below: run.piSessions))
    }

    /// The id that the first of the Grok Build sessions has in its summary.
    private static func grokSession(_ run: TestRunFolder) throws -> String {
        let summary = try Data(contentsOf: run.grokSessions.appendingPathComponent(try first("/summary.json", below: run.grokSessions)))
        guard let fields = try JSONSerialization.jsonObject(with: summary) as? [String: Any], let info = fields["info"] as? [String: Any],
              let id = info["id"] as? String else { throw TestRunFiller.Failure.database("An invented Grok Build summary has no session id.") }
        return id
    }

    private static func first(_ ending: String, below folder: URL) throws -> String {
        guard let found = try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter({ $0.hasSuffix(ending) }).min() else {
            throw TestRunFiller.Failure.database("There is no invented session in \(folder.lastPathComponent) for the T3 Code store to name.")
        }
        return found
    }

    /// Runs one statement to its end, with its values.
    private static func execute(_ db: OpaquePointer?, _ sql: String, _ values: String...) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure(db) }
        for (index, value) in values.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW { code = sqlite3_step(statement) }
        guard code == SQLITE_DONE else { throw failure(db) }
    }

    private static func failure(_ db: OpaquePointer?) -> TestRunFiller.Failure { .database(String(cString: sqlite3_errmsg(db))) }
}
