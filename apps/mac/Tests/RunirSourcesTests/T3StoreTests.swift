import CSQLite
import Foundation
import Testing
import TestSupport
import RunirSources

@Suite(.limited) struct T3StoreTests {
    let sandbox: Sandbox
    let folder: URL
    var path: String { folder.path + "/statev2.sqlite" }

    init() throws {
        sandbox = try Sandbox()
        folder = sandbox.root.appendingPathComponent(".t3/userdata")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func makeStore(_ extra: String = "") throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        try #require(sqlite3_open(path, &handle) == SQLITE_OK)
        try #require(bundled_sqlite_keep_log(handle) == SQLITE_OK)
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT PRIMARY KEY, deleted_at TEXT, title TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads(
                provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, provider_session_id TEXT, driver TEXT,
                provider_instance_id TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_provider_session_bindings(provider_session_id TEXT, thread_id TEXT);
            INSERT INTO orchestration_v2_projection_threads VALUES ('app',NULL,'/decoy.jsonl');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('provider','app','session','pi','pi',
                 '{"nativeThreadRef":{"driver":"pi","strength":"strong","nativeId":"/cafe\\u0301.jsonl"}}'),
                ('other','app','guess','pi','pi',
                 '{"nativeThreadRef":{"driver":"pi","strength":"weak","nativeId":"/guess.jsonl"}}');
            INSERT INTO orchestration_v2_projection_provider_session_bindings VALUES ('session','app');
            \(extra)
            """
        try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func files() throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return try Dictionary(uniqueKeysWithValues: names.map { name in
            let url = folder.appendingPathComponent(name)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            let stamp = "\(info.st_ino) \(info.st_mode) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
            return (name, Data(stamp.utf8) + (try Data(contentsOf: url)))
        })
    }

    @Test func readsOnlyStrongPathsWithoutChangingTheStore() throws {
        try makeStore()
        let before = try files()
        for _ in 0..<2 {
            #expect(T3Store.read(below: sandbox.root)?.pi == [Data("/cafe\u{301}.jsonl".utf8)])
            #expect(try files() == before)
        }
    }

    @Test func seesTheNextCommitFromAnIndependentWriter() throws {
        try makeStore()
        let writer = childProcess(), input = Pipe(), output = Pipe()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        writer.arguments = ["-batch", "-bail", "-init", "/dev/null", path]
        writer.standardInput = input
        writer.standardOutput = output
        try writer.run()
        defer { input.fileHandleForWriting.closeFile(); writer.waitUntilExit() }

        func send(_ sql: String) throws {
            try input.fileHandleForWriting.write(contentsOf: Data("\(sql);\nSELECT 'ok';\n".utf8))
            try #require(output.fileHandleForReading.readData(ofLength: 3) == Data("ok\n".utf8))
        }
        try send("""
            BEGIN;
            INSERT INTO orchestration_v2_projection_threads VALUES ('next',NULL,NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('second','next','second-session','grok','grok',
                 '{"nativeThreadRef":{"driver":"grok","strength":"strong","nativeId":"pear"}}');
            INSERT INTO orchestration_v2_projection_provider_session_bindings VALUES ('second-session','next')
            """)
        let first = try #require(T3Store.read(below: sandbox.root))
        #expect(first.pi == [Data("/cafe\u{301}.jsonl".utf8)])
        #expect(first.grokBuild.isEmpty)
        try send("COMMIT")
        let second = try #require(T3Store.read(below: sandbox.root))
        #expect(second.pi == first.pi)
        #expect(second.grokBuild == ["pear"])
        try send("BEGIN IMMEDIATE; ROLLBACK")
    }

    @Test func aMissingLogIsNeverRecreated() throws {
        try makeStore()
        try FileManager.default.moveItem(atPath: path + "-wal", toPath: sandbox.path("away"))
        #expect(T3Store.read(below: sandbox.root) == nil)
        #expect(!FileManager.default.fileExists(atPath: path + "-wal"))
    }

    @Test func refusesALogWithAnotherName() throws {
        try makeStore()
        let target = sandbox.path("other-log")
        try FileManager.default.linkItem(atPath: path + "-wal", toPath: target)
        let before = try files()
        #expect(T3Store.read(below: sandbox.root) == nil)
        #expect(try files() == before)
        #expect(try FileManager.default.attributesOfItem(atPath: target)[.referenceCount] as? Int == 2)
    }

    @Test func conflictingBindingsDisqualifyOnlyTheirNativeKey() throws {
        try makeStore("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('rival',NULL,NULL), ('good',NULL,NULL);
            INSERT INTO orchestration_v2_projection_provider_session_bindings VALUES
                ('session','rival'), ('also','app'), ('independent','good');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('repeat','app','also','pi','pi',
                 '{"nativeThreadRef":{"driver":"pi","strength":"strong","nativeId":"/cafe\\u0301.jsonl"}}'),
                ('good-provider','good','independent','grok','grok',
                 '{"nativeThreadRef":{"driver":"grok","strength":"strong","nativeId":"plum"}}');
            """)
        let links = try #require(T3Store.read(below: sandbox.root))
        #expect(links.pi.isEmpty)
        #expect(links.grokBuild == ["plum"])
    }
}
