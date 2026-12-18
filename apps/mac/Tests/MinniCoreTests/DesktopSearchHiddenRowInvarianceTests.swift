import Foundation
import XCTest
@testable import MinniCore

final class DesktopSearchHiddenRowInvarianceTests: XCTestCase {
    private let baseTime: Int64 = 1_797_415_200_000 // 2026-12-16T10:00:00Z

    private func allowBrowser(in dir: URL) throws {
        _ = try DataDirectory.loadConfig(at: dir)
        try DataDirectory.updateConfig(at: dir) { config in
            config.ownerEmails = ["owner@example.test"]
            config.appDecisions = [
                "dev.synth.browser": AppDecision(
                    decision: .allow,
                    name: "SynthBrowser",
                    decidedAt: 1,
                    source: .prompt
                )
            ]
        }
    }

    private func captureEvent(
        _ store: EventStore,
        config: MinniConfig,
        id: String,
        ts: Int64,
        text: String,
        windowTitle: String = "Synth Window",
        flags: [String] = []
    ) throws {
        let input = EventInput(
            id: id,
            ts: ts,
            app: "SynthBrowser",
            bundleID: "dev.synth.browser",
            windowTitle: windowTitle,
            kind: "ax",
            text: text,
            source: "minni",
            flags: flags
        )
        let gate = CaptureGate(config: config)
        let app = AppIdentity(bundleID: input.bundleID, name: input.app)
        let window = WindowMetadata(title: input.windowTitle)
        let content = try XCTUnwrap(gate.capture(app: app, window: window, read: { _ in input.text }))
        XCTAssertTrue(try store.insertCapturedEvent(input, content: content))
    }

