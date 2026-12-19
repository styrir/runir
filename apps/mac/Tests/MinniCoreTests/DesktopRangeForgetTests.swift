import CSQLite
import Foundation
import XCTest
@testable import MinniCore

final class DesktopRangeForgetTests: XCTestCase {
    private let rangeStart: Int64 = 1_797_415_800_000 // 2026-12-16T10:10:00Z
    private let rangeEnd: Int64 = 1_797_416_400_000   // 2026-12-16T10:20:00Z

    private func makeCaptured(_ input: EventInput, config: MinniConfig) throws -> CapturedContent {
        let gate = CaptureGate(config: config)
        let app = AppIdentity(bundleID: input.bundleID, name: input.app)
        let win = WindowMetadata(title: input.windowTitle, url: input.url, webAreaURLs: input.url.map { [$0] } ?? [])
        return try XCTUnwrap(gate.capture(app: app, window: win, read: { _ in input.text }))
    }

    private func jsonLine(_ obj: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: obj), as: UTF8.self)
    }

    private func postMCP(_ handler: MCPHandler, token: String?, bodyObject: Any) throws -> (status: Int, text: String) {
        var headers = ["content-type": "application/json"]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = try JSONSerialization.data(withJSONObject: bodyObject)
        let reply = handler.handle(path: "/mcp", method: "POST", headers: headers, body: body, peer: "127.0.0.1")
        return (reply.status, String(decoding: reply.body, as: UTF8.self))
    }

    /// TDD Slice 1: Range Forget removes targeted captured & imported events, overlapping and
    /// event-derived summaries, in-range conversation messages, and emptied conversations (including
    /// title/annotation metadata) from live tables, FTS5, WAL, disk pages, snapshots, and restore
    /// copies; preserves strict range boundaries and distinct local-only anchor/withheld controls;
    /// resists FTS5 rebuild and snapshot restore; and keeps `allSources: false` / `forgetLast` scoped.
    func testRangeForgetRemovesImportedSummariesMessagesConversationsControlledContributionsAndPreservesBoundaries() throws {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@example.test"]
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)

        func cap(_ id: String, ts: Int64, text: String, title: String, flags: [String] = []) throws {
            let input = EventInput(
                id: id, ts: ts, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: title, kind: "ax", text: text, source: "minni", flags: flags
            )
            XCTAssertTrue(try store.insertCapturedEvent(input, content: try makeCaptured(input, config: config)))
        }

        let needle = "zqxforgetneedle"

        // --- In-range targeted records (MUST be removed) ---
        try cap("ev-cap-in", ts: rangeStart + 10_000, text: "rfprobe \(needle) cap_in", title: "Cap In")

        // Distinct local-only anchor control INSIDE range, with an actual outside-range delta 10s later.
        let inAnchorBase = "InRange anchor base \(needle)\n" + String(repeating: "inanchorline ", count: 30)
        try cap("local-anchor-in", ts: rangeEnd - 5_000, text: inAnchorBase, title: "InRange Delta Window", flags: ["local-only"])
        try cap("ev-delta-after-forgotten-anchor", ts: rangeEnd + 5_000, text: inAnchorBase + "\nrfprobe delta_after_keep", title: "InRange Delta Window")
        XCTAssertEqual(try store.event(id: "ev-delta-after-forgotten-anchor", includeWithheld: true)?.anchorId, "local-anchor-in", "Precondition: delta must be anchored to local-anchor-in before Forget")

        // Imported events inside range (ordinary + local-only audio).
        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "ev-imp-in", ts: rangeStart + 30_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Imported In", kind: "ocr", text: "rfprobe \(needle) imp_in", source: "pieces-import"
        )))
        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "ev-audio-in", ts: rangeStart + 40_000, app: "Audio (Pieces)", bundleID: "",
            windowTitle: "", kind: "audio", text: "rfprobe \(needle) audio_in", source: "pieces-import", flags: ["audio", "local-only"]
        )))

        // Imported summaries: fully in-range, boundary-overlapping, withheld in-range, and out-of-range derived from ev-imp-in.
        try store.insertSummary(
            id: "sum-in", start: rangeStart + 10_000, end: rangeStart + 50_000,
            name: "Summary In \(needle)", text: "rfprobe \(needle) sum_in_body",
            apps: ["SynthBrowser"], eventIDs: ["ev-imp-in"]
        )
        try store.insertSummary(
            id: "sum-overlap-start", start: rangeStart - 30_000, end: rangeStart,
            name: "Overlap Start", text: "rfprobe \(needle) sum_overlap_start",
            apps: ["SynthBrowser"], eventIDs: []
        )
        try store.insertSummary(
            id: "sum-overlap-end", start: rangeEnd, end: rangeEnd + 30_000,
            name: "Overlap End", text: "rfprobe \(needle) sum_overlap_end",
            apps: ["SynthBrowser"], eventIDs: []
        )
        try store.insertSummary(
            id: "sum-withheld-in", start: rangeStart + 15_000, end: rangeStart + 25_000,
            name: "Withheld Sum", text: "rfprobe \(needle) sum_withheld_in",
            apps: ["SynthBrowser"], eventIDs: [], flags: ["local-only", "contains-excluded-source"]
        )
        try store.insertSummary(
            id: "sum-derived-outside", start: rangeEnd + 120_000, end: rangeEnd + 180_000,
            name: "Derived Outside", text: "rfprobe \(needle) sum_derived_outside",
            apps: ["SynthBrowser"], eventIDs: ["ev-imp-in"]
        )

        // Imported conversations & messages: fully in-range (including title & annotations) + cross-range boundaries.
        try store.insertConversation(
            id: "conv-in", name: "InRange Chat \(needle)", type: "chat",
            created: rangeStart + 5_000, updated: rangeStart + 45_000,
            annotations: ["annotation \(needle) conv_in"]
        )
        try store.insertMessage(id: "msg-in-1", conversationID: "conv-in", role: "user", created: rangeStart + 10_000, text: "rfprobe \(needle) msg_in_1", sentiment: nil)
        try store.insertMessage(id: "msg-in-2", conversationID: "conv-in", role: "assistant", created: rangeStart + 45_000, text: "rfprobe \(needle) msg_in_2", sentiment: nil, flags: ["local-only"])

        try store.insertConversation(
            id: "conv-cross", name: "Cross Range Chat", type: "chat",
            created: rangeStart - 60_000, updated: rangeEnd + 60_000, annotations: []
        )
        try store.insertMessage(id: "msg-cross-before", conversationID: "conv-cross", role: "user", created: rangeStart - 1, text: "rfprobe keep_cross_before", sentiment: nil)
        try store.insertMessage(id: "msg-cross-at-start", conversationID: "conv-cross", role: "user", created: rangeStart, text: "rfprobe \(needle) cross_at_start", sentiment: nil)
        try store.insertMessage(id: "msg-cross-mid", conversationID: "conv-cross", role: "assistant", created: rangeStart + 30_000, text: "rfprobe \(needle) cross_mid", sentiment: nil)
        try store.insertMessage(id: "msg-cross-at-end", conversationID: "conv-cross", role: "user", created: rangeEnd, text: "rfprobe \(needle) cross_at_end", sentiment: nil)
        try store.insertMessage(id: "msg-cross-after", conversationID: "conv-cross", role: "assistant", created: rangeEnd + 1, text: "rfprobe keep_cross_after", sentiment: nil)

        // --- Outside-range unaffected records (MUST be preserved) ---
        try cap("ev-cap-before", ts: rangeStart - 1, text: "rfprobe keep_cap_before", title: "Cap Before")
        try cap("ev-cap-after", ts: rangeEnd + 1, text: "rfprobe keep_cap_after", title: "Cap After")

        // Distinct local-only anchor control OUTSIDE range: preserved for local, STILL hidden on cloud search.
        let outAnchorBase = "OutRange anchor base\n" + String(repeating: "outanchorline ", count: 30)
        try cap("local-anchor-outside", ts: rangeStart - 90_000, text: outAnchorBase, title: "OutRange Delta Window", flags: ["local-only"])
        try cap("ev-delta-outside", ts: rangeStart - 89_000, text: outAnchorBase + "\nrfprobe keep_delta_outside", title: "OutRange Delta Window")

        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "ev-imp-before", ts: rangeStart - 1, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Imported Before", kind: "ocr", text: "rfprobe keep_imp_before", source: "pieces-import"
        )))
        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "ev-imp-after", ts: rangeEnd + 1, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Imported After", kind: "ocr", text: "rfprobe keep_imp_after", source: "pieces-import"
        )))
        try store.insertSummary(
            id: "sum-before", start: rangeStart - 120_000, end: rangeStart - 1,
            name: "Summary Before", text: "rfprobe keep_sum_before",
            apps: ["SynthBrowser"], eventIDs: ["ev-imp-before"]
        )
        try store.insertSummary(
            id: "sum-after", start: rangeEnd + 1, end: rangeEnd + 120_000,
            name: "Summary After", text: "rfprobe keep_sum_after",
            apps: ["SynthBrowser"], eventIDs: ["ev-imp-after"]
        )
        try store.insertSummary(
            id: "sum-withheld-outside", start: rangeEnd + 10_000, end: rangeEnd + 20_000,
            name: "Withheld Outside", text: "rfprobe keep_withheld_outside",
            apps: ["SynthBrowser"], eventIDs: [], flags: ["local-only"]
        )
        try store.insertConversation(
            id: "conv-outside", name: "Outside Chat", type: "chat",
            created: rangeEnd + 10_000, updated: rangeEnd + 20_000, annotations: []
        )
        try store.insertMessage(id: "msg-outside", conversationID: "conv-outside", role: "user", created: rangeEnd + 15_000, text: "rfprobe keep_msg_outside", sentiment: nil)

        // Create a pre-Forget snapshot AND a pre-restore copy so Forget must clean both.
        let snapBefore = try store.snapshotNow()
        let copyDir = dir.appendingPathComponent("pre-restore-seed", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: false)
        try FileManager.default.copyItem(
            at: dir.appendingPathComponent("snapshots/\(snapBefore.name)"),
            to: copyDir.appendingPathComponent("minni.sqlite")
        )
        XCTAssertFalse(try ForgetLab.count(needle, under: dir).isEmpty, "Seeded needle must exist on disk before Forget")

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudTok) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Cloud", reviewBy: review)
        let (_, localTok) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Local", reviewBy: review)
        let handler = MCPHandler(store: store, registry: registry)

        // Execute existing owner range Forget operation.
        let removedEvents = try store.forgetRange(start: rangeStart, end: rangeEnd)
        XCTAssertEqual(removedEvents, 4, "Should remove ev-cap-in, local-anchor-in, ev-imp-in, ev-audio-in")

        // 1. Direct DB & MCP readbacks: every targeted record is gone, every outside record survives.
        for goneID in ["ev-cap-in", "local-anchor-in", "ev-imp-in", "ev-audio-in", "sum-in", "sum-overlap-start", "sum-overlap-end", "sum-withheld-in", "sum-derived-outside", "msg-in-1", "msg-in-2", "msg-cross-at-start", "msg-cross-mid", "msg-cross-at-end"] {
            XCTAssertNil(try store.item(id: goneID), "Targeted item \(goneID) must be removed")
        }
        for keptID in ["ev-cap-before", "ev-cap-after", "local-anchor-outside", "ev-delta-outside", "ev-delta-after-forgotten-anchor", "ev-imp-before", "ev-imp-after", "sum-before", "sum-after", "sum-withheld-outside", "msg-cross-before", "msg-cross-after", "msg-outside"] {
            XCTAssertNotNil(try store.item(id: keptID), "Unaffected item \(keptID) must be preserved")
        }
        XCTAssertEqual(try store.count("conversations"), 2, "conv-in must be removed while conv-cross and conv-outside survive")

        // MCP search (local & cloud) must return zero forgotten needles or forgotten IDs.
        let localSearch = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "rfprobe", "limit": 50]]])
        XCTAssertEqual(localSearch.status, 200)
        XCTAssertFalse(localSearch.text.contains(needle), "Local search must not return any forgotten needle")
        XCTAssertFalse(localSearch.text.contains("local-anchor-in"), "Forgotten local-only anchor ID must never appear")
        XCTAssertTrue(localSearch.text.contains("keep_sum_before"))
        XCTAssertTrue(localSearch.text.contains("keep_sum_after"))
        XCTAssertTrue(localSearch.text.contains("keep_cross_before"))
        XCTAssertTrue(localSearch.text.contains("keep_cross_after"))
        XCTAssertTrue(localSearch.text.contains("keep_withheld_outside"))

        let cloudSearch = try postMCP(handler, token: cloudTok, bodyObject: ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "rfprobe", "limit": 50]]])
        XCTAssertEqual(cloudSearch.status, 200)
        XCTAssertFalse(cloudSearch.text.contains(needle))
        XCTAssertFalse(cloudSearch.text.contains("local-anchor-in"))
        XCTAssertFalse(cloudSearch.text.contains("local-anchor-outside"), "Surviving local-only anchor ID must remain hidden from cloud search")
        XCTAssertFalse(cloudSearch.text.contains("keep_withheld_outside"), "Surviving withheld summary must remain hidden from cloud search")
        XCTAssertTrue(cloudSearch.text.contains("keep_delta_outside"))
        XCTAssertTrue(cloudSearch.text.contains("keep_sum_before"))

        // Cross-range conversation preserves ONLY outside messages; fully-forgotten conversation returns empty.
        let convInReply = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_conversation", "arguments": ["id": "conv-in"]]])
        XCTAssertEqual(convInReply.status, 200)
        XCTAssertFalse(convInReply.text.contains("msg-in-1"))
        XCTAssertFalse(convInReply.text.contains("msg-in-2"))
        XCTAssertFalse(convInReply.text.contains(needle))

        let convCrossReply = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "get_conversation", "arguments": ["id": "conv-cross"]]])
        XCTAssertEqual(convCrossReply.status, 200)
        XCTAssertTrue(convCrossReply.text.contains("msg-cross-before"))
        XCTAssertTrue(convCrossReply.text.contains("msg-cross-after"))
        XCTAssertFalse(convCrossReply.text.contains("msg-cross-at-start"))
        XCTAssertFalse(convCrossReply.text.contains("msg-cross-mid"))
        XCTAssertFalse(convCrossReply.text.contains("msg-cross-at-end"))

        // 2. Raw on-disk byte scan across minni.sqlite, WAL, snapshots, and restore copies: ZERO trace of needle!
        XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:], "No raw disk bytes of forgotten text/title/annotations may survive in DB, WAL, snapshots, or restore copies")
        XCTAssertNil(try soundness(dir.appendingPathComponent("minni.sqlite")))
        XCTAssertNil(try soundness(copyDir.appendingPathComponent("minni.sqlite")))

        // 3. FTS5 rebuild cannot resurrect any forgotten record.
        do {
            let conn = try StoreConnection(dir.appendingPathComponent("minni.sqlite"))
            try conn.exec("INSERT INTO events_fts(events_fts) VALUES('rebuild'); INSERT INTO summaries_fts(summaries_fts) VALUES('rebuild'); INSERT INTO messages_fts(messages_fts) VALUES('rebuild');")
        }
        XCTAssertTrue(try store.search(needle, includeRaw: true).isEmpty, "FTS5 rebuild must not resurrect forgotten records")

        // 4. `allSources: false` / `forgetLast` still preserves unrelated imported rows while removing controlled summary derived from forgotten minni event.
        try cap("ev-minni-last", ts: rangeEnd + 200_000, text: "minnilastprobe", title: "Last Minni")
        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "ev-imp-last", ts: rangeEnd + 200_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
            windowTitle: "Last Imp", kind: "ocr", text: "implastprobe", source: "pieces-import"
        )))
        try store.insertSummary(
            id: "sum-from-minni-last", start: rangeEnd + 250_000, end: rangeEnd + 260_000,
            name: "Derived from Minni", text: "derivedfromminni", apps: ["SynthBrowser"], eventIDs: ["ev-minni-last"]
        )
        try store.forgetLast(minutes: 1, now: rangeEnd + 210_000)
        XCTAssertNil(try store.item(id: "ev-minni-last"))
        XCTAssertNil(try store.item(id: "sum-from-minni-last"), "Controlled summary referencing forgotten minni event must be removed")
        XCTAssertNotNil(try store.item(id: "ev-imp-last"), "forgetLast (allSources: false) must preserve unrelated pieces-import event")
    }

    /// TDD Slice 2: Re-importing the same or overlapping Pieces export after range Forget,
    /// store restart, and snapshot restore must NEVER resurrect forgotten events, summaries
    /// (including out-of-range summaries derived from forgotten events), messages, or emptied
    /// conversations, while still importing unaffected outside-range records and allowing live captures.
    func testReimportAfterRangeForgetRestartAndSnapshotRestoreNeverResurrectsForgottenRecords() throws {
        let dir = try temporary(self)
        let export = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let needle = "zqxreimportneedle"

        let eventsLines = [
            try jsonLine(["id": "ev-imp-before", "created": "2026-12-16T10:05:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "Before", "text": "reimp keep_before"]),
            try jsonLine(["id": "ev-imp-in", "created": "2026-12-16T10:12:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "In", "text": "reimp \(needle) imp_in"]),
            try jsonLine(["id": "ev-audio-in", "created": "2026-12-16T10:14:00.000Z", "kind": "native_audio", "audio": "reimp \(needle) audio_in"]),
            try jsonLine(["id": "ev-imp-after", "created": "2026-12-16T10:25:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "After", "text": "reimp keep_after"]),
        ]
        try (eventsLines.joined(separator: "\n") + "\n").write(to: export.appendingPathComponent("workstream_events.jsonl"), atomically: true, encoding: .utf8)

        let summariesLines = [
            try jsonLine(["id": "sum-before", "name": "Sum Before", "created": "2026-12-16T10:01:00.000Z", "updated": "2026-12-16T10:05:00.000Z", "event_ids": ["ev-imp-before"], "summary_text": "reimp keep_sum_before"]),
            try jsonLine(["id": "sum-in", "name": "Sum In \(needle)", "created": "2026-12-16T10:11:00.000Z", "updated": "2026-12-16T10:15:00.000Z", "event_ids": ["ev-imp-in"], "summary_text": "reimp \(needle) sum_in"]),
            try jsonLine(["id": "sum-overlap", "name": "Sum Overlap", "created": "2026-12-16T10:08:00.000Z", "updated": "2026-12-16T10:10:00.000Z", "event_ids": [], "summary_text": "reimp \(needle) sum_overlap"]),
            try jsonLine(["id": "sum-derived-outside", "name": "Sum Derived Outside", "created": "2026-12-16T10:24:00.000Z", "updated": "2026-12-16T10:26:00.000Z", "event_ids": ["ev-imp-in"], "summary_text": "reimp \(needle) sum_derived_outside"]),
            try jsonLine(["id": "sum-after", "name": "Sum After", "created": "2026-12-16T10:24:00.000Z", "updated": "2026-12-16T10:28:00.000Z", "event_ids": ["ev-imp-after"], "summary_text": "reimp keep_sum_after"]),
        ]
        try (summariesLines.joined(separator: "\n") + "\n").write(to: export.appendingPathComponent("workstream_summaries.jsonl"), atomically: true, encoding: .utf8)

        let conversations: [[String: Any]] = [
            [
                "id": "conv-in", "name": "Conv In \(needle)", "type": "chat",
                "created": "2026-12-16T10:11:00.000Z", "updated": "2026-12-16T10:18:00.000Z",
                "annotation_texts": ["ann \(needle)"],
                "messages": [
                    ["id": "msg-in-1", "role": "user", "created": "2026-12-16T10:12:00.000Z", "text": "reimp \(needle) msg_in_1"],
                ],
            ],
            [
                "id": "conv-cross", "name": "Conv Cross", "type": "chat",
                "created": "2026-12-16T10:05:00.000Z", "updated": "2026-12-16T10:25:00.000Z",
                "annotation_texts": [],
                "messages": [
                    ["id": "msg-cross-before", "role": "user", "created": "2026-12-16T10:09:59.000Z", "text": "reimp keep_cross_before"],
                    ["id": "msg-cross-in", "role": "assistant", "created": "2026-12-16T10:15:00.000Z", "text": "reimp \(needle) msg_cross_in"],
                    ["id": "msg-cross-after", "role": "user", "created": "2026-12-16T10:20:01.000Z", "text": "reimp keep_cross_after"],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: conversations).write(to: export.appendingPathComponent("conversations.json"))

        let snapName: String
        do {
            let store = try EventStore(directory: dir)
            let first = try PiecesImporter.run(directory: export, store: store, config: config)
            XCTAssertEqual(first.events, 4)
            XCTAssertEqual(first.summaries, 5)
            XCTAssertEqual(first.conversations, 2)
            XCTAssertEqual(first.messages, 4)

            _ = try store.snapshotNow()
            XCTAssertEqual(try store.forgetRange(start: rangeStart, end: rangeEnd), 2)
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:])
            snapName = try XCTUnwrap(try store.snapshots().first?.name)
        }

        // Restart store & re-import the exact same export plus a brand-new outside-range event.
        do {
            let reopened = try EventStore(directory: dir)
            let extraLine = try jsonLine(["id": "ev-imp-new-outside", "created": "2026-12-16T10:30:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "New Outside", "text": "reimp new_outside_allowed"])
            let existingEvents = try String(contentsOf: export.appendingPathComponent("workstream_events.jsonl"), encoding: .utf8)
            try (existingEvents + extraLine + "\n").write(to: export.appendingPathComponent("workstream_events.jsonl"), atomically: true, encoding: .utf8)

            let reimport = try PiecesImporter.run(directory: export, store: reopened, config: config)
            XCTAssertEqual(reimport.events, 1, "Only brand-new outside-range event may import")
            XCTAssertEqual(reimport.summaries, 0, "Forgotten summaries must not resurrect on re-import")
            XCTAssertEqual(reimport.conversations, 0, "Forgotten conv-in must not resurrect on re-import")
            XCTAssertEqual(reimport.messages, 0, "Forgotten messages must not resurrect on re-import")
            XCTAssertGreaterThan(reimport.dropped["forgotten", default: 0], 0)

            for goneID in ["ev-imp-in", "ev-audio-in", "sum-in", "sum-overlap", "sum-derived-outside", "msg-in-1", "msg-cross-in"] {
                XCTAssertNil(try reopened.item(id: goneID), "\(goneID) resurrected after re-import")
            }
            XCTAssertEqual(try reopened.count("conversations"), 1, "Only conv-cross should exist (conv-in must not resurrect)")
            XCTAssertNotNil(try reopened.item(id: "ev-imp-new-outside"))
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:], "Zero needle bytes may reappear on disk after re-import")

            // Direct store import APIs must also refuse forgotten timestamps while live minni captures still work.
            XCTAssertFalse(try reopened.insertImportedEvent(EventInput(
                id: "ev-direct-in", ts: rangeStart + 5_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: "Direct", kind: "ocr", text: "reimp \(needle) direct", source: "pieces-import"
            )))
            try reopened.insertSummary(id: "sum-direct-in", start: rangeStart, end: rangeStart + 1_000, name: "Direct", text: "reimp \(needle)", apps: [], eventIDs: [])
            try reopened.insertMessage(id: "msg-direct-in", conversationID: "conv-cross", role: "user", created: rangeStart + 5_000, text: "reimp \(needle)", sentiment: nil)
            XCTAssertNil(try reopened.item(id: "ev-direct-in"))
            XCTAssertNil(try reopened.item(id: "sum-direct-in"))
            XCTAssertNil(try reopened.item(id: "msg-direct-in"))

            let liveCap = EventInput(id: "ev-live-after", ts: rangeStart + 5_000, app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "Live", kind: "ax", text: "fresh live capture", source: "minni")
            XCTAssertTrue(try reopened.insertCapturedEvent(liveCap, content: try makeCaptured(liveCap, config: config)), "Live minni capture must remain allowed")
        }

        // Restoring the post-Forget snapshot must ALSO preserve forgotten_ranges and block re-import.
        try SnapshotRestore.restore(snapName, directory: dir)
        do {
            let restored = try EventStore(directory: dir)
            let afterRestore = try PiecesImporter.run(directory: export, store: restored, config: config)
            XCTAssertEqual(afterRestore.summaries, 0)
            XCTAssertEqual(afterRestore.messages, 0)
            XCTAssertEqual(afterRestore.conversations, 0)
            for goneID in ["ev-imp-in", "ev-audio-in", "sum-in", "sum-overlap", "sum-derived-outside", "msg-in-1", "msg-cross-in"] {
                XCTAssertNil(try restored.item(id: goneID), "\(goneID) resurrected after snapshot restore + re-import")
            }
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:])
        }
    }

    /// Slice 3: Authorization boundaries (no MCP Forget tool, read-only refusal), in-flight MCP
    /// read refusal during interrupted range Forget deletion, stale cursor invalidation, and
    /// real fresh-process SIGKILL interruption + fresh-process retry across imported records.
    func testAuthorizationInFlightRefusalCursorInvalidationAndFreshProcessInterruptionRetry() throws {
        let dir = try temporary(self)
        let export = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let needle = "zqxcrashneedle"
        try ([
            try jsonLine(["id": "ev-crash-before", "created": "2026-12-16T10:05:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "Before", "text": "crashprobe keep_before"]),
            try jsonLine(["id": "ev-crash-in", "created": "2026-12-16T10:12:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "In", "text": "crashprobe \(needle) ev_in"]),
            try jsonLine(["id": "ev-crash-after", "created": "2026-12-16T10:25:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "After", "text": "crashprobe keep_after"]),
        ].joined(separator: "\n") + "\n").write(to: export.appendingPathComponent("workstream_events.jsonl"), atomically: true, encoding: .utf8)
        try ([
            try jsonLine(["id": "sum-crash-in", "name": "Crash Sum \(needle)", "created": "2026-12-16T10:11:00.000Z", "updated": "2026-12-16T10:15:00.000Z", "event_ids": ["ev-crash-in"], "summary_text": "crashprobe \(needle) sum_in"]),
            try jsonLine(["id": "sum-crash-after", "name": "Crash Sum After", "created": "2026-12-16T10:24:00.000Z", "updated": "2026-12-16T10:28:00.000Z", "event_ids": ["ev-crash-after"], "summary_text": "crashprobe keep_sum_after"]),
        ].joined(separator: "\n") + "\n").write(to: export.appendingPathComponent("workstream_summaries.jsonl"), atomically: true, encoding: .utf8)
        let convs: [[String: Any]] = [
            [
                "id": "conv-crash-in", "name": "Crash In \(needle)", "type": "chat",
                "created": "2026-12-16T10:11:00.000Z", "updated": "2026-12-16T10:16:00.000Z",
                "annotation_texts": ["ann \(needle)"],
                "messages": [
                    ["id": "msg-crash-in", "role": "user", "created": "2026-12-16T10:13:00.000Z", "text": "crashprobe \(needle) msg_in"],
                ],
            ],
            [
                "id": "conv-crash-cross", "name": "Crash Cross", "type": "chat",
                "created": "2026-12-16T10:05:00.000Z", "updated": "2026-12-16T10:25:00.000Z",
                "annotation_texts": [],
                "messages": [
                    ["id": "msg-crash-before", "role": "user", "created": "2026-12-16T10:09:00.000Z", "text": "crashprobe keep_msg_before"],
                    ["id": "msg-crash-mid", "role": "assistant", "created": "2026-12-16T10:14:00.000Z", "text": "crashprobe \(needle) msg_mid"],
                    ["id": "msg-crash-after", "role": "user", "created": "2026-12-16T10:21:00.000Z", "text": "crashprobe keep_msg_after"],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: convs).write(to: export.appendingPathComponent("conversations.json"))

        let snapName: String
        let localTok: String
        let cloudTok: String
        let preForgetSearchCursor: String
        let preForgetConvCursor: String
        do {
            let store = try EventStore(directory: dir)
            _ = try PiecesImporter.run(directory: export, store: store, config: config)
            snapName = try store.snapshotNow().name
            let registry = try ConsumerRegistry(directory: dir)
            let review = Clock.iso(Clock.milliseconds() + 86_400_000)
            (_, localTok) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Local", reviewBy: review)
            (_, cloudTok) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Cloud", reviewBy: review)
            let handler = MCPHandler(store: store, registry: registry)

            // 1. Authorization: MCP exposes NO Forget tool; calling forget / forget_range fails with -32602; unauth returns 401.
            let toolsReply = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": [:]])
            XCTAssertEqual(toolsReply.status, 200)
            XCTAssertFalse(toolsReply.text.contains("forget"), "No model-facing Forget tool may exist on MCP")
            for badTool in ["forget", "forget_range"] {
                let denied = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": badTool, "arguments": [:]]])
                XCTAssertEqual(denied.status, 200)
                XCTAssertTrue(denied.text.contains("Unknown tool"), "\(badTool) must be rejected as Unknown tool")
            }
            let unauth = try postMCP(handler, token: nil, bodyObject: ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "crashprobe"]]])
            XCTAssertEqual(unauth.status, 401)

            // Capture pre-Forget cursors to verify invalidation after Forget.
            let preSearch = try handler.call("search", args: ["query": "crashprobe", "limit": 1], consumer: try XCTUnwrap(try registry.authenticate(localTok)))
            preForgetSearchCursor = try XCTUnwrap(preSearch["nextCursor"] as? String)
            let preConv = try handler.call("get_conversation", args: ["id": "conv-crash-cross", "limit": 1], consumer: try XCTUnwrap(try registry.authenticate(localTok)))
            preForgetConvCursor = try XCTUnwrap(preConv["nextCursor"] as? String)
        }

        // Read-only EventStore must refuse forgetRange.
        try EventStore.reading(directory: dir) { ro in
            XCTAssertThrowsError(try ro.forgetRange(start: rangeStart, end: rangeEnd))
        }

        // 2. Real fresh-process SIGKILL interruption at "record" step (mid-deletion window):
        //    In-flight MCP reads & snapshot restore MUST refuse with zero leaked needle!
        let killAtRecord = try Helper(["forget-range", dir.path, "\(rangeStart)", "\(rangeEnd)", "step", "record", "1"]).finish()
        XCTAssertTrue(killAtRecord.wasKilled, "store-helper must die via SIGKILL at record step")
        XCTAssertEqual(EventStore.noticeSize(in: dir), 0, "capture-forget notice must signal in-flight deletion")
        XCTAssertThrowsError(try SnapshotRestore.restore(snapName, directory: dir)) { XCTAssertTrue("\($0)".contains("not finished")) }

        // While deletion is pending (open read-only snapshot directly without starting background upkeep),
        // MCP read-only inspection must fail closed and leak zero forgotten text.
        XCTAssertThrowsError(try EventStore.reading(directory: dir) { try $0.search(needle, includeRaw: true) })
        XCTAssertThrowsError(try ReadOnlyStore.withConnection(directory: dir) { _ in }) { XCTAssertEqual($0 as? CaptureReadError, .finishingForget) }

        // 3. Kill again at "merge" step in a fresh process, then complete via fresh-process retry!
        let killAtMerge = try Helper(["forget-range", dir.path, "\(rangeStart)", "\(rangeEnd)", "step", "merge", "1"]).finish()
        XCTAssertTrue(killAtMerge.wasKilled, "store-helper must die via SIGKILL at merge step")
        let retryFresh = try Helper(["forget-range", dir.path, "\(rangeStart)", "\(rangeEnd)"]).finish()
        XCTAssertFalse(retryFresh.wasKilled, "Fresh-process retry must exit cleanly")
        XCTAssertEqual(retryFresh.numbers.count, 3, "Fresh-process retry must print completion summary")

        // Verify zero surviving bytes on disk, sound DB, invalidated cursors, intact outside rows, and blocked re-import.
        XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:], "Fresh-process retry after SIGKILL must leave zero forgotten bytes on disk")
        XCTAssertNil(try soundness(dir.appendingPathComponent("minni.sqlite")))

        let reopened = try EventStore(directory: dir)
        try waitUntilFinished(reopened)
        let registry = try ConsumerRegistry(directory: dir)
        let handler = MCPHandler(store: reopened, registry: registry)

        let postSearchCursor = try postMCP(handler, token: localTok, bodyObject: ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "crashprobe", "cursor": preForgetSearchCursor]]])
        XCTAssertEqual(postSearchCursor.status, 200)
        XCTAssertFalse(postSearchCursor.text.contains(needle), "Pre-Forget search cursor must never return forgotten items")

        let postConvCursor = try postMCP(handler, token: cloudTok, bodyObject: ["jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": ["name": "get_conversation", "arguments": ["id": "conv-crash-cross", "cursor": preForgetConvCursor]]])
        XCTAssertEqual(postConvCursor.status, 200)
        XCTAssertFalse(postConvCursor.text.contains(needle), "Pre-Forget conversation cursor must never return forgotten messages")
        XCTAssertTrue(postConvCursor.text.contains("msg-crash-after"), "Outside-range message must remain accessible via cursor")

        // Re-import after crash-interrupted + retried Forget must STILL be blocked by persisted forgotten_ranges!
        let reimport = try PiecesImporter.run(directory: export, store: reopened, config: config)
        XCTAssertEqual(reimport.events, 0)
        XCTAssertEqual(reimport.summaries, 0)
        XCTAssertEqual(reimport.conversations, 0)
        XCTAssertEqual(reimport.messages, 0)
        XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:])
    }

    /// TDD Slice 5 (review-driven hardening):
    /// 1) Partial re-import (summaries only), post-exclusion re-import (app denied in config), and direct
    ///    `insertSummary` referencing a forgotten event ID must NOT resurrect out-of-range derived summaries.
    /// 2) Emptied conversations with non-overlapping metadata timestamps and inverted timestamps (`updated < created`)
    ///    are removed on Forget and blocked on re-import.
    /// 3) Cross-range conversation `annotation_texts` is scrubbed on Forget and not resurrected on re-import.
    /// 4) Read-only `EventStore.reading` throws on `insertImportedEvent`/`insertSummary`/`insertMessage` even for forgotten ranges.
    /// 5) Zero-event range (summaries + messages only) and exact `rangeStart`/`rangeEnd` boundary events work cleanly.
    /// 6) Live `MCPHandler` `/mcp` refuses in-flight reads while `snapshot.lock` holds an interrupted `record`-step Forget.
    func testReviewHardeningDerivedHashPartialReimportNonOverlappingConvAnnotationsReadOnlyAndInFlightMCP() throws {
        let dir = try temporary(self)
        let export = try temporary(self)
        let partialExport = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let needle = "zqxslicefive"

        // Export with exact start/end boundary events, non-overlapping-metadata emptied conv, inverted-ts summary/conv, and cross-range annotations.
        try ([
            try jsonLine(["id": "ev-at-start", "created": "2026-12-16T10:10:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "AtStart", "text": "s5 \(needle) at_start"]),
            try jsonLine(["id": "ev-at-end", "created": "2026-12-16T10:20:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "AtEnd", "text": "s5 \(needle) at_end"]),
            try jsonLine(["id": "ev-outside", "created": "2026-12-16T10:25:00.000Z", "kind": "native_ocr", "app": "SynthBrowser", "bundle_id": "dev.synth.browser", "window_title": "Outside", "text": "s5 keep_outside"]),
        ].joined(separator: "\n") + "\n").write(to: export.appendingPathComponent("workstream_events.jsonl"), atomically: true, encoding: .utf8)

        let derivedOutsideSummaryLine = try jsonLine([
            "id": "sum-derived-out", "name": "Derived Out",
            "created": "2026-12-16T10:30:00.000Z", "updated": "2026-12-16T10:35:00.000Z",
            "event_ids": ["ev-at-start"], "summary_text": "s5 \(needle) derived_out",
        ])
        let invertedSummaryLine = try jsonLine([
            "id": "sum-inverted", "name": "Inverted Sum",
            "created": "2026-12-16T10:18:00.000Z", "updated": "2026-12-16T10:12:00.000Z",
            "event_ids": [], "summary_text": "s5 \(needle) inverted_sum",
        ])
        try ([derivedOutsideSummaryLine, invertedSummaryLine].joined(separator: "\n") + "\n")
            .write(to: export.appendingPathComponent("workstream_summaries.jsonl"), atomically: true, encoding: .utf8)

        let convs: [[String: Any]] = [
            // Metadata timestamps strictly BEFORE rangeStart, but ONLY message is INSIDE range!
            [
                "id": "conv-meta-before", "name": "MetaBefore \(needle)", "type": "chat",
                "created": "2026-12-16T10:01:00.000Z", "updated": "2026-12-16T10:02:00.000Z",
                "annotation_texts": ["meta-before-ann \(needle)"],
                "messages": [
                    ["id": "msg-meta-in", "role": "user", "created": "2026-12-16T10:15:00.000Z", "text": "s5 \(needle) meta_in"],
                ],
            ],
            // Inverted conversation timestamps (updated < created) with message inside range.
            [
                "id": "conv-inverted", "name": "InvertedConv \(needle)", "type": "chat",
                "created": "2026-12-16T10:18:00.000Z", "updated": "2026-12-16T10:11:00.000Z",
                "annotation_texts": [],
                "messages": [],
            ],
            // Cross-range conversation carrying controlled annotation_texts needle.
            [
                "id": "conv-cross-ann", "name": "CrossAnn", "type": "chat",
                "created": "2026-12-16T10:05:00.000Z", "updated": "2026-12-16T10:25:00.000Z",
                "annotation_texts": ["cross-summary-ann \(needle)"],
                "messages": [
                    ["id": "msg-ca-before", "role": "user", "created": "2026-12-16T10:05:00.000Z", "text": "s5 keep_ca_before"],
                    ["id": "msg-ca-in", "role": "assistant", "created": "2026-12-16T10:15:00.000Z", "text": "s5 \(needle) ca_in"],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: convs).write(to: export.appendingPathComponent("conversations.json"))

        // Partial export with EMPTY workstream_events.jsonl and ONLY the derived-outside summary.
        try Data().write(to: partialExport.appendingPathComponent("workstream_events.jsonl"))
        try (derivedOutsideSummaryLine + "\n").write(to: partialExport.appendingPathComponent("workstream_summaries.jsonl"), atomically: true, encoding: .utf8)

        do {
            let store = try EventStore(directory: dir)
            let imported = try PiecesImporter.run(directory: export, store: store, config: config)
            XCTAssertEqual(imported.events, 3)
            XCTAssertEqual(imported.summaries, 2)
            XCTAssertEqual(imported.conversations, 3)
            XCTAssertEqual(imported.messages, 3)

            // Forget [rangeStart, rangeEnd].
            XCTAssertEqual(try store.forgetRange(start: rangeStart, end: rangeEnd), 2, "Must remove exact boundary events ev-at-start & ev-at-end")
            XCTAssertNil(try store.item(id: "ev-at-start"))
            XCTAssertNil(try store.item(id: "ev-at-end"))
            XCTAssertNotNil(try store.item(id: "ev-outside"))
            XCTAssertNil(try store.item(id: "sum-derived-out"))
            XCTAssertNil(try store.item(id: "sum-inverted"), "Inverted-timestamp summary overlapping range must be removed")
            XCTAssertNil(try store.item(id: "msg-meta-in"))
            XCTAssertEqual(try store.count("conversations"), 1, "conv-meta-before and conv-inverted must be deleted; only conv-cross-ann survives")
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:], "Zero needle bytes (including conv-meta-before title & conv-cross-ann annotation_texts) may remain on disk")

            // 1a. Partial re-import (no events file entry for ev-at-start) must NOT resurrect sum-derived-out!
            let partialReimport = try PiecesImporter.run(directory: partialExport, store: store, config: config)
            XCTAssertEqual(partialReimport.summaries, 0, "Partial re-import must not resurrect sum-derived-out")
            XCTAssertNil(try store.item(id: "sum-derived-out"))

            // 1b. Post-exclusion re-import (deny dev.synth.browser in config) must NOT resurrect sum-derived-out, conv-meta-before, or conv-cross-ann annotations!
            var deniedConfig = config
            deniedConfig.appDecisions = [
                "dev.synth.browser": AppDecision(decision: .deny, name: "SynthBrowser", decidedAt: 2, source: .prompt),
            ]
            let deniedReimport = try PiecesImporter.run(directory: export, store: store, config: deniedConfig)
            XCTAssertEqual(deniedReimport.summaries, 0, "Post-exclusion re-import must not resurrect sum-derived-out")
            XCTAssertEqual(deniedReimport.conversations, 0, "Post-exclusion re-import must not resurrect conv-meta-before or conv-inverted")
            XCTAssertEqual(deniedReimport.messages, 0)
            XCTAssertNil(try store.item(id: "sum-derived-out"))
            XCTAssertEqual(try store.count("conversations"), 1)
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:])

            // 1c. Direct insertSummary referencing forgotten event ID must NOT resurrect!
            try store.insertSummary(
                id: "sum-direct-derived", start: rangeEnd + 600_000, end: rangeEnd + 700_000,
                name: "Direct Derived", text: "s5 \(needle) direct_derived", apps: [], eventIDs: ["ev-at-start"]
            )
            XCTAssertNil(try store.item(id: "sum-direct-derived"), "Direct insertSummary referencing forgotten event ID must be blocked")

            // 5. Zero-event range (ONLY imported summary & message in [rangeEnd + 1_000_000, rangeEnd + 1_060_000], zero events).
            let zStart = rangeEnd + 1_000_000, zEnd = rangeEnd + 1_060_000
            try store.insertSummary(id: "sum-zero-ev", start: zStart + 1_000, end: zStart + 2_000, name: "ZeroEv", text: "zeroev \(needle)", apps: [], eventIDs: [])
            try store.insertConversation(id: "conv-zero-ev", name: "ZeroEvConv", type: "chat", created: zStart + 1_000, updated: zStart + 2_000, annotations: [])
            try store.insertMessage(id: "msg-zero-ev", conversationID: "conv-zero-ev", role: "user", created: zStart + 1_500, text: "zeroevmsg \(needle)", sentiment: nil)
            XCTAssertEqual(try store.forgetRange(start: zStart, end: zEnd), 0, "Zero events deleted, but summary+message+conv must still be removed")
            XCTAssertNil(try store.item(id: "sum-zero-ev"))
            XCTAssertNil(try store.item(id: "msg-zero-ev"))
            XCTAssertEqual(try store.count("conversations"), 1)
            XCTAssertEqual(try ForgetLab.count(needle, under: dir), [:])
        }

        // 4. Read-only EventStore.reading must THROW on mutators even for forgotten timestamps!
        try EventStore.reading(directory: dir) { ro in
            XCTAssertThrowsError(try ro.insertImportedEvent(EventInput(
                id: "ro-ev", ts: rangeStart + 1_000, app: "SynthBrowser", bundleID: "dev.synth.browser",
                windowTitle: "RO", kind: "ocr", text: "ro", source: "pieces-import"
            )))
            XCTAssertThrowsError(try ro.insertSummary(id: "ro-sum", start: rangeStart, end: rangeStart + 1_000, name: "RO", text: "ro", apps: [], eventIDs: []))
            XCTAssertThrowsError(try ro.insertMessage(id: "ro-msg", conversationID: "conv-cross-ann", role: "user", created: rangeStart + 1_000, text: "ro", sentiment: nil))
        }

        // 6. Live MCPHandler /mcp in-flight refusal while snapshot.lock holds an interrupted record-step Forget!
        let inflightDir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: inflightDir)
        try DataDirectory.updateConfig(at: inflightDir) { $0 = config }
        let inflightTok: String
        do {
            let s = try EventStore(directory: inflightDir)
            try s.insertSummary(id: "sum-inflight", start: rangeStart + 1_000, end: rangeStart + 2_000, name: "Inflight", text: "inflight \(needle)", apps: [], eventIDs: [])
            let reg = try ConsumerRegistry(directory: inflightDir)
            (_, inflightTok) = try reg.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Inflight", reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000))
        }
        let killed = try Helper(["forget-range", inflightDir.path, "\(rangeStart)", "\(rangeEnd)", "step", "record", "1"]).finish()
        XCTAssertTrue(killed.wasKilled)

        // Hold snapshot.lock exclusively so background upkeep cannot finish while we test live MCPHandler!
        let lockFD = Darwin.open(inflightDir.appendingPathComponent("snapshot.lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(fileLock(lockFD, LOCK_EX), 0)
        do {
            defer {
                _ = fileLock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
            }
            let liveStore = try EventStore(directory: inflightDir)
            let liveReg = try ConsumerRegistry(directory: inflightDir)
            let liveHandler = MCPHandler(store: liveStore, registry: liveReg)
            for req in [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "inflight"]]] as [String: Any],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:00:00Z", "end": "2026-12-16T10:30:00Z"]]],
                ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "get_events", "arguments": ["ids": ["ev-at-start"]]]],
                ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "get_conversation", "arguments": ["id": "conv-cross-ann"]]],
            ] {
                let reply = try postMCP(liveHandler, token: inflightTok, bodyObject: req)
                XCTAssertEqual(reply.status, 200)
                XCTAssertTrue(reply.text.contains("-32602") && reply.text.contains("finishing a Forget"), "In-flight MCP call must fail closed: \(reply.text)")
                XCTAssertFalse(reply.text.contains(needle), "In-flight MCP call must never leak forgotten text")
            }
        }
        let finished = try Helper(["forget-range", inflightDir.path, "\(rangeStart)", "\(rangeEnd)"]).finish()
        XCTAssertFalse(finished.wasKilled)
        XCTAssertEqual(finished.numbers.count, 3)
        XCTAssertEqual(try ForgetLab.count(needle, under: inflightDir), [:])
    }

    func testConcurrentCaptureNotHashedAndRestoreCopyConversationCleanupCrashSafe() throws {
        // Slice 6 (Standards Re-Review Important #1 & #2):
        // (1) An event written AFTER Forget's begin() (rowid > through["events"]) stays in the store
        //     and must NOT be hashed into forgotten_event_hashes (so later summaries referencing it stay insertable).
        // (2) In RestoreCopy.apply, killing/retrying across every early write change inside a restore copy
        //     must never leave emptied non-overlapping conversations or cross-range annotation_texts behind.
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.appDecisions = [
            "dev.synth.browser": AppDecision(decision: .allow, name: "SynthBrowser", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }
        let store = try EventStore(directory: dir)
        let agent = try EventStore(directory: dir)
        let rangeStart: Int64 = 1_797_415_800_000
        let rangeEnd: Int64 = 1_797_416_400_000

        try store.insertImportedEvent(EventInput(
            id: "ev-before-begin",
            ts: rangeStart + 1_000,
            app: "SynthBrowser",
            bundleID: "dev.synth.browser",
            windowTitle: "Before",
            url: nil,
            kind: "ocr",
            text: "before begin event",
            source: "pieces-import",
            flags: []
        ))

        var injectedConcurrent = false
        let concurrentInput = EventInput(
            id: "ev-concurrent-after-begin",
            ts: rangeStart + 2_000,
            app: "SynthBrowser",
            bundleID: "dev.synth.browser",
            windowTitle: "Concurrent",
            url: nil,
            kind: "ax",
            text: "concurrent live capture after begin",
            source: "minni",
            flags: []
        )
        let concurrentContent = try makeCaptured(concurrentInput, config: config)
        store.watching { step in
            guard step == "record", !injectedConcurrent else { return }
            injectedConcurrent = true
            XCTAssertTrue((try? agent.insertCapturedEvent(concurrentInput, content: concurrentContent)) == true)
        }

        _ = try store.forgetRange(start: rangeStart, end: rangeEnd)
        XCTAssertTrue(injectedConcurrent)
        let idsAfter = try store.eventIDs()
        XCTAssertFalse(idsAfter.contains("ev-before-begin"))
        XCTAssertTrue(idsAfter.contains("ev-concurrent-after-begin"), "Concurrent event after begin must remain")
        XCTAssertFalse(try store.hasForgottenEventReference(["ev-concurrent-after-begin"]), "Kept concurrent event must NOT be hashed into forgotten_event_hashes")
        try store.insertSummary(
            id: "sum-ref-concurrent",
            start: rangeEnd + 20_000,
            end: rangeEnd + 30_000,
            name: "Concurrent Summary",
            text: "Summary referencing kept concurrent capture",
            apps: ["SynthBrowser"],
            eventIDs: ["ev-concurrent-after-begin"]
        )
        XCTAssertEqual(try store.count("summaries"), 1, "Summary referencing kept concurrent event must be insertable")

        // (2) RestoreCopy.apply crash-recovery check: kill at each WAL write change inside
        // RestoreCopy.apply (between `messages` deletion and `conversations` cleanup) and retry.
        let copyNeedle = "copy_crash_secret_zeta"
        func seedCopyDir() throws -> URL {
            let cdir = try temporary(self)
            do {
                let s = try EventStore(directory: cdir)
                try s.insertImportedEvent(EventInput(
                    id: "ev-copy-in",
                    ts: rangeStart + 1_000,
                    app: "SynthBrowser",
                    bundleID: "dev.synth.browser",
                    windowTitle: "Copy",
                    url: nil,
                    kind: "ocr",
                    text: "event \(copyNeedle)",
                    source: "pieces-import",
                    flags: []
                ))
                try s.insertConversation(
                    id: "conv-copy-meta-before",
                    name: "CopyMetaBefore \(copyNeedle)",
                    type: "chat",
                    created: rangeStart - 30_000,
                    updated: rangeStart - 20_000,
                    annotations: []
                )
                try s.insertMessage(id: "msg-copy-meta-in", conversationID: "conv-copy-meta-before", role: "user", created: rangeStart + 5_000, text: "in \(copyNeedle)", sentiment: nil)
                try s.insertConversation(
                    id: "conv-copy-cross",
                    name: "CopyCrossKeep",
                    type: "chat",
                    created: rangeStart - 20_000,
                    updated: rangeEnd + 20_000,
                    annotations: ["annotation \(copyNeedle)"]
                )
                try s.insertMessage(id: "msg-copy-cross-before", conversationID: "conv-copy-cross", role: "user", created: rangeStart - 10_000, text: "keep before message", sentiment: nil)
                try s.insertMessage(id: "msg-copy-cross-in", conversationID: "conv-copy-cross", role: "assistant", created: rangeStart + 6_000, text: "in \(copyNeedle)", sentiment: nil)
                let snap = try s.snapshotNow()
                let copyDir = cdir.appendingPathComponent("pre-restore-seed", isDirectory: true)
                try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: false)
                try FileManager.default.copyItem(
                    at: cdir.appendingPathComponent("snapshots/\(snap.name)"),
                    to: copyDir.appendingPathComponent("minni.sqlite")
                )
            }
            return cdir
        }
        let templateDir = try seedCopyDir()
        // Copy templateDir cleanly per kill point so each iteration is fast (~0.1s) and covers RestoreCopy.apply writes.
        let copyProbe = try temporary(self)
        try FileManager.default.removeItem(at: copyProbe)
        try FileManager.default.copyItem(at: templateDir, to: copyProbe)
        let probe = try Helper(["forget-range", copyProbe.path, "\(rangeStart)", "\(rangeEnd)"]).finish()
        let totalChanges = Int(probe.numbers.first ?? 120)
        // RestoreCopy.apply runs right after pending_forget is recorded; sample through the first half of writes.
        let windowEnd = min(totalChanges, 64)
        for killAt in stride(from: 8, through: max(8, windowEnd), by: 8) {
            let cdir = try temporary(self)
            try FileManager.default.removeItem(at: cdir)
            try FileManager.default.copyItem(at: templateDir, to: cdir)
            let killed = try Helper(["forget-range", cdir.path, "\(rangeStart)", "\(rangeEnd)", "change", "\(killAt)"]).finish()
            guard killed.wasKilled else { break }
            let retried = try Helper(["forget-range", cdir.path, "\(rangeStart)", "\(rangeEnd)"]).finish()
            XCTAssertFalse(retried.wasKilled, "Retry after kill at change \(killAt) must complete")
            XCTAssertEqual(try ForgetLab.count(copyNeedle, under: cdir), [:], "Restore copy must have 0 bytes of \(copyNeedle) after kill at change \(killAt) and retry")
        }
    }
}
