import Foundation
import MinniCore
import CSQLite
import RunirSources
import Testing
import TestSupport
@testable import RunirCompanion

private let utc = ConnectionsFormat(timeZone: TimeZone(identifier: "UTC")!)
private let day: TimeInterval = 86_400
/// A fixed "now" so every boundary below is exact: 2026-12-15 10:00:00 UTC.
private let now = Date(timeIntervalSince1970: 1_797_328_800)

private func iso(_ date: Date) -> String { Clock.iso(Clock.milliseconds(date)) }

/// A temporary data directory with a synthetic registry and, on request, an
/// access log. Invented names only.
private final class Fixture {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("connections-tests-\(UUID().uuidString)", isDirectory: true)
    var tokens: [String: String] = [:]

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: directory) }

    var source: ConnectionsSource { ConnectionsSource(directory: directory) }

    /// Registers through the capture agent's own registry, so the file has its real shape.
    @discardableResult
    func register(client: String, provider: String, local: Bool = false, raw: Bool = false,
                  reviewBy: Date, terms: String = "Synthetic terms note") throws -> Consumer {
        let registry = try ConsumerRegistry(directory: directory)
        let (consumer, token) = try registry.add(
            client: client, provider: provider, tiers: raw ? ["summaries", "raw"] : ["summaries"], local: local,
            termsNote: terms, reviewBy: iso(reviewBy), approvedAt: "2026-11-01T09:00:00.000Z")
        tokens[consumer.id] = token
        return consumer
    }

    /// Creates the capture database through the agent's own store, then adds rows with exact times.
    func logReads(_ rows: [(ts: Date, reader: String, tool: String, start: Date?, end: Date?, count: Int, withheld: Int)]) throws {
        do { _ = try EventStore(directory: directory) }  // creates the schema, then lets go of the lease
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(directory.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        for row in rows {
            let start = row.start.map { String(Clock.milliseconds($0)) } ?? "NULL"
            let end = row.end.map { String(Clock.milliseconds($0)) } ?? "NULL"
            let sql = "INSERT INTO access_log(ts_ms,consumer_id,tool,start_ms,end_ms,result_count,withheld_count) VALUES(\(Clock.milliseconds(row.ts)),'\(row.reader)','\(row.tool)',\(start),\(end),\(row.count),\(row.withheld))"
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
    }

    /// Every file under the directory, by relative path, with its bytes.
    func snapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        let root = directory.resolvingSymlinksInPath().path  // /var is a link to /private/var
        let walker = FileManager.default.enumerator(at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey])
        while let url = walker?.nextObject() as? URL {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { continue }
            result[String(url.resolvingSymlinksInPath().path.dropFirst(root.count))] = try Data(contentsOf: url)
        }
        return result
    }
}

/// Every string held anywhere inside a value, so a leak cannot hide in a nested field.
private func strings(in value: Any) -> [String] {
    if let text = value as? String { return [text] }
    return Mirror(reflecting: value).children.flatMap { child in
        strings(in: child.value) + (child.label.map { [$0] } ?? [])
    }
}

@Suite(.limited) struct ReviewStateTests {
    @Test func threeStatesAtTheBoundaryDates() {
        func state(_ offset: TimeInterval?) -> ReviewState {
            ReviewState.evaluate(reviewBy: offset.map { now.addingTimeInterval($0) }, now: now)
        }
        #expect(state(31 * day) == .ok(daysLeft: 31))
        #expect(state(14 * day + 1) == .ok(daysLeft: 15))        // one second past the line is still fine
        #expect(state(14 * day) == .expiresSoon(daysLeft: 14))   // 14 days left is the first "expires soon"
        #expect(state(3 * day) == .expiresSoon(daysLeft: 3))
        #expect(state(day + 1) == .expiresSoon(daysLeft: 2))
        #expect(state(3_600) == .lastDay(hoursLeft: 1))          // the last day counts in hours
        #expect(state(5 * 3_600 + 1) == .lastDay(hoursLeft: 6))
        #expect(state(day) == .lastDay(hoursLeft: 24))
        #expect(state(1) == .lastDay(hoursLeft: 1))              // a second left is "1 hour left", never zero
        #expect(state(0) == .expired)                            // access stops at the review time itself
        #expect(state(-1) == .expired)
        #expect(state(-30 * day) == .expired)
        #expect(state(nil) == .expired)                          // an unreadable date never reads as active
    }