    func testCloudSearchOrderTiesPaginationAndUsefulRankingStayInvariantAcrossWithheldPerturbations() throws {
        let dir = try temporary(self)
        try allowBrowser(in: dir)
        let config = try DataDirectory.loadConfig(at: dir)
        let store = try EventStore(directory: dir)

        // Exact pair: two visible cloud events with inverted alpha/beta term counts.
        try captureEvent(
            store, config: config,
            id: "ev-fts-a", ts: baseTime + 60_000,
            text: "ftsprobe alpha_term alpha_term beta_term ordinary event A",
            windowTitle: "FTS A"
        )
        try captureEvent(
            store, config: config,
            id: "ev-fts-b", ts: baseTime + 120_000,
            text: "ftsprobe alpha_term beta_term beta_term ordinary event B",
            windowTitle: "FTS B"
        )
        // Exact tie pair with identical score and timestamp to check deterministic tie-breaking + pagination.
        try captureEvent(
            store, config: config,
            id: "ev-tie-1", ts: baseTime + 180_000,
            text: "tietoken equal relevance marker",
            windowTitle: "Tie Window A"
        )
        try captureEvent(
            store, config: config,
            id: "ev-tie-2", ts: baseTime + 180_000,
            text: "tietoken equal relevance marker",
            windowTitle: "Tie Window B"
        )
        try captureEvent(
            store, config: config,
            id: "ev-tie-3", ts: baseTime + 180_000,
            text: "tietoken equal relevance marker",
            windowTitle: "Tie Window C"
        )
        // Useful ranking pair: focused exact-phrase high-TF older doc must outrank noisy long newer doc.
        try captureEvent(
            store, config: config,
            id: "ev-rank-strong", ts: baseTime + 200_000,
            text: "rankprobe client retry rule client retry rule",
            windowTitle: "Client Retry Rule"
        )
        try captureEvent(
            store, config: config,
            id: "ev-rank-noisy", ts: baseTime + 900_000,
            text: "rankprobe " + String(repeating: "filler ", count: 120) + "client " + String(repeating: "noise ", count: 120) + "rule retry",
            windowTitle: "Misc Log"
        )

        let baselineFts = try store.search("ftsprobe alpha_term beta_term", includeRaw: true, includeWithheld: false).map(\.id)
        XCTAssertEqual(Set(baselineFts), Set(["ev-fts-a", "ev-fts-b"]))
        let baselineTiePage1 = try store.search("tietoken", includeRaw: true, limit: 2, offset: 0, includeWithheld: false).map(\.id)
        let baselineTiePage2 = try store.search("tietoken", includeRaw: true, limit: 2, offset: 2, includeWithheld: false).map(\.id)
        XCTAssertEqual(baselineTiePage1, ["ev-tie-1", "ev-tie-2"])
        XCTAssertEqual(baselineTiePage2, ["ev-tie-3"])
        XCTAssertEqual(
            try store.search("rankprobe client retry rule", includeRaw: true, includeWithheld: false).map(\.id),
            ["ev-rank-strong", "ev-rank-noisy"]
        )

        // Perturbation 1: 40 withheld local-only events skewing alpha_term frequency.
        for idx in 1...40 {
            try captureEvent(
                store, config: config,
                id: "ev-hidden-fts-\(idx)", ts: baseTime + 300_000 + Int64(idx * 1000),
                text: "ftsprobe alpha_term alpha_term alpha_term hidden local only \(idx)",
                windowTitle: "Hidden FTS \(idx)",
                flags: ["local-only"]
            )
        }
        let afterPartialHidden = try store.search("ftsprobe alpha_term beta_term", includeRaw: true, includeWithheld: false).map(\.id)
        XCTAssertEqual(afterPartialHidden, baselineFts, "40 withheld local-only events must not flip visible cloud FTS order")

        // Perturbation 2: 40 full-match withheld events (local-only, audio, contains-excluded-source) + withheld summaries/messages.
        try store.insertConversation(id: "conv-hidden", name: "Hidden Chat", type: "chat", created: baseTime, updated: baseTime, annotations: [])
        for idx in 1...40 {
            let flag = idx % 3 == 0 ? "contains-excluded-source" : (idx % 2 == 0 ? "audio" : "local-only")
            try store.insertImportedEvent(EventInput(
                id: "ev-hidden-full-\(idx)", ts: baseTime + 400_000 + Int64(idx * 1000),
                app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "Hidden Full \(idx)",
                kind: idx % 5 == 0 ? "audio" : "ax",
                text: "ftsprobe alpha_term beta_term tietoken rankprobe client retry rule hidden \(idx)",
                source: "pieces-import",
                flags: [flag]
            ))
            try store.insertSummary(
                id: "sum-hidden-\(idx)", start: baseTime, end: baseTime + 1000,
                name: "ftsprobe alpha_term beta_term",
                text: "ftsprobe alpha_term beta_term tietoken hidden summary \(idx)",
                apps: ["SynthBrowser"], eventIDs: [], flags: [flag]
            )
            try store.insertMessage(
                id: "msg-hidden-\(idx)", conversationID: "conv-hidden", role: "user",
                created: baseTime + Int64(idx),
                text: "ftsprobe alpha_term beta_term tietoken hidden message \(idx)",
                sentiment: nil, flags: [flag]
            )
        }

        XCTAssertEqual(
            try store.search("ftsprobe alpha_term beta_term", includeRaw: true, includeWithheld: false).map(\.id),
            baselineFts,
            "Full-match withheld events, summaries and messages must not change cloud search order"
        )
        XCTAssertEqual(
            try store.search("tietoken", includeRaw: true, limit: 2, offset: 0, includeWithheld: false).map(\.id),
            baselineTiePage1
        )
        XCTAssertEqual(
            try store.search("tietoken", includeRaw: true, limit: 2, offset: 2, includeWithheld: false).map(\.id),
            baselineTiePage2
        )
        XCTAssertEqual(
            try store.search("rankprobe client retry rule", includeRaw: true, includeWithheld: false).map(\.id),
            ["ev-rank-strong", "ev-rank-noisy"]
        )

        // Local-only consumer access stays preserved (sees hidden events, summaries, and messages when includeWithheld: true).
        let localHits = try store.search("ftsprobe alpha_term beta_term", includeRaw: true, limit: 200, includeWithheld: true).map(\.id)
        XCTAssertTrue(localHits.contains("ev-hidden-full-1"), "Local search must still access local-only events")
        XCTAssertTrue(localHits.contains("sum-hidden-1"), "Local search must still access local-only summaries")
        XCTAssertTrue(localHits.contains("msg-hidden-1"), "Local search must still access local-only messages")

        // Visible positive change control: adding a stronger authorized event immediately updates cloud search.
        try captureEvent(
            store, config: config,
            id: "ev-fts-top", ts: baseTime + 500_000,
            text: "ftsprobe alpha_term beta_term ftsprobe alpha_term beta_term high relevance",
            windowTitle: "ftsprobe alpha_term beta_term"
        )
        let afterVisibleAdd = try store.search("ftsprobe alpha_term beta_term", includeRaw: true, includeWithheld: false).map(\.id)
        XCTAssertEqual(afterVisibleAdd.first, "ev-fts-top")
        XCTAssertEqual(Array(afterVisibleAdd.dropFirst()), baselineFts)
    }

