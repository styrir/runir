import Foundation
import XCTest
@testable import MinniCore

final class Round17Tests: XCTestCase {
    private let base: Int64 = 2_000_000_000_000

    private func put(_ store: EventStore, _ id: String, _ text: String, at offset: Int64 = 0,
                     title: String = "Window", kind: String = "ax") throws -> CaptureInsertResult {
        let input = EventInput(id: id, ts: base + offset, app: "Editor", bundleID: "dev.synthetic",
                               windowTitle: title, kind: kind, text: text)
        return try store.insertCapturedEventResult(input, content: captured(input))
    }

    func testIdenticalReorderedDeltaAndFTS() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        XCTAssertEqual(try put(store, "a", "alpha\nbeta\ngamma\ndelta"), .insertedKeyframe(chars: 22))
        XCTAssertEqual(try put(store, "b", "alpha\nbeta\ngamma\ndelta", at: 1_000), .nearDuplicate)
        XCTAssertEqual(try put(store, "c", "delta\nalpha\ngamma\nbeta", at: 2_000), .nearDuplicate)
        XCTAssertEqual(try put(store, "d", " alpha \n beta\n gamma\n delta\n new   detail ", at: 3_000), .insertedDelta(chars: 10))
        XCTAssertEqual(try store.count("events"), 2)
        let delta = try XCTUnwrap(store.event(id: "d"))
        XCTAssertEqual(delta.text, "new detail")
        XCTAssertTrue(delta.flags.contains("delta"))
        XCTAssertEqual(try store.search("detail", includeRaw: true).map(\.id), ["d"])
        XCTAssertEqual(try store.timeline(start: base, end: base + 3_000, includeRaw: true).map(\.id), ["a", "d"])
    }

    func testThresholdTimeTitleAndRestart() throws {
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        XCTAssertEqual(try put(store, "a", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten"), .insertedKeyframe(chars: 48))
        XCTAssertEqual(try put(store, "b", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven", at: 1_000), .insertedDelta(chars: 6))
        let reopened = try EventStore(directory: dir)
        XCTAssertEqual(try put(reopened, "c", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve", at: 2_000), .insertedDelta(chars: 6))
        XCTAssertEqual(try put(reopened, "d", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen\nseventeen\neighteen", at: 3_000).didInsert, true)
        XCTAssertTrue(try XCTUnwrap(reopened.event(id: "d")).flags.contains("delta"))
        XCTAssertFalse(try XCTUnwrap(reopened.event(id: "d")).text.contains("one"))
        XCTAssertTrue(try put(reopened, "e", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen\nseventeen\neighteen\nnineteen", at: 64_000).didInsert)
        XCTAssertTrue(try XCTUnwrap(reopened.event(id: "e")).flags.contains("delta"))
        XCTAssertTrue(try put(reopened, "f", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen\nseventeen\neighteen\nnineteen\ntwenty", at: 65_000, title: "Other").didInsert)
        XCTAssertTrue(try XCTUnwrap(reopened.event(id: "f")).flags.contains("keyframe"))
        XCTAssertTrue(try put(reopened, "g", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen\nseventeen\neighteen\nnineteen", at: 66_000, title: "Window").didInsert)
        XCTAssertTrue(try XCTUnwrap(reopened.event(id: "g")).flags.contains("keyframe"))
    }

    func testDeltaBoundToGatedLinesAndOtherKindsUnaffected() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        _ = try put(store, "a", "base one\nbase two\nbase three\nbase four")
        _ = try put(store, "b", "base one\nbase two\nbase three\nbase four\nnew line", at: 1_000)
        let delta = try XCTUnwrap(store.event(id: "b"))
        XCTAssertTrue(Set(delta.text.split(separator: "\n").map(String.init)).isSubset(of: Set("base one\nbase two\nbase three\nbase four\nnew line".split(separator: "\n").map(String.init))))
        let gated = EventInput(id: "c", ts: base + 2_000, app: "Editor", bundleID: "dev.synthetic", windowTitle: "Window", kind: "ax", text: "base one\nbase two\nbase three\nbase four\nnew line")
        var tampered = gated
        tampered.text = "line not in gated text"
        tampered.flags = ["delta"]
        XCTAssertThrowsError(try store.insertCapturedEventResult(tampered, content: captured(gated)))
        XCTAssertNil(try store.event(id: "c"))
        XCTAssertEqual(try put(store, "clip", "clipboard text", at: 3_000, kind: "clipboard"), .inserted)
        XCTAssertFalse(try XCTUnwrap(store.event(id: "clip")).flags.contains("delta"))
    }

    func testMaskingPrecedesDeltaSelection() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        _ = try put(store, "a", "one\ntwo\nthree\nfour")
        XCTAssertEqual(try put(store, "b", "one\ntwo\nthree\nfour\nPASSWORD=hidden", at: 1_000),
                       .insertedDelta(chars: "[masked:secret-value]".count))
        XCTAssertEqual(try store.event(id: "b")?.text, "[masked:secret-value]")
    }

    func testPerfFields() {
        let minute = PerfMinute(timestamp: Date(timeIntervalSince1970: 0), captures: 2,
                                axDurationsMs: [], ocrDurationsMs: [], cpuSeconds: 0,
                                insertedKeyframe: 1, insertedDelta: 1, deltaChars: 10, keyframeChars: 100,
                                exitReasons: [.nearDuplicate: 2])
        XCTAssertTrue(minute.line.contains("reason_near_duplicate=2"))
        XCTAssertTrue(minute.line.contains("inserted_keyframe=1 inserted_delta=1 delta_chars=10 keyframe_chars=100"))
    }
}