    @Test func labelsSeparateTheStates() {
        #expect(ReviewState.ok(daysLeft: 31).label == "31 days left")
        #expect(ReviewState.expiresSoon(daysLeft: 3).label == "Expires soon · 3 days left")
        #expect(ReviewState.expiresSoon(daysLeft: 1).label == "Expires soon · 1 day left")
        #expect(ReviewState.lastDay(hoursLeft: 1).label == "Expires soon · 1 hour left")
        #expect(ReviewState.lastDay(hoursLeft: 5).label == "Expires soon · 5 hours left")
        #expect(ReviewState.expired.label == "Expired · access stopped")
    }
}

@Suite(.limited) struct ReadersLoadingTests {
    @Test func syntheticRegistryShowsEachReaderWithItsState() throws {
        let fixture = try Fixture()
        try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(3 * day), terms: "Limit context to summaries")
        try fixture.register(client: "claude-code", provider: "anthropic", raw: true, reviewBy: now.addingTimeInterval(31 * day))
        try fixture.register(client: "cursor", provider: "cursor", reviewBy: now.addingTimeInterval(-6 * day))

        let rows = try fixture.source.readers(now: now, format: utc)
        #expect(rows.map(\.name) == ["Claude Code + Anthropic", "Codex + OpenAI", "Cursor + Cursor"])
        #expect(rows.map(\.state) == [.ok(daysLeft: 31), .expiresSoon(daysLeft: 3), .expired])
        #expect(rows.map(\.reviewBy) == ["15 Jan 2027 at 10:00", "18 Dec 2026 at 10:00", "9 Dec 2026 at 10:00"], "the exact time access stops")
        #expect(rows[1].termsNote == "Limit context to summaries")
        #expect(rows[1].approved == "1 Nov 2026")
        #expect(rows.allSatisfy { $0.runsOn == "Cloud" })
    }

    @Test func rawAccessAndLocalAreLabelledCorrectly() throws {
        let fixture = try Fixture()
        try fixture.register(client: "claude-code", provider: "anthropic", raw: true, reviewBy: now.addingTimeInterval(30 * day))
        try fixture.register(client: "codex", provider: "openai", raw: false, reviewBy: now.addingTimeInterval(30 * day))
        try fixture.register(client: "hermes", provider: "ollama", local: true, raw: true, reviewBy: now.addingTimeInterval(30 * day))

        let byName = Dictionary(uniqueKeysWithValues: try fixture.source.readers(now: now, format: utc).map { ($0.name, $0) })
        #expect(byName["Claude Code + Anthropic"]?.access == "Summaries + raw events")
        #expect(byName["Codex + OpenAI"]?.access == "Summaries only")
        #expect(byName["Hermes + Ollama"]?.access == "Summaries + raw events")
        #expect(byName["Hermes + Ollama"]?.runsOn == "On this Mac")
        #expect(byName["Codex + OpenAI"]?.runsAndAccess == "Cloud · Summaries only")
    }

    @Test func noTokenOrTokenHashReachesAnyViewModelString() throws {
        let fixture = try Fixture()
        let consumer = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(20 * day))
        try fixture.logReads([(now, consumer.id, "timeline", now.addingTimeInterval(-600), now, 4, 1)])
        let token = try #require(fixture.tokens[consumer.id])
        #expect(consumer.tokenHash.count == 64)

        let readers = try fixture.source.readers(now: now, format: utc)
        let reads = try fixture.source.reads(readers: readers)
        let everything = strings(in: readers) + strings(in: reads) + readers.map(\.state.label) + reads.map(\.countsText)
        #expect(everything.count > 20)  // the walk really went through the rows
        for text in everything {
            #expect(!text.contains(consumer.tokenHash))
            #expect(!text.contains(token))
            #expect(!text.localizedCaseInsensitiveContains("token"))
            #expect(!text.localizedCaseInsensitiveContains("hash"))
        }
    }

    @Test func noRegistryMeansNoReadersAndNothingIsCreated() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("connections-missing-\(UUID().uuidString)")
        let source = ConnectionsSource(directory: missing)
        #expect(try source.readers(now: now) == [])
        #expect(try source.reads(readers: []) == [])
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func aBrokenRegistryIsReportedNotHidden() throws {
        let fixture = try Fixture()
        try Data("not json".utf8).write(to: fixture.directory.appendingPathComponent("consumers.json"))
        #expect(throws: ConnectionsError.unreadableRegistry) { try fixture.source.readers(now: now) }
    }
}