    func testMCPSearchDeliveryMetadataSnippetsPaginationAndAccessLogStayInvariantAcrossForbiddenData() throws {
        let dir = try temporary(self)
        try allowBrowser(in: dir)
        let config = try DataDirectory.loadConfig(at: dir)
        let store = try EventStore(directory: dir)
        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudRawToken) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"],
            local: false, termsNote: "Synthetic cloud raw", reviewBy: review
        )
        let (_, cloudSummaryToken) = try registry.add(
            client: "grok", provider: "xai", tiers: ["summaries"],
            local: false, termsNote: "Synthetic cloud summaries", reviewBy: review
        )
        let (_, localToken) = try registry.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"],
            local: true, termsNote: "Synthetic local raw", reviewBy: review
        )
        let handler = MCPHandler(store: store, registry: registry, config: config)

        func mcpSearch(token: String, args: [String: Any]) throws -> (rawText: String, payload: [String: Any]) {
            let req: [String: Any] = [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": ["name": "search", "arguments": args]
            ]
            let reply = handler.handle(
                path: "/mcp",
                method: "POST",
                headers: ["content-type": "application/json", "authorization": "Bearer \(token)"],
                body: try JSONSerialization.data(withJSONObject: req, options: [.sortedKeys]),
                peer: "127.0.0.1"
            )
            XCTAssertEqual(reply.status, 200)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
            let result = try XCTUnwrap(body["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, false)
            let content = try XCTUnwrap(result["content"] as? [[String: Any]])
            let text = try XCTUnwrap(content.first?["text"] as? String)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            return (text, payload)
        }

        // Seed visible events (including a long snippet to verify 2,000-char snippet + truncated flag)
        // and a visible summary for tier-1 isolation.
        let longBody = "ftsprobe alpha_term alpha_term beta_term owner@example.test peer@other.test "
            + String(repeating: "detail ", count: 320) + "TAIL_BEYOND_2000"
        try captureEvent(store, config: config, id: "ev-fts-a", ts: baseTime + 60_000, text: longBody, windowTitle: "FTS A")
        try captureEvent(
            store, config: config, id: "ev-fts-b", ts: baseTime + 120_000,
            text: "ftsprobe alpha_term beta_term beta_term ordinary event B", windowTitle: "FTS B"
        )
        try store.insertSummary(
            id: "sum-visible-1", start: baseTime, end: baseTime + 60_000,
            name: "Visible Summary", text: "ftsprobe alpha_term beta_term summary recap",
            apps: ["SynthBrowser"], eventIDs: []
        )

        func collectAllPages(token: String, query: String, limit: Int) throws -> [String] {
            var pages: [String] = []
            var cursor: String? = nil
            for _ in 0..<8 {
                var args: [String: Any] = ["query": query, "limit": limit]
                if let cursor { args["cursor"] = cursor }
                let page = try mcpSearch(token: token, args: args)
                pages.append(page.rawText)
                if let next = page.payload["nextCursor"] as? String {
                    cursor = next
                } else {
                    break
                }
            }
            return pages
        }

        let logBefore = try store.accessRecords().count
        let baselineCloudFull = try mcpSearch(token: cloudRawToken, args: ["query": "ftsprobe alpha_term beta_term"])
        let baselineCloudPages = try collectAllPages(token: cloudRawToken, query: "ftsprobe alpha_term beta_term", limit: 2)
        let baselineSummary = try mcpSearch(token: cloudSummaryToken, args: ["query": "ftsprobe alpha_term beta_term"])
        let logDeltaBefore = try store.accessRecords().dropFirst(logBefore).map {
            "\($0.tool):\($0.resultCount):\($0.withheldCount)"
        }

        XCTAssertEqual(baselineCloudFull.payload["localOnlyWithheld"] as? Int, 0)
        XCTAssertEqual(baselineSummary.payload["localOnlyWithheld"] as? Int, 0)
        XCTAssertEqual((baselineSummary.payload["items"] as? [[String: Any]])?.map { $0["id"] as? String }, ["sum-visible-1"])
        XCTAssertTrue(baselineCloudFull.rawText.contains("[masked:email]"))
        XCTAssertTrue(baselineCloudFull.rawText.contains("owner@example.test"))
        XCTAssertFalse(baselineCloudFull.rawText.contains("peer@other.test"))
        XCTAssertTrue(baselineCloudFull.rawText.contains("\"truncated\":true"))

        // Vary forbidden data ONLY: 40 partial local-only + 40 full-match withheld events/summaries/messages.
        try store.insertConversation(id: "conv-forb", name: "Forbidden", type: "chat", created: baseTime, updated: baseTime, annotations: [])
        for idx in 1...40 {
            try captureEvent(
                store, config: config,
                id: "ev-hidden-partial-\(idx)", ts: baseTime + 200_000 + Int64(idx * 1000),
                text: "ftsprobe alpha_term alpha_term alpha_term hidden partial \(idx)",
                windowTitle: "Hidden Partial \(idx)", flags: ["local-only"]
            )
            try store.insertImportedEvent(EventInput(
                id: "ev-hidden-match-\(idx)", ts: baseTime + 300_000 + Int64(idx * 1000),
                app: "SynthBrowser", bundleID: "dev.synth.browser", windowTitle: "Hidden Match \(idx)",
                kind: idx % 4 == 0 ? "audio" : "ax",
                text: "ftsprobe alpha_term beta_term hidden secret \(idx)\nAPI_KEY=synth-secret-\(idx)",
                source: "pieces-import",
                flags: [idx % 2 == 0 ? "local-only" : "contains-excluded-source"]
            ))
            try store.insertSummary(
                id: "sum-hidden-match-\(idx)", start: baseTime, end: baseTime + 60_000,
                name: "ftsprobe alpha_term beta_term",
                text: "ftsprobe alpha_term beta_term hidden summary \(idx)",
                apps: ["SynthBrowser"], eventIDs: [], flags: ["contains-excluded-source"]
            )
            try store.insertMessage(
                id: "msg-hidden-match-\(idx)", conversationID: "conv-forb", role: "user",
                created: baseTime + Int64(idx),
                text: "ftsprobe alpha_term beta_term hidden message \(idx)",
                sentiment: nil, flags: ["local-only"]
            )
        }

        let logAfterStart = try store.accessRecords().count
        let afterCloudFull = try mcpSearch(token: cloudRawToken, args: ["query": "ftsprobe alpha_term beta_term"])
        let afterCloudPages = try collectAllPages(token: cloudRawToken, query: "ftsprobe alpha_term beta_term", limit: 2)
        let afterSummary = try mcpSearch(token: cloudSummaryToken, args: ["query": "ftsprobe alpha_term beta_term"])
        let logDeltaAfter = try store.accessRecords().dropFirst(logAfterStart).map {
            "\($0.tool):\($0.resultCount):\($0.withheldCount)"
        }

        XCTAssertEqual(afterCloudFull.rawText, baselineCloudFull.rawText, "Cloud search JSON payload including metadata must be byte-identical")
        XCTAssertEqual(afterCloudPages, baselineCloudPages, "All cloud search pagination pages and cursors must be byte-identical")
        XCTAssertEqual(afterSummary.rawText, baselineSummary.rawText, "Cloud summary-only search payload must be byte-identical")
        XCTAssertEqual(logDeltaAfter, logDeltaBefore, "Cloud search access_log counts must stay invariant across forbidden data")

        // Local consumer still sees local-only records with credentials masked.
        let localSearch = try mcpSearch(token: localToken, args: ["query": "ftsprobe alpha_term beta_term", "limit": 200])
        let localIds = (localSearch.payload["items"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        XCTAssertTrue(localIds.contains("ev-hidden-match-1"))
        XCTAssertTrue(localIds.contains("sum-hidden-match-1"))
        XCTAssertTrue(localIds.contains("msg-hidden-match-1"))
        XCTAssertFalse(localSearch.rawText.contains("synth-secret-"))
    }

    func testCloudSearchHidesWithheldAnchorWithheldConversationAndPreservesReadOnlyAndLimits() throws {
        let dir = try temporary(self)
        try allowBrowser(in: dir)
        let config = try DataDirectory.loadConfig(at: dir)
        do {
            let store = try EventStore(directory: dir)

            // 1. Visible keyframe -> withheld local-only keyframe -> visible delta event on the same window:
            // cloud search must return nil anchorId rather than falling back to the older unrelated visible keyframe.
            let olderText = "Earlier unrelated screen\n" + String(repeating: "history ", count: 40)
            try captureEvent(
                store, config: config, id: "older-visible-anchor", ts: baseTime - 700_000,
                text: olderText, windowTitle: "Delta Window"
            )
            let baselineText = "Shared anchor context\n" + String(repeating: "background ", count: 40)
            try captureEvent(
                store, config: config, id: "local-anchor", ts: baseTime,
                text: baselineText, windowTitle: "Delta Window", flags: ["local-only"]
            )
            try captureEvent(
                store, config: config, id: "visible-delta", ts: baseTime + 1_000,
                text: baselineText + "\ndeltaprobe visible delta line", windowTitle: "Delta Window"
            )
            let cloudDelta = try store.search("deltaprobe", includeRaw: true, includeWithheld: false)
            XCTAssertEqual(cloudDelta.map(\.id), ["visible-delta"])
            XCTAssertNil(cloudDelta.first?.anchorId, "Cloud search must return nil rather than attaching an older unrelated visible anchor")
            let localDelta = try store.search("deltaprobe", includeRaw: true, includeWithheld: true)
            XCTAssertEqual(localDelta.first?.anchorId, "local-anchor")

            // 1b. NFD decomposed Unicode query matches precomposed/ASCII-folded stored text cleanly.
            try captureEvent(
                store, config: config, id: "ev-nfd-match", ts: baseTime + 1_500,
                text: "Summary of résumé review notes", windowTitle: "Notes"
            )
            let nfdQuery = "re\u{0301}sume\u{0301}"
            XCTAssertEqual(
                try store.search(nfdQuery, includeRaw: true, includeWithheld: false).map(\.id),
                ["ev-nfd-match"],
                "NFD decomposed Unicode query must match FTS5 and eligible-only scorer consistently"
            )

            // 1c. Filtered search (apps + start/end) stays invariant across forbidden perturbations.
            let filteredBefore = try store.search(
                "deltaprobe",
                start: baseTime, end: baseTime + 10_000,
                includeRaw: true, apps: ["SynthBrowser"], includeWithheld: false
            ).map(\.id)
            XCTAssertEqual(filteredBefore, ["visible-delta"])
            try captureEvent(
                store, config: config, id: "ev-hidden-filtered-1", ts: baseTime + 2_000,
                text: "deltaprobe deltaprobe hidden local only match", windowTitle: "Hidden Filtered",
                flags: ["local-only"]
            )
            let filteredAfter = try store.search(
                "deltaprobe",
                start: baseTime, end: baseTime + 10_000,
                includeRaw: true, apps: ["SynthBrowser"], includeWithheld: false
            ).map(\.id)
            XCTAssertEqual(filteredAfter, filteredBefore)

            // 2. Message belonging to a withheld conversation must stay excluded from cloud search.
            try store.insertConversation(
                id: "conv-withheld-parent", name: "Private Thread", type: "chat",
                created: baseTime, updated: baseTime, annotations: [], flags: ["local-only"]
            )
            try store.insertMessage(
                id: "msg-in-withheld-conv", conversationID: "conv-withheld-parent", role: "user",
                created: baseTime + 2_000, text: "convprobe secret parent thread", sentiment: nil, flags: []
            )
            XCTAssertEqual(
                try store.search("convprobe", includeRaw: true, includeWithheld: false).map(\.id),
                [],
                "Messages in a withheld conversation must be excluded from cloud search"
            )
            XCTAssertEqual(
                try store.search("convprobe", includeRaw: true, includeWithheld: true).map(\.id),
                ["msg-in-withheld-conv"]
            )
            XCTAssertThrowsError(try store.search("", includeRaw: true, includeWithheld: false))
            XCTAssertThrowsError(try store.search("!!!", includeRaw: true, includeWithheld: false))
            XCTAssertThrowsError(try store.search("deltaprobe", includeRaw: true, offset: 100_001, includeWithheld: false))
        }

        // 3. Read-only snapshot search works cleanly after writer closes.
        let readOnlyHits = try EventStore.reading(directory: dir) { ro in
            try ro.search("deltaprobe", includeRaw: true, includeWithheld: false).map(\.id)
        }
        XCTAssertEqual(readOnlyHits, ["visible-delta"])
    }
}
