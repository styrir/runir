import Foundation
import CSQLite
import XCTest
import TestSupport
@testable import MinniCore

/// What people forget is often a single word: a key, a name, a number. After a Forget none of the item's
/// words may be in any file of the data directory, the search index and the new snapshot included.
final class ForgetWordsTests: XCTestCase {
    private let now = Clock.milliseconds()
    /// Invented words that nothing else in a store can hold.
    /// They start differently, because the index stores only what a word does not share with the one before.
    private func words(_ item: Int) -> [String] { (0..<14).map { "\(Array("bcdfghjklmnpqrstvwxz")[(item * 7 + $0 * 3) % 20])\(item)x\($0 * 7919 + 11)vy" } + ["Tr0ub4dor\(item)zz\(item * 31)"] }

    private func expectNone(of texts: [String], in dir: URL, _ when: String, line: UInt = #line) throws {
        var left: [String: Int] = [:]
        for file in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL }) {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let data = try Data(contentsOf: file)
            guard !data.isEmpty else { continue }
            // The index keeps words in lower case, the text as it was.
            for text in texts where [text, text.lowercased()].contains(where: { form in
                data.withUnsafeBytes { memmem($0.baseAddress!, $0.count, form, form.utf8.count) != nil }
            }) { left[file.lastPathComponent, default: 0] += 1 }
        }
        XCTAssertEqual(left, [:], "\(when): words left per file", line: line)
    }

    /// Start with the schema before resumable Forget. Inspect physical progress only to stop
    /// the CLI between commits; check what is visible through the store.
    private func largeStore(_ count: Int) throws -> URL {
        let dir = try temporaryBeforeConsent(self)
        _ = try EventStore(directory: dir)
        let seed = try OtherProcess(database: dir.appendingPathComponent("minni.sqlite"))
        try seed.run("""
            DROP TABLE IF EXISTS pending_forget;
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<\(count))
            INSERT INTO events SELECT 'e'||i,i,'Notebook','dev.gone','W',NULL,'clipboard',
                'quincepetal '||i||' '||hex(zeroblob(480)),'h','minni','[]',i FROM n
            """)
        return dir
    }

    private func firstRemaining(_ db: OpaquePointer?) throws -> Int64 {
        var check: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT min(rowid) FROM events NOT INDEXED WHERE bundle_id='dev.gone'", -1, &check, nil) == SQLITE_OK else {
            throw MinniError.database("Cannot check progress")
        }
        defer { sqlite3_finalize(check) }
        guard sqlite3_step(check) == SQLITE_ROW else { throw MinniError.database("Cannot read progress") }
        return sqlite3_column_int64(check, 0)
    }

    func testAnotherConnectionCanCaptureDuringLargeForget() throws {
        let count = 60_000
        let dir = try largeStore(count), agent = try EventStore(directory: dir), other = try EventStore(directory: dir)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("minni.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            do { try other.forgetRange(start: 0, end: .max) }
            catch { XCTFail("Forget failed: \(error)") }
        }
        let input = event("late", ts: now, text: "ordinary kettle")
        let content = try captured(input)
        while try firstRemaining(db) == 1 {
            if done.wait(timeout: .now() + .milliseconds(1)) == .success {
                return XCTFail("Forget returned before the capture could take a turn")
            }
        }
        XCTAssertTrue(try agent.insertCapturedEvent(input, content: content))
        let first = try firstRemaining(db)
        XCTAssertTrue(first > 1 && first <= count, "the agent must get a turn before deletion finishes")
        XCTAssertEqual(done.wait(timeout: .now() + 200), .success)
        XCTAssertEqual(try agent.eventIDs(), ["late"])
    }

    /// Dies after its first deletion. A writer that has the store open gets no turn while `whileStopped` runs.
    private func killBetweenBatches(_ dir: URL, whileStopped: () throws -> Void = {}) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("minni.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 60_000)
        XCTAssertTrue(try Helper(["forget", dir.path, "dev.gone", "step", "delete", "1"]).finish().wasKilled)
        XCTAssertEqual(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_exec(db, "COMMIT", nil, nil, nil) }
        let first = try firstRemaining(db)
        XCTAssertTrue(first > 1 && first <= 12_000, "no intermediate commit: \(first)")
        try whileStopped()
    }

    func testAnUnknownForgetKeepsItsRowsHiddenButDoesNotStopCapture() throws {
        let dir = try temporaryBeforeConsent(self)
        _ = try EventStore(directory: dir)
        try OtherProcess(database: dir.appendingPathComponent("minni.sqlite"))
            .run("INSERT INTO pending_forget VALUES('{}')")
        try Data().write(to: dir.appendingPathComponent("capture-forget"), options: .atomic)
        for id in ["first", "second"] {
            let store = try EventStore(directory: dir)
            XCTAssertTrue(EventStore.unreadableForget(in: dir))
            let input = event(id, ts: now, text: "ordinary kettle " + id)
            XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input)))
            XCTAssertThrowsError(try store.count("events"))
            XCTAssertThrowsError(try store.finishForget())
        }
    }

    func testRunningWriterFinishesInterruptedForgetAndResumesMaintenance() throws {
        let dir = try largeStore(8_000), agent = try EventStore(directory: dir)
        try killBetweenBatches(dir) {
            XCTAssertThrowsError(try agent.count("events"))
            XCTAssertThrowsError(try agent.search("quincepetal", includeRaw: true))
        }
        let late = event("late", ts: now, text: "ordinary kettle")
        XCTAssertTrue(try agent.insertCapturedEvent(late, content: captured(late)))
        // Nobody but the agent's own background work can do this.
        try waitUntilFinished(agent)
        XCTAssertEqual(try agent.eventIDs(), ["late"])
        XCTAssertTrue(try agent.search("quincepetal", includeRaw: true).isEmpty)
        try agent.retentionPurge()
        XCTAssertTrue(try agent.snapshotNow().verified)
    }

    func testKillBetweenBatchesResumesOnOpenAndNeverServesAPartialResult() throws {
        let dir = try largeStore(8_000)
        do {
            let agent = try EventStore(directory: dir)
            XCTAssertEqual(try agent.capturedCount(start: 0, end: .max), 8_000)
            let keep = event("keep", ts: now, text: "ordinary kettle")
            try agent.insertCapturedEvent(keep, content: captured(keep))
        }
        try killBetweenBatches(dir)
        XCTAssertThrowsError(try EventStore.reading(directory: dir) { try $0.capturedCount(start: 0, end: .max) })
        let reopened = try EventStore(directory: dir)
        try waitUntilFinished(reopened)
        XCTAssertEqual(try reopened.eventIDs(), ["keep"])
        XCTAssertTrue(try reopened.search("quincepetal", includeRaw: true).isEmpty)
        XCTAssertEqual(try reopened.capturedCount(app: "dev.gone", start: 0, end: .max), 0)
        try expectNone(of: ["quincepetal"], in: dir, "after recovery")
        XCTAssertEqual(try reopened.forgetApp("dev.gone"), 0)
        XCTAssertEqual(try reopened.eventIDs(), ["keep"])
    }

    /// Interleaving small, uneven rows makes SQLite redistribute surviving cells
    /// across pages. Whole-page deletes alone don't expose stale copies in the gaps.
    private func interleavedStore() throws -> URL {
        let dir = try temporaryBeforeConsent(self)
        _ = try EventStore(directory: dir)
        try OtherProcess(database: dir.appendingPathComponent("minni.sqlite")).run("""
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<12000),
            rows AS (SELECT i, i%4<>0 AS gone FROM n)
            INSERT INTO events SELECT 'f'||i, \(now) - gone,
                CASE WHEN gone THEN 'Goneapp' ELSE 'Keptapp '||(i%7) END,
                CASE WHEN gone THEN 'dev.gone' ELSE 'dev.kept'||(i%7) END,
                CASE WHEN gone THEN 'Plumledger draft '||i||' for Zinniaworks quarterly' ELSE 'Kept window '||i END,
                CASE WHEN gone THEN 'https://tealmargin.example/page'||i ELSE 'https://keptsite.example/page'||i END,
                'ax', (CASE WHEN gone THEN 'quincepetal ' ELSE 'kettle ' END)||printf('%0*d',210+i%27,i),
                'h'||i,'minni','[]',\(now) + i FROM rows
            """)
        return dir
    }

    func testForgetClearsLivePagesAndEveryCopy() throws {
        for scope in ["app", "site", "range", "resume"] {
            let dir = try interleavedStore()
            let old = try EventStore(directory: dir).snapshotNow().name
            let snapshot = dir.appendingPathComponent("snapshots").appendingPathComponent(old)
            let copy = dir.appendingPathComponent("pre-restore-saved")
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: snapshot, to: copy.appendingPathComponent("minni.sqlite"))
            if scope == "resume" {
                let stale = try Data(contentsOf: snapshot)
                try killBetweenBatches(dir)
                // An older writer could still make a snapshot during the interruption.
                try stale.write(to: snapshot)
            }
            let store = try EventStore(directory: dir)
            switch scope {
            case "app": XCTAssertEqual(try store.forgetApp("dev.gone"), 9_000)
            case "site": XCTAssertEqual(try store.forgetDomain("tealmargin.example"), 9_000)
            case "range": XCTAssertEqual(try store.forgetRange(start: now - 1, end: now - 1), 9_000)
            default: try waitUntilFinished(store)
            }
            XCTAssertEqual(try store.snapshots().count, 1)
            XCTAssertEqual(try store.count("events"), 3_000)
            XCTAssertEqual(try store.event(id: "f12000")?.window, "Kept window 12000")
            XCTAssertEqual(try store.search("kettle", includeRaw: true).first?.app?.hasPrefix("Keptapp"), true)
            try expectNone(of: ["Goneapp", "dev.gone", "Plumledger", "Zinniaworks", "tealmargin", "quincepetal"], in: dir, scope)
        }
    }

    func testAReaderPinningARestoreCopyPreventsSuccessAndTheNextOpenFinishes() throws {
        let dir = try temporaryBeforeConsent(self)
        do {
            let store = try EventStore(directory: dir)
            let item = event("secret", ts: now, text: "quincepetal", bundle: "dev.gone")
            try store.insertCapturedEvent(item, content: captured(item))
            let name = try store.snapshotNow().name
            let copy = dir.appendingPathComponent("pre-restore-held/minni.sqlite")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: dir.appendingPathComponent("snapshots/" + name), to: copy)
            let reader = try OtherProcess(database: copy)
            try reader.run("PRAGMA journal_mode=WAL; BEGIN; SELECT count(*) FROM events")
            XCTAssertThrowsError(try store.forgetApp("dev.gone"))
            XCTAssertThrowsError(try store.event(id: "secret"))
            try reader.run("COMMIT")
        }
        let reopened = try EventStore(directory: dir)
        try waitUntilFinished(reopened)
        XCTAssertNil(try reopened.event(id: "secret"))
        try expectNone(of: ["quincepetal", "dev.gone"], in: dir, "after releasing the restore copy")
    }

    func testNoWordOfAForgottenItemIsInAnyFile() throws {
        let dir = try temporary(self), store = try EventStore(directory: dir)
        try allow(["dev.kept", "dev.secret"], in: dir)
        for index in 0..<400 {
            let kept = event("k\(index)", ts: now - 1_000 + Int64(index), text: "ordinary kettle \(index) " + (0..<40).map { "plain\(index * 40 + $0)" }.joined(separator: " "), bundle: "dev.kept")
            try store.insertCapturedEvent(kept, content: captured(kept))
            guard index % 20 == 0 else { continue }
            let secret = event("s\(index / 20)", ts: now - 1_000 + Int64(index), text: words(index / 20).joined(separator: " "), bundle: "dev.secret")
            try store.insertCapturedEvent(secret, content: captured(secret))
        }
        let all = (0..<20).flatMap(words)
        try store.forgetApp("dev.secret")
        XCTAssertEqual(try store.snapshots().count, 1)
        try expectNone(of: all, in: dir, "after the Forget")
        XCTAssertEqual(try store.search("kettle", includeRaw: true, limit: 500).count, 400, "the rest is still found")
        XCTAssertEqual(try store.count("events"), 400)
    }

    func testCountsMatchWhatAForgetRemovesAndSitesAreListedOnce() throws {
        let dir = try temporary(self), store = try EventStore(directory: dir)
        try allow(["dev.one", "dev.two"], in: dir)
        let rows = [("a", "dev.one", "https://news.example/1", 10), ("b", "dev.one", "https://m.news.example/2", 20), ("c", "dev.two", "https://news.example/1", 30),
                    ("d", "dev.two", "https://notnews.example/", 40), ("e", "dev.two", nil, 50)] as [(String, String, String?, Int64)]
        for (id, bundle, url, ts) in rows {
            let input = event(id, ts: ts, text: "text \(id)", app: "App \(bundle)", bundle: bundle, url: url)
            try store.insertCapturedEvent(input, content: captured(input))
        }
        XCTAssertTrue(try store.insertImportedEvent(event("old", ts: 15, text: "old", source: "pieces-import", bundle: "dev.one", url: "https://news.example/")))
        XCTAssertEqual(try store.capturedSites().map(\.host), ["notnews.example", "news.example", "m.news.example"])
        XCTAssertEqual(try store.capturedSites().map(\.lastCaptured), [40, 30, 20])
        XCTAssertEqual(try store.capturedCount(app: "APP dev.one", start: 0, end: 99), 2)
        XCTAssertEqual(try store.capturedCount(app: "dev.two", start: 35, end: 45), 1)
        XCTAssertEqual(try EventStore.reading(directory: temporaryCopyDirectory(of: dir)) { try $0.capturedCount(site: "news.example", start: 0, end: 99) }, 3)
        let before = try store.count("events")
        try store.forgetDomain("news.example", start: 0, end: 25)
        XCTAssertEqual(before - (try store.count("events")), 2)
        XCTAssertEqual(try store.capturedCount(site: "news.example", start: 0, end: 99), 1)
    }
    private func temporaryCopyDirectory(of dir: URL) throws -> URL {
        let copy = try temporary(self).appendingPathComponent("copy"); try FileManager.default.copyItem(at: dir, to: copy); return copy
    }

    /// Imported summaries and messages have search tables of their own.
    func testClearingEverythingLeavesNoWordOfSummariesOrMessages() throws {
        let dir = try temporary(self), store = try EventStore(directory: dir)
        for item in 0..<30 {
            try store.insertSummary(id: "s\(item)", start: 1, end: 2, name: words(item)[0], text: words(item)[1..<8].joined(separator: " "), apps: [], eventIDs: [])
            try store.insertConversation(id: "c\(item)", name: "talk", type: "chat", created: 1, updated: 2, annotations: [])
            try store.insertMessage(id: "m\(item)", conversationID: "c\(item)", role: "user", created: 1, text: words(item)[8...].joined(separator: " "), sentiment: nil)
        }
        try store.clearAll(allSources: true)
        try expectNone(of: (0..<30).flatMap(words), in: dir, "after clearing")
    }

    /// A restore keeps a copy of the store it replaced, and a Forget reaches into that too.
    func testNoWordIsLeftInARestoreCopy() throws {
        let dir = try temporary(self)
        try allow(["dev.kept", "dev.secret"], in: dir)
        let name: String
        do {
            let store = try EventStore(directory: dir)
            for item in 0..<20 {
                for (bundle, text) in [("dev.secret", words(item).joined(separator: " ")), ("dev.kept", "ordinary kettle \(item)")] {
                    let input = event("\(bundle)\(item)", ts: now, text: text, bundle: bundle)
                    try store.insertCapturedEvent(input, content: captured(input))
                }
            }
            name = try store.snapshotNow().name
        }
        try SnapshotRestore.restore(name, directory: dir)
        XCTAssertEqual(try RestoreCopy.list(directory: dir).count, 1)
        try EventStore(directory: dir).forgetApp("dev.secret")
        try expectNone(of: (0..<20).flatMap(words), in: dir, "after the Forget")
    }
}