@Suite(.limited) struct AccessHistoryTests {
    @Test func readsSortNewestFirstAndShowWithheldOnlyAboveZero() throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        let claude = try fixture.register(client: "claude-code", provider: "anthropic", reviewBy: now.addingTimeInterval(30 * day))
        // The agent's log only grows, so a later read has a later time and a higher id. The core
        // library lists the newest by id.
        try fixture.logReads([
            (now.addingTimeInterval(-5 * 3600), codex.id, "timeline", nil, nil, 14, 3),
            (now.addingTimeInterval(-3 * 3600), codex.id, "timeline", nil, nil, 8, 0),
            (now.addingTimeInterval(-1 * 3600), claude.id, "search", now.addingTimeInterval(-7200), now.addingTimeInterval(-3600), 1, 0),
        ])
        let readers = try fixture.source.readers(now: now, format: utc)
        let reads = try fixture.source.reads(readers: readers)

        #expect(reads.map(\.time) == reads.map(\.time).sorted(by: >))
        #expect(reads.map(\.countsText) == ["1 item", "8 items", "14 items · 3 local-only withheld"])
        #expect(reads.map(\.readerName) == ["Claude Code + Anthropic", "Codex + OpenAI", "Codex + OpenAI"])
        #expect(reads.map(\.withheldCount) == [0, 0, 3])
        #expect(!reads[0].countsText.contains("withheld") && !reads[1].countsText.contains("withheld"))
    }

    @Test func filterByReaderAndRemovedReaders() throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([
            (now.addingTimeInterval(-120), "11111111-0000-0000-0000-000000000000", "search", nil, nil, 5, 0),
            (now.addingTimeInterval(-60), codex.id, "timeline", nil, nil, 2, 0),
        ])
        let readers = try fixture.source.readers(now: now, format: utc)

        let all = try fixture.source.reads(readers: readers)
        #expect(all.map(\.readerName) == ["Codex + OpenAI", "Removed reader"])
        #expect(all[1].readerAccess == nil)
        let only = try fixture.source.reads(readers: readers, readerID: codex.id)
        #expect(only.count == 1 && only[0].readerName == "Codex + OpenAI" && only[0].readerAccess == "Summaries only")
        #expect(try fixture.source.reads(readers: readers, limit: 1).count == 1)
    }

    @Test func aCleanlyStoppedAgentLeavesAReadableLog() throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([(now, codex.id, "timeline", nil, nil, 3, 1)])
        // A stopped agent leaves no -wal or -shm file, and SQLite cannot open that read-only the usual way.
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("minni.sqlite" + suffix)) }
        let before = try fixture.snapshot()

        let reads = try fixture.source.reads(readers: try fixture.source.readers(now: now, format: utc))
        #expect(reads.map(\.countsText) == ["3 items · 1 local-only withheld"])
        #expect(try fixture.snapshot() == before, "reading added or changed no file")
    }

    @Test func aStoreWithoutAnAccessLogHasNoReads() throws {
        let fixture = try Fixture()
        var db: OpaquePointer?
        sqlite3_open(fixture.directory.appendingPathComponent("minni.sqlite").path, &db)
        sqlite3_exec(db, "CREATE TABLE unrelated(x)", nil, nil, nil)
        sqlite3_close(db)
        #expect(try fixture.source.reads(readers: []) == [])
    }

    @Test func rangesAndDayGroupingReadPlainly() {
        let start = now.addingTimeInterval(-3 * 3600 - 600)       // 06:50
        #expect(utc.range(start: start, end: now.addingTimeInterval(-3600)) == "15 Dec · 06:50–09:00")
        #expect(utc.range(start: now.addingTimeInterval(-day), end: now) == "14 Dec 10:00 – 15 Dec 10:00")
        #expect(utc.range(start: start, end: nil) == "From 15 Dec 06:50")
        #expect(utc.range(start: nil, end: now) == "Until 15 Dec 10:00")
        #expect(utc.range(start: nil, end: nil) == nil)
        // Years show whenever an end is not in the current year, or the ends differ in year.
        let longAgo = now.addingTimeInterval(-365 * day)
        #expect(utc.range(start: longAgo, end: now, now: now) == "15 Dec 2025 10:00 – 15 Dec 2026 10:00", "a whole year never reads as a few hours")
        #expect(utc.range(start: now.addingTimeInterval(-3650 * day), end: now, now: now) == "17 Dec 2016 10:00 – 15 Dec 2026 10:00")
        #expect(utc.range(start: longAgo, end: longAgo.addingTimeInterval(3_600), now: now) == "15 Dec 2025 · 10:00–11:00")
        #expect(utc.range(start: longAgo, end: nil, now: now) == "From 15 Dec 2025 10:00")

        func read(_ id: Int64, _ time: Date) -> AccessRow {
            AccessRow(id: id, time: time, readerID: "r", readerName: "Codex + OpenAI", readerAccess: nil, tool: "timeline",
                      rangeStart: nil, rangeEnd: nil, itemCount: 1, withheldCount: 0)
        }
        let days = utc.group([read(3, now), read(2, now.addingTimeInterval(-3600)), read(1, now.addingTimeInterval(-day))])
        #expect(days.map { $0.rows.map(\.id) } == [[3, 2], [1]])
        #expect(utc.dayHeading(days[0].day, now: now) == "Tuesday, 15 December")
        #expect(utc.dayHeading(days[0].day, now: now.addingTimeInterval(400 * day)) == "Tuesday, 15 December 2026")
        #expect(utc.time(now) == "10:00")
    }
}

