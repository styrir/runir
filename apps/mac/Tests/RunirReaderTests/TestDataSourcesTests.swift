import Foundation
@testable import RunirSources
import RunirTestRun
import Testing
import TestSupport

/// The invented data of a test run, read by the adapters the app really uses. All of it is invented.
@Suite(.limited) struct TestDataSourcesTests {
    private func plan() -> TestRunFiller.Plan {
        var plan = TestRunFiller.Plan()
        plan.events = 300; plan.sessionRecords = 900; plan.days = 10
        plan.now = Date(timeIntervalSince1970: 1_800_000_000)
        return plan
    }

    private func made(_ name: String) throws -> (folder: TestRunFolder, summary: TestRunFiller.Summary) {
        let root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("runir-\(UUID().uuidString)-\(name)"))
        let folder = try TestRunFolder.create(path: root.path)
        return (folder, try TestRunFiller.fill(folder, plan: plan()))
    }

    @Test func aTestRunHoldsSessionsOfEverySourceTheAppReads() throws {
        let (folder, summary) = try made("sources")
        let store = try ActivityStore(directory: folder.activity)
        try store.ingest(from: ClaudeCodeAdapter(root: folder.claudeSessions))
        try store.ingest(from: CodexSessionAdapter(root: folder.codexSessions))
        try store.ingest(from: PiSessionAdapter(sessionsFolder: folder.piSessions))
        try store.ingest(from: GrokBuildAdapter(root: folder.grokSessions))
        for source: SourceID in ["claude-code", "codex", "pi", "grok-build"] {
            #expect(try store.count(matching: ActivityFilter(sources: [source])) > 0, "\(source) has no items")
        }
        // What the program says it made is what the adapters find.
        for other in summary.otherSources {
            #expect(try store.count(matching: ActivityFilter(sources: [SourceID(rawValue: other.source)])) == other.records, "\(other.name)")
        }
        #expect("\(summary.events) events, \(summary.sessionRecords) records in \(summary.sessions)" == "300 events, 900 records in 10")
        #expect(summary.otherSources.map { "\($0.source) \($0.records) in \($0.sessions)" } == ["pi 100 in 3", "codex 102 in 3", "grok-build 99 in 3"])
        // The invented T3 Code store names the file of one of the Pi sessions and the id of one of the Grok Build
        // sessions, as their adapters spell them. Its third thread has a title and belongs to no session.
        let place = folder.root.appendingPathComponent(".t3/userdata/statev2.sqlite").path
        let beside = ["-wal", "-shm"].filter { FileManager.default.fileExists(atPath: place + $0) }
        #expect(beside == ["-wal", "-shm"])
        let t3 = try SQLiteConnection(path: place, access: .sharedLog, busyTimeoutMs: 0)
        defer { t3.close() }
        let links = try t3.query("""
            SELECT p.driver, p.provider_instance_id, json_extract(p.payload_json, '$.nativeThreadRef.nativeId'), t.thread_id, p.provider_thread_id, p.provider_session_id
            FROM orchestration_v2_projection_provider_threads p
            JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id AND t.deleted_at IS NULL
            JOIN orchestration_v2_projection_provider_session_bindings b ON b.provider_session_id = p.provider_session_id AND b.thread_id = t.thread_id
            WHERE json_extract(p.payload_json, '$.nativeThreadRef.strength') = 'strong' AND json_extract(p.payload_json, '$.nativeThreadRef.driver') = p.driver
            ORDER BY p.driver
            """) { row in (0..<6).map { row.text($0) ?? "" } }
        #expect(links.map { $0[0] + "/" + $0[1] } == ["grok/grok", "pi/pi"])
        let grok = try #require(links.first), pi = try #require(links.last)
        #expect(try store.records(matching: ActivityFilter(sources: ["grok-build"])).contains { $0.sessionID == grok[2] })
        #expect(try store.records(matching: ActivityFilter(sources: ["pi"])).contains {
            guard case .file(let path, _)? = $0.original else { return false }
            return Array(path.utf8) == Array(pi[2].utf8)
        })
        #expect(links.allSatisfy { !$0[3...].contains($0[2]) }, "T3's own ids are not the sessions'")
        #expect(try t3.query("""
            SELECT title FROM orchestration_v2_projection_threads
            WHERE thread_id NOT IN (SELECT thread_id FROM orchestration_v2_projection_provider_threads)
            """) { $0.text(0) ?? "" } == ["Invented thread without a session"])
    }

    @Test func theSameSeedMakesTheSameSessionFiles() throws {
        let first = try made("a").folder, second = try made("b").folder
        // The sessions name project folders below their test run, so its own path is left out.
        func files(_ folder: TestRunFolder) throws -> [String: String] {
            let walker = try #require(FileManager.default.enumerator(at: folder.sessions, includingPropertiesForKeys: nil))
            return try Dictionary(uniqueKeysWithValues: walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }
                .map { (String($0.path.dropFirst(folder.sessions.path.count)),
                        try String(contentsOf: $0, encoding: .utf8).replacingOccurrences(of: folder.root.path, with: "")) })
        }
        let (one, other) = (try files(first), try files(second))
        #expect(one.keys.contains { $0.hasPrefix("/codex/") } && one.keys.contains { $0.hasPrefix("/pi/") })
        #expect(one == other)
    }
}
