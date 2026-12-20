import Foundation
import XCTest
@testable import MinniCore

/// Desktop recall for a named day, resolved by Minni from an invented clock and zone.
final class NamedDayRecallTests: XCTestCase {
    private struct Fixture { let handler: MCPHandler; let store: EventStore; let token: String; let clock: TestClock }
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock(); private var value: Int64
        init(_ value: Int64) { self.value = value }
        var now: Int64 { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    private func fixture(now: String, systemZone: String) throws -> Fixture {
        let directory = try temporary(self)
        let store = try EventStore(directory: directory)
        let registry = try ConsumerRegistry(directory: directory)
        let (_, token) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Synthetic named-day test", reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000))
        let clock = TestClock(try Clock.parse(now))
        let zone = TimeZone(identifier: systemZone)!
        let handler = MCPHandler(store: store, registry: registry, config: MinniConfig(), now: { clock.now }, systemTimeZone: { zone })
        // Invented events around Chicago's Dec 18.
        for (id, ts) in [
            ("ev-prior-last-ms", "2026-12-17T23:59:59.999-06:00"),
            ("ev-first-ms", "2026-12-18T00:00:00.000-06:00"),
            ("ev-afternoon", "2026-12-18T15:30:00.000-06:00"),
            ("ev-last-ms", "2026-12-18T23:59:59.999-06:00"),
            ("ev-next-midnight", "2026-12-19T00:00:00.000-06:00"),
        ] {
            try store.insertImportedEvent(EventInput(id: id, ts: try Clock.parse(ts), app: "Synth", bundleID: "dev.synth", windowTitle: id, kind: "ax", text: "NAMED_DAY \(id)", source: "pieces-import"))
        }
        return Fixture(handler: handler, store: store, token: token, clock: clock)
    }

    private func call(_ f: Fixture, _ tool: String, _ arguments: [String: Any]) throws -> (payload: [String: Any]?, error: [String: Any]?, text: String) {
        let reply = f.handler.handle(path: "/mcp", method: "POST", headers: [
            "content-type": "application/json", "accept": "application/json, text/event-stream",
            "mcp-protocol-version": "2025-06-18", "authorization": "Bearer \(f.token)",
        ], body: try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "c", "method": "tools/call", "params": ["name": tool, "arguments": arguments]]), peer: "127.0.0.1")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        if let error = object["error"] as? [String: Any] { return (nil, error, String(decoding: reply.body, as: UTF8.self)) }
        let result = try XCTUnwrap(object["result"] as? [String: Any])
        let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first)?["text"] as? String)
        return (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], nil, text)
    }

    private func ids(_ payload: [String: Any]?) -> Set<String> {
        Set(((payload?["items"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String })
    }

    func testYesterdayTimelineUsesTheMacClockAndZoneAndExcludesNextMidnight() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        let r = try call(f, "timeline", ["day": "yesterday"])
        XCTAssertNil(r.error)
        XCTAssertEqual(ids(r.payload), ["ev-first-ms", "ev-afternoon", "ev-last-ms"])
        let log = try XCTUnwrap(f.store.recentAccessRecords(limit: 1).first)
        XCTAssertEqual(log.start, try Clock.parse("2026-12-18T00:00:00.000-06:00"))
        XCTAssertEqual(log.end, try Clock.parse("2026-12-18T23:59:59.999-06:00"))
        XCTAssertEqual(log.resultCount, 3)
    }

    func testAmbiguousOrInvalidNamedDayRequestsAreRejected() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        let bad: [[String: Any]] = [
            ["day": "yesterday", "start": "2026-12-18T00:00:00.000-06:00"],
            ["day": "yesterday", "end": "2026-12-18T23:59:59.999-06:00"],
            ["timezone": "America/Chicago", "start": "2026-12-18T00:00:00.000-06:00", "end": "2026-12-18T23:59:59.999-06:00"],
            ["day": "yesterday", "timezone": "Mars/Olympus"],
            ["day": "last week"],
            // The schema no longer lists start and end as required (day is the alternative), so the handler must refuse these.
            [:],
            ["start": "2026-12-18T00:00:00.000-06:00"],
            ["end": "2026-12-18T23:59:59.999-06:00"],
        ]
        for arguments in bad {
            let r = try call(f, "timeline", arguments)
            XCTAssertNotNil(r.error, "expected rejection for \(arguments)")
            if arguments.isEmpty { XCTAssertTrue(r.text.contains("day, or start and end"), "an empty call must be told both accepted forms") }
            XCTAssertNil(r.payload)
        }
        let searchBad = try call(f, "search", ["query": "NAMED_DAY", "day": "yesterday", "start": "2026-12-18T00:00:00.000-06:00"])
        XCTAssertNotNil(searchBad.error)
        let searchNonString = try call(f, "search", ["query": "NAMED_DAY", "day": 1])
        XCTAssertNotNil(searchNonString.error, "a non-string day must not leave search unbounded")
    }

    func testDayIsRefusedOnToolsOtherThanTimelineAndSearch() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        // Without day, the same get_events call is answered, so the refusal below comes from day alone.
        let control = try call(f, "get_events", ["ids": ["ev-afternoon"]])
        XCTAssertNil(control.error)
        XCTAssertEqual(ids(control.payload), ["ev-afternoon"])
        for (tool, arguments) in [("get_events", ["ids": ["ev-afternoon"], "day": "yesterday"] as [String: Any]),
                                  ("get_conversation", ["id": "ev-afternoon", "day": "yesterday"])] {
            let r = try call(f, tool, arguments)
            XCTAssertNotNil(r.error, "\(tool) must refuse day")
            XCTAssertTrue(r.text.contains("day is only accepted by timeline and search"), "\(tool): \(r.text)")
            XCTAssertNil(r.payload)
        }
    }

    func testNamedDayItemsCarryLocalTwentyFourHourTimeWithoutZoneMetadata() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        let r = try call(f, "timeline", ["day": "yesterday"])
        let items = try XCTUnwrap(r.payload?["items"] as? [[String: Any]])
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0["id"] as! String, $0) })
        XCTAssertEqual(byID["ev-afternoon"]?["localTime"] as? String, "2026-12-18 15:30:00")
        XCTAssertEqual(byID["ev-last-ms"]?["localTime"] as? String, "2026-12-18 23:59:59")
        XCTAssertEqual(byID["ev-first-ms"]?["localTime"] as? String, "2026-12-18 00:00:00")
        // Canonical timestamps stay; no zone name or offset is added.
        XCTAssertEqual(byID["ev-afternoon"]?["ts"] as? String, "2026-12-18T21:30:00.000Z")
        XCTAssertFalse(r.text.contains("America/Chicago"))
        XCTAssertFalse(r.text.contains("-06:00"))
        XCTAssertFalse(r.text.contains("CST"))

        // A user-stated zone wins over the Mac's zone.
        let g = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "Europe/Moscow")
        let explicit = try call(g, "timeline", ["day": "yesterday", "timezone": "America/Chicago"])
        XCTAssertEqual(ids(explicit.payload), ["ev-first-ms", "ev-afternoon", "ev-last-ms"])
        let explicitAfternoon = ((explicit.payload?["items"] as? [[String: Any]]) ?? []).first { $0["id"] as? String == "ev-afternoon" }
        XCTAssertEqual(explicitAfternoon?["localTime"] as? String, "2026-12-18 15:30:00")

        // Legacy start/end responses are unchanged: no localTime.
        let legacy = try call(f, "timeline", ["start": "2026-12-18T00:00:00.000-06:00", "end": "2026-12-18T23:59:59.999-06:00"])
        XCTAssertTrue(((legacy.payload?["items"] as? [[String: Any]]) ?? []).allSatisfy { $0["localTime"] == nil })
    }

    func testLaterPagesKeepTheFirstPagesDayAcrossLocalMidnight() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        let first = try call(f, "timeline", ["day": "yesterday", "limit": 1])
        XCTAssertEqual(ids(first.payload), ["ev-first-ms"])
        let cursor = try XCTUnwrap(first.payload?["nextCursor"] as? String)
        // Local midnight passes before the next page: a fresh resolution would now mean Dec 19.
        f.clock.now = try Clock.parse("2026-12-20T07:00:00.000Z")
        let second = try call(f, "timeline", ["day": "yesterday", "limit": 5, "cursor": cursor])
        XCTAssertEqual(ids(second.payload), ["ev-afternoon", "ev-last-ms"])
        let log = try XCTUnwrap(f.store.recentAccessRecords(limit: 1).first)
        XCTAssertEqual(log.start, try Clock.parse("2026-12-18T00:00:00.000-06:00"))
        XCTAssertEqual(log.end, try Clock.parse("2026-12-18T23:59:59.999-06:00"))

        f.clock.now = try Clock.parse("2026-12-19T18:00:00.000Z")
        let sFirst = try call(f, "search", ["query": "NAMED_DAY", "day": "yesterday", "limit": 1])
        let sCursor = try XCTUnwrap(sFirst.payload?["nextCursor"] as? String)
        f.clock.now = try Clock.parse("2026-12-20T07:00:00.000Z")
        let sRest = try call(f, "search", ["query": "NAMED_DAY", "day": "yesterday", "limit": 5, "cursor": sCursor])
        XCTAssertEqual(ids(sFirst.payload).union(ids(sRest.payload)), ["ev-first-ms", "ev-afternoon", "ev-last-ms"])
    }

    func testAContinuationIsRejectedUnlessItsBoundsAreOneCalendarDayInTheCurrentZone() throws {
        let f = try fixture(now: "2026-12-19T18:00:00.000Z", systemZone: "America/Chicago")
        let first = try call(f, "timeline", ["day": "yesterday", "limit": 1])
        let cursor = try XCTUnwrap(first.payload?["nextCursor"] as? String)
        // The same Chicago day read as Tokyo would mislabel local times, so it is refused.
        let tokyo = try call(f, "timeline", ["day": "yesterday", "timezone": "Asia/Tokyo", "limit": 5, "cursor": cursor])
        XCTAssertNotNil(tokyo.error)
        // A forged cursor whose bounds are ordered but not one calendar day is refused.
        let forged = Data("day:\(try Clock.parse("2026-12-18T00:00:00.000-06:00")):\(try Clock.parse("2026-12-18T11:00:00.000-06:00"));\(try Clock.parse("2026-12-18T00:00:00.000-06:00"))|ev-first-ms".utf8).base64EncodedString()
        let forgedReply = try call(f, "timeline", ["day": "yesterday", "limit": 5, "cursor": forged])
        XCTAssertNotNil(forgedReply.error)
    }
}