@Suite(.limited) struct ReaderChoiceTests {
    private func reader(_ id: String, _ name: String, approved: String? = "1 Nov 2026", review: String? = "5 Jan 2027 at 10:00") -> ReaderRow {
        ReaderRow(id: id, name: name, runsOn: "Cloud", access: "Summaries only", termsNote: "n", approved: approved, reviewBy: review, state: .ok(daysLeft: 20))
    }

    @Test func removedReadersThatStillHaveReadsAreListed() {
        let choices = ReaderLabels.make(readers: [reader("a", "Codex + OpenAI")], loggedIDs: ["a", "gone-1111-2222"])
        #expect(choices.map(\.label) == ["Codex + OpenAI", "Removed reader"])
        #expect(choices.map(\.isRemoved) == [false, true])
        #expect(choices.map(\.id) == ["a", "gone-1111-2222"])
    }

    @Test func aRemovedReaderWithNoReadsIsNotListed() {
        #expect(ReaderLabels.make(readers: [reader("a", "Codex + OpenAI")], loggedIDs: ["a"]).map(\.id) == ["a"])
        #expect(ReaderLabels.make(readers: [reader("a", "Codex + OpenAI")], loggedIDs: []).map(\.id) == ["a"], "a registered reader with no reads is still a choice")
    }

