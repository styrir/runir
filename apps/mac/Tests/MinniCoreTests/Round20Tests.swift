import Foundation
import CSQLite
import XCTest
@testable import MinniCore

final class Round20Tests: XCTestCase {
    private let base: Int64 = 2_000_000_000_000

    private func put(_ store: EventStore, _ id: String, _ text: String, kind: String = "ocr",
                     title: String = "Window", after: Int64 = 0) throws -> CaptureInsertResult {
        let input = EventInput(id: id, ts: base + after, app: "Editor", bundleID: "dev.synthetic",
                               windowTitle: title, kind: kind, text: text)
        return try store.insertCapturedEventResult(input, content: captured(input))
    }

    func testOCRDeltaTitleAndKindIsolation() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let first = "stable alpha line\nstable beta line\nstable gamma line\nstable delta line"
        let changed = first + "\nnew message line"
        XCTAssertEqual(try put(store, "ocr-anchor", first), .insertedKeyframe(chars: first.count))
        XCTAssertEqual(try put(store, "ocr-delta", changed, after: 1_000), .insertedDelta(chars: 16))
        XCTAssertEqual(try store.event(id: "ocr-delta")?.text, "new message line")
        XCTAssertEqual(try put(store, "ax-anchor", first, kind: "ax", after: 2_000), .insertedKeyframe(chars: first.count))
        XCTAssertEqual(try put(store, "ocr-title", changed + "\nsecond message", title: "Other", after: 3_000),
                       .insertedKeyframe(chars: (changed + "\nsecond message").count))
        XCTAssertEqual(try store.event(id: "ocr-title")?.anchorId, nil)
        let separate = try EventStore(directory: temporaryBeforeConsent(self))
        XCTAssertEqual(try put(separate, "ax-other", first, kind: "ax", title: "Other", after: 4_000),
                       .insertedKeyframe(chars: first.count))
        XCTAssertEqual(try put(separate, "ocr-other", first, title: "Other", after: 5_000),
                       .insertedKeyframe(chars: first.count))
    }

    func testChainCostBoundaryAndTenMinuteCeilingWithoutSixtySecondTimer() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let stable = ["aaaaaaaaaa", "bbbbbbbbbb", "cccccccccc"]
        func screen(_ tail: Character) -> String { (stable + [String(repeating: String(tail), count: 10)]).joined(separator: "\n") }
        XCTAssertEqual(try put(store, "anchor", screen("d")), .insertedKeyframe(chars: 43))
        for (index, tail) in ["e", "f", "g", "h"].enumerated() {
            XCTAssertEqual(try put(store, "delta-\(index)", screen(Character(tail)), after: Int64(index + 1) * 70_000),
                           .insertedDelta(chars: 10))
        }
        XCTAssertEqual(try put(store, "cost-key", screen("i"), after: 350_000), .insertedKeyframe(chars: 43))
        XCTAssertEqual(try put(store, "timer-delta", screen("j"), after: 420_000), .insertedDelta(chars: 10))
        XCTAssertEqual(try put(store, "ceiling-key", screen("k"), after: 950_000), .insertedKeyframe(chars: 43))
    }

    func testOCRExactNoiseDigitsAndShortLines() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let baseText = "Transaction total $120 received\nstable context line one\nstable context line two\nshortab"
        XCTAssertTrue(try put(store, "anchor", baseText).didInsert)
        let noiseText = baseText.replacingOccurrences(of: "received", with: "receivcd")
        XCTAssertEqual(try put(store, "noise", noiseText, after: 1_000),
                       .insertedDelta(chars: "Transaction total $120 receivcd".count))
        XCTAssertEqual(try store.event(id: "noise")?.text, "Transaction total $120 receivcd")
        let digits = baseText.replacingOccurrences(of: "$120", with: "$125")
        XCTAssertEqual(try put(store, "digits", digits, after: 2_000), .insertedDelta(chars: 31))
        XCTAssertEqual(try store.event(id: "digits")?.text, "Transaction total $125 received")
        let short = baseText.replacingOccurrences(of: "shortab", with: "shortac")
        XCTAssertEqual(try put(store, "short", short, after: 3_000), .insertedDelta(chars: 7))
        XCTAssertEqual(try store.event(id: "short")?.text, "shortac")
        XCTAssertEqual(try put(store, "ax-anchor", baseText, kind: "ax", after: 4_000),
                       .insertedKeyframe(chars: baseText.count))
        XCTAssertEqual(try put(store, "ax-noise", baseText.replacingOccurrences(of: "received", with: "receivcd"),
                               kind: "ax", after: 5_000), .insertedDelta(chars: 31))
    }

    func testExactComparisonStoresEveryChangedLine() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let known = (0...400).map { "stable phrase number \($0) text" }
        XCTAssertTrue(try put(store, "anchor", known.joined(separator: "\n")).didInsert)
        var changed = known
        changed[400] = "stable phrase number 400 tezt"
        XCTAssertEqual(try put(store, "beyond-cap", changed.joined(separator: "\n"), after: 1_000),
                       .insertedDelta(chars: changed[400].count))
        XCTAssertEqual(try store.event(id: "beyond-cap")?.text, changed[400])
    }

    func testOCRDeltaIsSubsetOfGatedLinesAndCallerCannotTagFrame() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let first = "first stable line\nsecond stable line\nthird stable line\nfourth stable line"
        XCTAssertTrue(try put(store, "anchor", first).didInsert)
        let current = first + "\nnew unique message"
        XCTAssertTrue(try put(store, "delta", current, after: 1_000).didInsert)
        let delta = try XCTUnwrap(store.event(id: "delta"))
        XCTAssertTrue(Set(delta.text.split(separator: "\n")).isSubset(of: Set(current.split(separator: "\n"))))
        let gated = EventInput(id: "gated", ts: base + 2_000, app: "Editor", bundleID: "dev.synthetic",
                               windowTitle: "Window", kind: "ocr", text: current)
        var tagged = gated
        tagged.flags = ["delta"]
        XCTAssertThrowsError(try store.insertCapturedEventResult(tagged, content: captured(gated)))
    }

    func testLegacyUntaggedOCRRowIsAnchorWithoutMigration() throws {
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("minni.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "INSERT INTO events(id,ts_ms,app,bundle_id,window_title,url,kind,text,text_hash,source,flags,created_ms) VALUES('legacy',2000000000000,'Editor','dev.synthetic','Window',NULL,'ocr','old line one\nold line two\nold line three\nold line four','legacy-hash','minni','[]',2000000000000)"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try put(store, "delta", "old line one\nold line two\nold line three\nold line four\nnew line five", after: 1_000),
                       .insertedDelta(chars: 13))
        XCTAssertEqual(try store.event(id: "delta")?.anchorId, "legacy")
    }

    func testForgetAndPurgeDeleteOCRDeltas() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let first = "alpha stable line\nbeta stable line\ngamma stable line\ndelta stable line"
        XCTAssertTrue(try put(store, "anchor", first).didInsert)
        XCTAssertTrue(try put(store, "forgotten", first + "\nforgotten unique", after: 1_000).didInsert)
        try store.forgetRange(start: base + 1_000, end: base + 1_000)
        XCTAssertNil(try store.event(id: "forgotten"))
        XCTAssertTrue(try store.search("forgotten", includeRaw: true).isEmpty)
        XCTAssertTrue(try put(store, "expired", first + "\nexpired unique", after: 2_000).didInsert)
        try store.purge(now: base + 31 * 86_400_000)
        XCTAssertNil(try store.event(id: "expired"))
        XCTAssertTrue(try store.search("expired", includeRaw: true).isEmpty)
    }

    func testThumbnailCommitsBothFramedOutcomes() {
        let key = OCRChangeDetector.Key(pid: 7, windowKey: 10, title: "Chat", cropRects: nil,
                                        imageSize: CGSize(width: 100, height: 100))
        let pixels = [UInt8](repeating: 80, count: 64 * 40)
        for outcome: CaptureExitReason in [.insertedKeyframe, .insertedDelta] {
            var detector = OCRChangeDetector()
            detector.recordOutcome(key: key, thumbnail: pixels, insertion: outcome)
            XCTAssertTrue(detector.isUnchanged(key: key, thumbnail: pixels))
        }
    }

    func testAnchorIDInEventSearchTimelineAndMCPOnlyForDelta() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir)
        let first = "alpha stable line\nbeta stable line\ngamma stable line\ndelta stable line"
        XCTAssertTrue(try put(store, "anchor", first).didInsert)
        XCTAssertTrue(try put(store, "delta", first + "\nnew searchable line", after: 1_000).didInsert)
        XCTAssertNil(try store.event(id: "anchor")?.anchorId)
        XCTAssertEqual(try store.event(id: "delta")?.anchorId, "anchor")
        XCTAssertEqual(try store.search("searchable", includeRaw: true).first?.anchorId, "anchor")
        XCTAssertEqual(try store.timeline(start: base, end: base + 1_000, includeRaw: true).last?.anchorId, "anchor")
        let registry = try ConsumerRegistry(directory: dir)
        let (consumer, _) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
                                             local: true, termsNote: "Synthetic test", reviewBy: Clock.iso(base + 86_400_000))
        let handler = MCPHandler(store: store, registry: registry, config: MinniConfig())
        for (tool, args): (String, [String: Any]) in [
            ("get_events", ["ids": ["delta"]]),
            ("search", ["query": "searchable"]),
            ("timeline", ["start": Clock.iso(base), "end": Clock.iso(base + 1_000)])
        ] {
            let response = try handler.call(tool, args: args, consumer: consumer)
            let items = try XCTUnwrap(response["items"] as? [[String: Any]])
            XCTAssertTrue(items.contains { $0["anchorId"] as? String == "anchor" })
            XCTAssertFalse(items.contains { $0["id"] as? String == "anchor" && $0["anchorId"] != nil })
        }
    }

    func testPerfOCRFieldsAndCollapsedPredicateCounts() throws {
        let minute = PerfMinute(timestamp: Date(timeIntervalSince1970: 0), captures: 2,
                                axDurationsMs: [], ocrDurationsMs: [], cpuSeconds: 0,
                                predicateSupport: ["test.browser:supported": 3, "test.browser:error": 2],
                                insertedKeyframe: 1, insertedDelta: 1, deltaChars: 11, keyframeChars: 50,
                                insertedKeyframeOCR: 1, insertedDeltaOCR: 1, keyframeCharsOCR: 50, deltaCharsOCR: 11)
        XCTAssertTrue(minute.line.contains("inserted_keyframe_ocr=1 inserted_delta_ocr=1 keyframe_chars_ocr=50 delta_chars_ocr=11"))
        XCTAssertTrue(minute.line.contains("predicate_supported=test.browser:3"))
        XCTAssertTrue(minute.line.contains("predicate_error=test.browser:2"))
        XCTAssertFalse(minute.line.contains("predicate=test.browser"))
        let dir = try temporary(self)
        try PerfLog.append(minute, directory: dir)
        let summary = PerfLog.summary(directory: dir)
        XCTAssertTrue(summary.contains("OCR keyframes 1 / 50 chars · OCR deltas 1 / 11 chars"))
        XCTAssertTrue(summary.contains("test.browser:supported 3"))
        XCTAssertTrue(summary.contains("test.browser:error 2"))
    }
}
