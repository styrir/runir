import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct QueryTests {
    let sandbox: Sandbox
    let store: ActivityStore
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        try store.save(Project(id: "p", name: "One", rootFolder: "/work/one"))
        try store.ingest([
            record("long", source: "alpha", kind: .agentTurn, at: 100, until: 300, text: "The blue heron"),
            record("point", source: "beta", kind: .ownerTurn, at: 300, folder: "/work/two", text: "a red heron, \"quoted\" AND more"),
            record("later", source: "beta", kind: .toolCall, at: 400, folder: nil, title: "Café heron", text: "ls -- src/main.swift")
        ])
        try store.attribute(ProjectAttribution(projectID: "p", confidence: 0.5), toWorkingFolder: "/work/one")
    }

    func references(_ filter: ActivityFilter) throws -> [String] {
        let found = try store.records(matching: filter).map(\.sourceReference)
        #expect(try store.count(matching: filter) == found.count)
        return found
    }

    @Test func filtersByTimeSourceKindAndProject() throws {
        #expect(try references(ActivityFilter()) == ["long", "point", "later"])
        // Overlap counts, the end is excluded, and a moment belongs where it starts.
        #expect(try references(ActivityFilter(timeMs: 200..<300)) == ["long"])
        #expect(try references(ActivityFilter(timeMs: 300..<400)) == ["point"])
        #expect(try references(ActivityFilter(timeMs: 200..<200)) == [])
        #expect(try references(ActivityFilter(sources: ["beta"])) == ["point", "later"])
        #expect(try references(ActivityFilter(sources: ["beta"], kinds: [.toolCall, .gap])) == ["later"])
        #expect(try references(ActivityFilter(project: .project("p"))) == ["long"])
        #expect(try references(ActivityFilter(project: .unattributed)) == ["point", "later"])
        #expect(try store.records(limit: 1).map(\.sourceReference) == ["long"])
    }

    @Test func searchTakesWordsLiterallyAndHonoursFilters() throws {
        func found(_ words: String, _ filter: ActivityFilter = ActivityFilter()) throws -> Set<String> {
            Set(try store.search(words, matching: filter).map(\.sourceReference))
        }
        #expect(try found("HERON") == ["long", "point", "later"])
        #expect(try found("heron blue") == ["long"])
        #expect(try found("heron", ActivityFilter(timeMs: 300..<500, sources: ["beta"], kinds: [.ownerTurn])) == ["point"])
        #expect(try found("cafe") == ["later"])
        #expect(try found("src/main.swift") == ["later"])
        #expect(try found("\"quoted\" AND") == ["point"])
        #expect(try found("heron -- blue") == ["long"])
        for odd in ["", "  ", "\"", "*", "text:", "NEAR(", "\0",
                    // A quote that is part of a larger character is still a quote to SQLite.
                    "heron\"\u{301}", "heron\"\u{FE0F} x", "\"\u{301}\"", "a\"\u{20E3}\"\u{301} (", "\u{301}", "\" \u{301}", "heron\0\"\u{301}"] { _ = try found(odd) }
        #expect(try found("heron\"\u{301} blue") == ["long"])
    }

    // Threads of their own: while other tests block every thread of the shared
    // pool, work given to a global queue does not start, and looks like a wait.
    @Test func readsDoNotWaitForAWriteInProgress() throws {
        let store = store, done = DispatchSemaphore(value: 0)
        try store.locked {
            try store.database.transaction {
                try store.database.run("DELETE FROM records")
                Thread.detachNewThread {
                    if (try? store.count()) == 3, (try? store.search("heron").count) == 3 { done.signal() }
                }
                #expect(done.wait(timeout: .now() + 120) == .success)
            }
        }
        #expect(try store.count() == 0)
    }

    @Test func otherReadsDoNotWaitForASearch() throws {
        let store = store, done = DispatchSemaphore(value: 0)
        try store.searching { _ in
            Thread.detachNewThread {
                if (try? store.count()) == 3, (try? store.projects().count) == 1 { done.signal() }
            }
            #expect(done.wait(timeout: .now() + 120) == .success)
        }
        // And the search itself is what takes that connection.
        Thread.detachNewThread { if (try? store.search("heron").count) == 3 { done.signal() } }
        #expect(done.wait(timeout: .now() + 120) == .success)
        store.searching { _ in
            Thread.detachNewThread { _ = try? store.search("heron"); done.signal() }
            #expect(done.wait(timeout: .now() + 0.2) == .timedOut)
        }
        #expect(done.wait(timeout: .now() + 120) == .success)
    }

    /// The rule, without any index: overlaps the range, or is a moment in it.
    @Test func timeRangesMeanTheSameWhateverTheRecordsLength() throws {
        let hour: Int64 = 3_600_000, six = 6 * hour, range = 100 * hour..<124 * hour
        let other = try Sandbox(), store = try other.store()
        let edges = [range.lowerBound - 30 * hour, range.lowerBound - six, range.lowerBound, 110 * hour, range.upperBound]
        var all: [ActivityRecord] = []
        for start in edges.flatMap({ [$0 - 1, $0, $0 + 1] }) {
            for length in [0, 1, six - 1, six, six + 1, 30 * hour, 60 * hour] {
                all.append(try record("\(start)+\(length)", at: start, until: start + length))
            }
        }
        try store.ingest(all)
        func expected(_ range: Range<Int64>) -> [String] {
            all.filter { $0.startMs < range.upperBound && ($0.endMs > range.lowerBound || $0.startMs >= range.lowerBound) }.map(\.id).sorted()
        }
        for range in [range, 0..<hour, range.lowerBound..<range.lowerBound + 1, Int64.min..<Int64.max, 500 * hour..<501 * hour] {
            let found = try store.records(matching: ActivityFilter(timeMs: range))
            #expect(found.map(\.id).sorted() == expected(range))
            #expect(found.map(\.startMs) == found.map(\.startMs).sorted())
            #expect(try store.count(matching: ActivityFilter(timeMs: range)) == found.count)
        }
        #expect(try store.forget(.timeMs(range)).removed == expected(range).count)
        #expect(try store.count() == all.count - expected(range).count)
    }

    /// Reading a day must cost the same however much history lies before it.
    @Test func aDaysQueryUsesTheTimelineIndexes() throws {
        let day = 86_400_000 * 300..<86_400_000 * 301 as Range<Int64>
        for filter in [ActivityFilter(timeMs: day), ActivityFilter(timeMs: day, sources: ["alpha"]), ActivityFilter(timeMs: day, kinds: [.gap]),
                       ActivityFilter(timeMs: day, project: .project("p")), ActivityFilter(timeMs: day, project: .unattributed)] {
            let (condition, values) = filter.sql
            for query in ["SELECT \(ActivityStore.columns) FROM records r WHERE \(condition) ORDER BY +start_ms, id",
                          // The timeline's own reads, with and without an order of their own.
                          "SELECT start_ms, end_ms FROM records WHERE \(condition)", "SELECT count(*) FROM records WHERE \(condition)"] {
                let plan = try store.reading { try $0.query("EXPLAIN QUERY PLAN " + query, values) { $0.text(3) ?? "" } }
                #expect(plan.contains { $0.contains("records_time (start_ms>? AND start_ms<?)") }, "\(plan)")
                #expect(plan.contains { $0.contains("records_timeline_long (end_ms>?)") }, "\(plan)")
                #expect(!plan.contains { $0.contains("(start_ms<?)") || $0.hasPrefix("SCAN r") }, "\(plan)")
            }
        }
    }

    /// What a cache may rely on to notice that its days are out of date: the
    /// number on the reading connection moves with every commit, whoever made
    /// it, and stays put without one. Numbers of two connections say nothing
    /// about each other.
    @Test func theReadersDataVersionMovesWithEveryCommit() throws {
        let other = try sandbox.store()
        func version() throws -> Int64 { try store.reading { try $0.integer("PRAGMA data_version") } }
        var last = try version()
        func expectMove(_ what: Comment, _ work: () throws -> Void) throws {
            try work()
            let now = try version()
            #expect(now != last, what)
            last = now
            _ = try store.records()
            _ = try store.search("heron")
            _ = try other.count()
            #expect(try version() == last, "reading after: \(what)")
        }
        try expectMove("own ingest") { try store.ingest([record("v1")]) }
        try expectMove("ingest by another store") { try other.ingest([record("v2")]) }
        try expectMove("attribution") { try store.attribute(nil, toWorkingFolder: "/work/one") }
        try expectMove("saving a project") { try other.save(Project(id: "q", name: "Two")) }
        try expectMove("forget") { try store.forget(.source("alpha")) }
        try expectMove("forget by another store") { try other.forget(.source("beta")) }
    }

    @Test func attributionIsCheckedAndCanBeSetPerRecordOrCleared() throws {
        #expect(throws: ActivityStoreError.self) {
            try store.attribute(ProjectAttribution(projectID: "unknown", confidence: 1), toWorkingFolder: "/work/two")
        }
        #expect(throws: ActivityStoreError.self) {
            try store.attribute(ProjectAttribution(projectID: "p", confidence: 1.1), toWorkingFolder: "/work/two")
        }
        let id = ActivityRecord.id(source: "beta", sourceReference: "later")
        #expect(try store.attribute(ProjectAttribution(projectID: "p", confidence: 1), toRecordIDs: [id]) == 1)
        #expect(try store.record(id: id)?.project?.confidence == 1)
        try store.attribute(nil, toRecordIDs: [id])
        #expect(try store.record(id: id)?.project == nil)

        try store.save(Project(id: "p", name: "Renamed"))
        #expect(try store.projects() == [Project(id: "p", name: "Renamed")])
        #expect(try references(ActivityFilter(project: .project("p"))) == ["long"])
    }
}