    @Test func severalRemovedReadersAreToldApartByTheirId() {
        let labels = ReaderLabels.make(readers: [], loggedIDs: ["aaaa1111-0000", "bbbb2222-0000"]).map(\.label)
        #expect(labels == ["Removed reader · ID aaaa1111", "Removed reader · ID bbbb2222"])
    }

    @Test func twoReadersWithTheSameNameAreToldApartByTheirDates() {
        let choices = ReaderLabels.make(readers: [
            reader("a", "Cursor + Cursor", review: "5 Jan 2027 at 10:00"),
            reader("b", "Cursor + Cursor", review: "10 Dec 2026 at 10:00"),
            reader("c", "Codex + OpenAI"),
        ], loggedIDs: [])
        #expect(choices[0].label == "Cursor + Cursor · approved 1 Nov 2026 · review by 5 Jan 2027 at 10:00")
        #expect(choices[1].label == "Cursor + Cursor · approved 1 Nov 2026 · review by 10 Dec 2026 at 10:00")
        #expect(choices[2].label == "Codex + OpenAI", "a name that is alone stays plain")
        #expect(Set(choices.map(\.label)).count == 3)
    }

    @Test func identicalReadersFallBackToTheirId() {
        let choices = ReaderLabels.make(readers: [reader("aaaa1111-x", "Cursor + Cursor"), reader("bbbb2222-x", "Cursor + Cursor")], loggedIDs: [])
        #expect(Set(choices.map(\.label)).count == 2)
        #expect(choices[0].label.hasSuffix("ID aaaa1111") && choices[1].label.hasSuffix("ID bbbb2222"))
    }

    @Test func anUnreadableRegistryDoesNotMakeReadersLookRemoved() {
        let choices = ReaderLabels.make(readers: [], loggedIDs: ["aaaa1111-0000"], registryReadable: false)
        #expect(choices.map(\.label) == ["Reader (name unavailable) · ID aaaa1111"])
        #expect(choices.allSatisfy { !$0.isRemoved })
    }
}

@Suite(.limited) struct AccessPagingTests {
    private func fixture(reads count: Int, readerID: String = "11111111-0000-0000-0000-000000000000") throws -> Fixture {
        let fixture = try Fixture()
        // Several reads share each timestamp, so the order and the page edges depend on the id as well.
        try fixture.logReads((0..<count).reversed().map { (now.addingTimeInterval(-Double($0 / 3) * 60), readerID, "search", nil, nil, 1, 0) })
        return fixture
    }

    @Test func pagesAreContiguousNewestFirstAndComplete() throws {
        let fixture = try fixture(reads: 1_203)
        var all: [AccessRow] = []
        var cursor: ConnectionsSource.ReadCursor?
        var sizes: [Int] = []
        repeat {
            let page = try fixture.source.readsPage(readers: [], limit: 500, before: cursor)
            sizes.append(page.rows.count)
            all += page.rows
            cursor = page.next
            #expect(page.hasMore == (cursor != nil))
        } while cursor != nil
        #expect(sizes == [500, 500, 203])
        #expect(Set(all.map(\.id)).count == 1_203, "no read repeated or skipped at a page edge")
        let keys = all.map { [$0.time.timeIntervalSince1970, Double($0.id)] }
        #expect(keys == keys.sorted { ($0[0], $0[1]) > ($1[0], $1[1]) }, "newest first across pages")
    }

