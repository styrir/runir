import CSQLite
import Foundation
import XCTest
@testable import MinniCore

/// FTS5 marks deleted words and drops the marks only when a merge makes the oldest part of the index. An index that was
/// once emptied keeps empty levels above its parts. A merge then ends in the middle, and every mark, with its word, stays.
final class ForgetAfterEmptyingTests: XCTestCase {
    private func capture(_ store: EventStore, _ id: String, app: String, text: String) throws {
        let input = event(id, ts: Clock.milliseconds(), text: text, app: app, bundle: app)
        XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input)))
    }
    private func secret(_ count: Int) -> String { (0..<count).map { "\(Array("bcdfghjklmnpqrstvwxz")[$0 % 20])\(100_000 + $0 * 7_919)\(ForgetLab.needle)" }.joined(separator: " ") }
    private func ordinary(_ seed: Int, _ count: Int) -> String { (0..<count).map { "w\(String((seed * 7_919 + $0 * 104_729) % 1_000_003, radix: 36))" }.joined(separator: " ") }

    /// `history` captures are all forgotten, `later` ones are stored, and then one is forgotten.
    private func check(history: Int, later: Int, words: Int = 6, line: UInt = #line) throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
        for index in 0..<history { try capture(store, "old\(index)", app: "dev.history", text: ordinary(index, words)) }
        XCTAssertEqual(try store.forgetApp("dev.history"), history, line: line)
        for index in 0..<later { try capture(store, "kept\(index)", app: "dev.kept", text: ordinary(10_000 + index, words)) }
        try capture(store, "secret", app: "dev.secret", text: secret(words * 5))
        // A copy from a restore in the same state.
        let copy = dir.appendingPathComponent("pre-restore-saved/minni.sqlite")
        try store.clearLog()
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
        XCTAssertEqual(clonefile(file.path, copy.path, 0), 0)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir).count, 2, "the test can see the words", line: line)

        XCTAssertEqual(try store.forgetApp("dev.secret"), 1, line: line)
        XCTAssertFalse(try store.hasPendingForget(), line: line)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "history \(history), then \(later) captures of \(words) words", line: line)
        XCTAssertNil(try soundness(file), line: line)
        XCTAssertNil(try soundness(copy), line: line)
        XCTAssertEqual(try store.count("events"), later, line: line)
        if later > 0 { XCTAssertEqual(try store.search(ordinary(10_000, words), includeRaw: true).map(\.id), ["kept0"], line: line) }
    }

    func testAfterForgettingEverything() throws {
        for history in [3, 40, 200, 400] { try check(history: history, later: 2) }
    }
    func testHoweverManyCapturesComeInBetween() throws {
        for later in [0, 1, 7, 15, 16, 17, 40, 100] { try check(history: 200, later: later) }
    }
    func testWithLongCaptures() throws {
        for later in [2, 8, 20] { try check(history: 200, later: later, words: 300) }
    }

    /// Each Forget adds levels, up to FTS5's limit of 64, so the layouts of a store in long use are covered too.
    func testAfterManyForgets() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir)
        for round in 0..<45 {
            for index in 0..<(round % 5 == 4 ? 20 : 3) { try capture(store, "kept\(round)-\(index)", app: round % 3 == 0 ? "dev.history" : "dev.kept", text: ordinary(round * 100 + index, 12)) }
            try capture(store, "secret\(round)", app: "dev.secret", text: secret(20))
            if round % 3 == 0 { XCTAssertGreaterThan(try store.forgetApp("dev.history"), 0) }
            if round % 10 == 9 { XCTAssertGreaterThan(try store.forgetApp("dev.kept"), 0) }
            XCTAssertEqual(try store.forgetApp("dev.secret"), 1)
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "round \(round)")
        }
        XCTAssertNil(try soundness(dir.appendingPathComponent("minni.sqlite")))
    }

    /// The indexes of imported summaries and messages. Only clearing everything reaches them.
    func testTheTwoSmallerIndexes() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
        func fill(_ round: Int, _ count: Int, _ text: (Int) -> String) throws {
            for index in 0..<count {
                try store.insertSummary(id: "s\(round)-\(index)", start: 1, end: 2, name: text(index), text: text(index + 1), apps: [], eventIDs: [])
                try store.insertConversation(id: "c\(round)-\(index)", name: "talk", type: "chat", created: 1, updated: 2, annotations: [])
                try store.insertMessage(id: "m\(round)-\(index)", conversationID: "c\(round)-\(index)", role: "user", created: 1, text: text(index + 2), sentiment: nil)
            }
        }
        try fill(0, 200) { self.ordinary($0, 8) }
        try store.clearAll(allSources: true)
        for (round, count) in [1, 3, 20].enumerated() {
            try fill(round + 1, count) { _ in self.secret(20) }
            XCTAssertGreaterThan(try ForgetLab.count(ForgetLab.needle, under: dir).values.reduce(0, +), 50)
            try store.clearAll(allSources: true)
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "\(count) rows")
            XCTAssertNil(try soundness(file))
        }
    }

    /// Everything expired, on the older agent or this one, empties the index as well.
    func testAfterEverythingExpired() throws {
        for onSystemLibrary in [true, false] {
            let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
            for index in 0..<200 { try capture(store, "old\(index)", app: "dev.history", text: ordinary(index, 6)) }
            if onSystemLibrary { try OtherProcess(database: file, onSystemLibrary: true).run("PRAGMA foreign_keys=ON; DELETE FROM events WHERE source='minni'") }
            else { try store.retentionPurge(now: Clock.milliseconds() + 31 * 86_400_000) }
            XCTAssertEqual(try store.count("events"), 0)
            try capture(store, "kept", app: "dev.kept", text: "ordinary kettle")
            try capture(store, "secret", app: "dev.secret", text: secret(30))
            XCTAssertEqual(try store.forgetApp("dev.secret"), 1)
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:], "system library \(onSystemLibrary)")
        }
    }

    /// Every word in every row, and nothing else, by FTS5's own account of the index.
    private func vocabulary(_ connection: StoreConnection) throws -> UInt64 {
        try connection.exec("CREATE VIRTUAL TABLE IF NOT EXISTS temp.words USING fts5vocab(main,events_fts,row)")
        return UInt64(try connection.int("SELECT coalesce(sum(doc),0) FROM temp.words"))
    }

    /// An index of some megabytes that a merge left in the middle of empty levels, with marks in it. It is too large to be
    /// made anew in one turn. A Forget adds a part of its own to it, the one clean of an old store does not.
    func testALargeIndexInTheMiddleOfItsLevels() throws {
        for isClean in [false, true] { try checkLarge(isClean: isClean) }
    }
    private func checkLarge(isClean: Bool) throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
        for index in 0..<200 { try capture(store, "old\(index)", app: "dev.history", text: ordinary(index, 6)) }
        XCTAssertEqual(try store.forgetApp("dev.history"), 200)
        do {
            let connection = try StoreConnection(file)
            try connection.exec(ForgetLab.insert(1...2_000, gone: "i%50=0", words: 200))
            XCTAssertEqual(try StoreUpkeep.readSearch("events_fts", connection).entries, try vocabulary(connection), "the reader counts what FTS5 counts")
            XCTAssertEqual(try StoreUpkeep.searchMarks("events_fts", connection), 0)
            // As captures do by themselves in time: merged into one part, on the next level. Half of the rows go before.
            try connection.exec("DELETE FROM events WHERE id GLOB 'g*' AND rowid%100=0; INSERT INTO events_fts(events_fts,rank) VALUES('usermerge',2)")
            XCTAssertGreaterThan(try StoreUpkeep.searchMarks("events_fts", connection), 1_000)
            for _ in 0..<400 { try connection.exec("INSERT INTO events_fts(events_fts,rank) VALUES('merge',500)") }
            let found = try StoreUpkeep.readSearch("events_fts", connection)
            XCTAssertGreaterThan(found.marks, 1_000, "the marks are gone by themselves; nothing to test")
            XCTAssertEqual(found.entries - found.marks, try vocabulary(connection), "one part: entries without a mark are the live ones")
            XCTAssertGreaterThan(try connection.int("SELECT count(*) FROM events_fts_data"), 250)
        }
        if isClean {
            // What an older agent deleted is gone from the rows and left in the index.
            try store.cleanOnce()
            try waitUntilFinished(store)
            let connection = try StoreConnection(file)
            XCTAssertEqual(try StoreUpkeep.searchMarks("events_fts", connection), 0)
        }
        let gone = try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max)
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), gone)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: dir), [:])
        let connection = try StoreConnection(file)
        XCTAssertEqual(try StoreUpkeep.readSearch("events_fts", connection).entries, try vocabulary(connection))
        XCTAssertNil(try soundness(file))
    }

    /// What cannot be read is not called clean.
    func testADamagedIndexIsReportedAndTheRestIsDone() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir), file = dir.appendingPathComponent("minni.sqlite")
        for index in 0..<30 { try capture(store, "kept\(index)", app: "dev.kept", text: ordinary(index, 40)) }
        try capture(store, "secret", app: "dev.secret", text: secret(20))
        let connection = try StoreConnection(file)
        XCTAssertEqual(try connection.run("UPDATE events_fts_data SET block=CAST(substr(block,1,3)||x'ff'||substr(block,5) AS BLOB) WHERE id=(SELECT max(id) FROM events_fts_data)"), 1)
        XCTAssertThrowsError(try store.forgetApp("dev.secret")) { XCTAssertTrue("\($0)".contains("could not confirm") && "\($0)".contains("search index"), "\($0)") }
        XCTAssertTrue(try store.hasPendingForget())
        XCTAssertNil(try store.event(id: "secret"))
        XCTAssertEqual(try store.count("events"), 30)
    }
}