    @Test func readerTotalsAndOlderPagesDoNotDecodeUnrequestedReads() throws {
        let fixture = try Fixture()
        try fixture.logReads([(now, "a", "one", nil, nil, 0, 0), (now, "b", "two", nil, nil, 0, 0),
                              (now - 10, "a", "three", nil, nil, 0, 0)])
        // The clock went backwards. Reading the newest row's tool would overflow.
        var db: OpaquePointer?
        try #require(sqlite3_open(fixture.directory.appendingPathComponent("minni.sqlite").path, &db) == SQLITE_OK)
        let code = sqlite3_exec(db, """
            ALTER TABLE access_log RENAME TO history;
            CREATE VIEW access_log AS SELECT id,ts_ms,consumer_id,
              CASE WHEN id=3 THEN abs(-9223372036854775808) ELSE tool END AS tool,
              start_ms,end_ms,result_count,withheld_count FROM history;
            """, nil, nil, nil)
        sqlite3_close(db)
        try #require(code == SQLITE_OK)
        let readers = try EventStore.reading(directory: fixture.directory) { try $0.accessReaders() }
        #expect(readers.map(\.consumerID) == ["a", "b"])
        #expect(readers.map(\.count) == [2, 1])
        #expect(readers.map(\.lastRead) == [Clock.milliseconds(now), Clock.milliseconds(now)])
        #expect(try fixture.source.loggedReaderIDs() == ["a", "b"])
        let page = try fixture.source.readsPage(readers: [], limit: 1, before: .init(id: 3))
        #expect(page.rows.map(\.tool) == ["two"] && page.hasMore)
    }

    @Test func exactlyOnePageHasNoMore() throws {
        let fixture = try fixture(reads: 500)
        let page = try fixture.source.readsPage(readers: [], limit: 500)
        #expect(page.rows.count == 500 && !page.hasMore && page.next == nil)
        let bigger = try self.fixture(reads: 501)   // kept alive: its folder goes when it does
        let more = try bigger.source.readsPage(readers: [], limit: 500)
        #expect(more.rows.count == 500 && more.hasMore)
    }

    @MainActor @Test func theScreenLoadsFurtherPagesBeyond500() async throws {
        let fixture = try fixture(reads: 1_203)
        let model = ConnectionsModel(source: fixture.source, format: utc)
        await model.reload()
        guard case .ready(let first) = model.reads else { Issue.record("reads not ready"); return }
        #expect(first.count == 500 && model.hasMoreReads)
        await model.loadMoreReads()
        await model.loadMoreReads()
        guard case .ready(let all) = model.reads else { Issue.record("reads not ready"); return }
        #expect(all.count == 1_203 && !model.hasMoreReads)
        #expect(Set(all.map(\.id)).count == 1_203)
        await model.loadMoreReads()   // nothing more: harmless
        guard case .ready(let still) = model.reads else { return }
        #expect(still.count == 1_203)
    }

    @MainActor @Test func changingTheFilterStartsTheListOver() async throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        let removed = "22222222-0000-0000-0000-000000000000"
        try fixture.logReads((0..<700).map { (now.addingTimeInterval(-Double($0)), $0 % 2 == 0 ? codex.id : removed, "search", nil, nil, 1, 0) })
        let model = ConnectionsModel(source: fixture.source, format: utc)
        await model.reload()
        await model.loadMoreReads()
        #expect(model.readerChoices.map(\.label) == ["Codex + OpenAI", "Removed reader"], "a removed reader that still has reads is a choice")

        model.readerFilter = removed
        await model.waitForReads()
        guard case .ready(let rows) = model.reads else { Issue.record("reads not ready"); return }
        #expect(rows.count == 350 && rows.allSatisfy { $0.readerID == removed && $0.readerName == "Removed reader" })
        #expect(!model.hasMoreReads)
    }

    @MainActor @Test func sameNamedReadersAreToldApartInTheListToo() async throws {
        let fixture = try Fixture()
        let one = try fixture.register(client: "cursor", provider: "cursor", reviewBy: now.addingTimeInterval(30 * day))
        let two = try fixture.register(client: "cursor", provider: "cursor", reviewBy: now.addingTimeInterval(60 * day))
        try fixture.logReads([(now, one.id, "search", nil, nil, 1, 0), (now.addingTimeInterval(-60), two.id, "search", nil, nil, 1, 0)])
        let model = ConnectionsModel(source: fixture.source, format: utc)
        await model.reload()
        guard case .ready(let rows) = model.reads else { Issue.record("reads not ready"); return }
        #expect(rows[0].readerName != rows[1].readerName)
        #expect(Set(model.readerChoices.map(\.label)).count == 2)
    }

    @MainActor @Test func aDamagedRegistryDoesNotMakeReadersLookRemoved() async throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([(now, codex.id, "search", nil, nil, 1, 0)])
        try Data("{ not json".utf8).write(to: fixture.directory.appendingPathComponent("consumers.json"))
        let model = ConnectionsModel(source: fixture.source, format: utc)
        await model.reload()
        guard case .ready(let rows) = model.reads else { Issue.record("reads not ready"); return }
        #expect(!rows[0].readerName.contains("Removed"))
        #expect(rows[0].readerName.contains("name unavailable"))
        if case .failed(let message) = model.readers { #expect(message == "The reader list could not be read.") } else { Issue.record("the failure must show") }
    }
}

/// Viewing the capture data changes no file, in any state the agent can leave it in: running, cleanly
/// quit, or crashed. Every reader in the companion uses the core library's read-only open.
@Suite(.limited) struct ReadingChangesNothingTests {
    /// The agent is another process, so another process plays it here: the system's sqlite3 tool,
    /// kept open on the database with a write in the log.
    @MainActor private func withRunningAgent(_ fixture: Fixture, _ body: () async throws -> Void) async throws {
        let agent = childProcess()
        let input = Pipe()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        agent.arguments = [fixture.directory.appendingPathComponent("minni.sqlite").path]
        agent.standardInput = input
        agent.standardOutput = FileHandle.nullDevice
        agent.standardError = FileHandle.nullDevice
        try agent.run()
        defer { try? input.fileHandleForWriting.close(); agent.terminate(); agent.waitUntilExit() }
        input.fileHandleForWriting.write(Data("PRAGMA journal_mode=WAL;\nINSERT INTO access_log(ts_ms,consumer_id,tool,result_count,withheld_count) VALUES(1,'x','t',0,0);\n".utf8))
        let wal = fixture.directory.appendingPathComponent("minni.sqlite-wal").path
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: wal) || ((try? FileManager.default.attributesOfItem(atPath: wal)[.size] as? Int) ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await body()
    }

    private func capture(_ fixture: Fixture) throws -> CaptureSettings {
        try JSONEncoder().encode(MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: ["bank.example"], areasRoot: nil,
                                             ownerEmails: [], obsidianVaultRoots: [], appDecisions: [:]))
            .write(to: fixture.directory.appendingPathComponent("config.json"))
        return CaptureSettings(directory: fixture.directory)
    }

    /// Loads every screen's data the way the screens do.
    private func loadEverything(_ fixture: Fixture, _ settings: CaptureSettings) throws {
        let readers = try fixture.source.readers(now: now, format: utc)
        _ = try fixture.source.reads(readers: readers)
        _ = try fixture.source.readsPage(readers: readers, limit: 1, before: .init(id: 1_000_000))
        _ = try fixture.source.loggedReaderIDs()
        let snapshot = settings.load()
        #expect(snapshot.config != nil && snapshot.storeProblem == nil, "the store was read")
        _ = settings.matchCount(ForgetRequest(target: .everything, start: 0, end: Int64.max / 4))
        _ = settings.matchCount(ForgetRequest(target: .app("dev.example.a"), start: 0, end: Int64.max / 4))
        _ = try settings.storedSites()
    }

    @Test @MainActor func settingsAndConnectionsCanRefreshDuringIngestWithoutWritingSharedMemory() async throws {
        let fixture = try Fixture()
        try fixture.logReads([])
        let settings = try capture(fixture)
        let directory = fixture.directory
        let activity = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: activity) }
        let gate = IngestGate()
        let read = CoordinatorFeed(source: "held", list: {
            try ReadOnlyStore.withConnection(directory: directory) { _ in gate.pause() }
        })
        let coordinator = IngestCoordinator(store: try ActivityStore(directory: activity), adapters: [read], capture: settings)
        let connections = ConnectionsModel(source: fixture.source)
        try await withRunningAgent(fixture) {
            let before = try fixture.snapshot()
            #expect(before.keys.contains { $0.hasSuffix("-shm") })
            let run = Task { await coordinator.run() }
            await gate.wait()
            async let snapshot = offMain { settings.load() }
            await connections.refresh()
            let loaded = await snapshot
            gate.release.signal()
            await run.value
            #expect(coordinator.problem == nil)
            #expect(loaded.perAppChoicesStarted && loaded.storeProblem == nil)
            if case .ready(let rows) = connections.reads { #expect(rows.count == 1) }
            else { Issue.record("Could not refresh access history") }
            #expect(try fixture.snapshot() == before)
        }
    }

    @Test @MainActor func whileTheAgentIsRunningNothingChanges() async throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([(now, codex.id, "timeline", nil, nil, 3, 1)])
        let settings = try capture(fixture)
        try await withRunningAgent(fixture) {
            let before = try fixture.snapshot()
            #expect(before.keys.contains { $0.hasSuffix("-wal") } && before.keys.contains { $0.hasSuffix("-shm") }, "the agent's side files exist")
            try loadEverything(fixture, settings)
            let readers = try fixture.source.readers(now: now, format: utc)
            #expect(try fixture.source.reads(readers: readers).count == 2, "and what the agent has written is seen")
            let after = try fixture.snapshot()
            #expect(after == before, "changed: \(before.keys.filter { after[$0] != before[$0] })")
        }
    }

    @Test func afterTheAgentHasQuitNothingChanges() throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([(now, codex.id, "timeline", nil, nil, 3, 1)])
        let settings = try capture(fixture)
        let before = try fixture.snapshot()
        try loadEverything(fixture, settings)
        #expect(try fixture.snapshot() == before)
        // And with the log files an unclean quit can leave beside the database.
        try Data().write(to: fixture.directory.appendingPathComponent("minni.sqlite-wal"))
        let withEmptyLog = try fixture.snapshot()
        try loadEverything(fixture, settings)
        #expect(try fixture.snapshot() == withEmptyLog)
    }

    @Test func registryAndDatabaseAreByteIdenticalAfterLoading() throws {
        let fixture = try Fixture()
        let codex = try fixture.register(client: "codex", provider: "openai", reviewBy: now.addingTimeInterval(30 * day))
        try fixture.logReads([(now, codex.id, "timeline", nil, nil, 3, 1)])
        let before = try fixture.snapshot()
        let readers = try fixture.source.readers(now: now, format: utc)
        #expect(try fixture.source.reads(readers: readers).count == 1)
        #expect(try fixture.source.loggedReaderIDs().count == 1)
        #expect(try fixture.snapshot() == before, "no file was written, created or removed")
    }
}

/// Every reader in the companion goes through the core library's read-only open, which cannot see a
/// connection opened by other code in the same process. So nothing in the companion opens the capture
/// database itself.
@Suite(.limited) struct NoDirectDatabaseAccessTests {
    @Test func noSourceFileOpensTheCaptureDatabaseDirectly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion")
        let walker = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let file as URL in walker where file.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
            for needle in ["import SQLite3", "import CSQLite", "sqlite3_", "SQLITE_OPEN", "appendingPathComponent(\"minni.sqlite\")", "FMDB", "GRDB"] {
                #expect(!text.contains(needle), "\(file.lastPathComponent) opens or names the capture database directly (\(needle))")
            }
        }
        #expect(scanned > 20)
    }
}
