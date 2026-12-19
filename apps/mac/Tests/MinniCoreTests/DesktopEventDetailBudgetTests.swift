import Foundation
import XCTest
@testable import MinniCore

final class DesktopEventDetailBudgetTests: XCTestCase {
    private struct Fixture {
        let dir: URL
        let store: EventStore
        let registry: ConsumerRegistry
        let handler: MCPHandler
        let gate: CaptureGate
        let t0: Int64
        let cloudRaw: Consumer
        let cloudRawTok: String
        let cloudSumTok: String
        let localRawTok: String

        func captureEvent(
            _ id: String,
            offsetMs: Int64,
            text: String,
            window: String = "Rollout Notes",
            url: String? = "https://docs.synth.test/plan",
            kind: String = "ax",
            flags: [String] = [],
            obs: OCRObservationAcquisition? = nil
        ) throws {
            let input = EventInput(
                id: id, ts: t0 + offsetMs, app: "SynthEditor", bundleID: "dev.synth.editor",
                windowTitle: window, url: url, kind: kind, text: text, source: "minni", flags: flags
            )
            let content = try XCTUnwrap(gate.capture(
                app: AppIdentity(bundleID: input.bundleID, name: input.app),
                window: WindowMetadata(title: input.windowTitle, url: input.url),
                read: { _ in input.text }
            ))
            XCTAssertTrue(try store.insertCapturedEvent(input, content: content, ocrObservation: obs))
        }
    }

    private func makeFixture() throws -> Fixture {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@north-synth.test"]
        config.appDecisions = [
            "dev.synth.editor": AppDecision(decision: .allow, name: "SynthEditor", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }
        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-17T16:30:00Z")
        let gate = CaptureGate(config: config)
        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cloudRaw, cloudRawTok) = try registry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false,
            termsNote: "Budget cloud raw", reviewBy: review
        )
        let (_, cloudSumTok) = try registry.add(
            client: "grok", provider: "xai", tiers: ["summaries"], local: false,
            termsNote: "Budget cloud sum", reviewBy: review
        )
        let (_, localRawTok) = try registry.add(
            client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true,
            termsNote: "Budget local raw", reviewBy: review
        )
        let handler = MCPHandler(store: store, registry: registry)
        return Fixture(
            dir: dir, store: store, registry: registry, handler: handler, gate: gate, t0: t0,
            cloudRaw: cloudRaw, cloudRawTok: cloudRawTok, cloudSumTok: cloudSumTok, localRawTok: localRawTok
        )
    }

    private func postMCP(
        _ handler: MCPHandler,
        token: String?,
        bodyObject: Any,
        peer: String = "127.0.0.1"
    ) throws -> (status: Int, body: Data, text: String, json: [String: Any]) {
        var headers: [String: String] = ["content-type": "application/json"]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])
        let reply = handler.handle(path: "/mcp", method: "POST", headers: headers, body: body, peer: peer)
        let text = String(decoding: reply.body, as: UTF8.self)
        let json = (try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]) ?? [:]
        return (reply.status, reply.body, text, json)
    }

    private func toolPayloadAndRawText(_ rpcJson: [String: Any]) throws -> (payload: [String: Any], rawText: String) {
        XCTAssertNil(rpcJson["error"], "Unexpected JSON-RPC error: \(rpcJson)")
        let result = try XCTUnwrap(rpcJson["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let rawText = try XCTUnwrap(content.first?["text"] as? String)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawText.utf8)) as? [String: Any])
        return (payload, rawText)
    }

    private func makeSingleRegionObservation(text: String, startedMs: Int64, languages: [String], confidence: Double) -> OCRObservationAcquisition {
        OCRObservationAcquisition(
            fullText: text,
            captureStartedMs: startedMs,
            captureCompletedMs: startedMs + 50,
            request: OCRObservationRequestSettings(
                revision: 1, recognitionLevel: "accurate", usesLanguageCorrection: true,
                automaticallyDetectsLanguage: false, recognitionLanguages: languages
            ),
            captureImagePixelSize: OCRObservationPixelSize(width: 1920, height: 1080),
            captureScope: .fullWindow,
            regions: [
                OCRObservationRegionInput(
                    ordinal: 0, pixelSize: OCRObservationPixelSize(width: 1920, height: 1080),
                    boundary: .fullWindow, text: text,
                    textObservations: [
                        OCRObservationTextInput(
                            ordinal: 0, text: text,
                            boundingBox: OCRObservationRect(x: 0.1, y: 0.1, width: 0.5, height: 0.05),
                            confidence: confidence
                        ),
                    ]
                ),
            ]
        )
    }

    private func serializedBytes(_ object: Any) throws -> Int {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).count
    }

    func testSingleOversizedEventIsBoundedWhileShortAndMediumEventsStayUntruncated() throws {
        // Slice 1 & Slice 4: Public MCPHandler.handle (tools/list + tools/call get_events) & MCPHandler.call seam.
        // Catches: unbounded 16,492-char event in get_events, missing item/response truncated=true,
        // split [masked:...] placeholder right across the 4,000-byte boundary (no preceding space),
        // over-stripping literal "[masked note: ..." prose without a closing bracket,
        // leaking raw secrets/contacts, over-truncating short or medium (~2,870-char) drill-down events,
        // or breaking required=["ids"].
        // Misses: multi-event exhaustion, multibyte boundaries, huge metadata, tight/invalid budgets, live binary.
        let f = try makeFixture()

        // Exact 16,492 raw characters reproducing the unbounded get_events finding, with third-party email & secret.
        let prefix16k = "SYNTH_LARGE_HEADER peer@vendor-synth.test owner@north-synth.test\nAPI_KEY=synth-secret-ev\n"
        let suffix16k = " LARGE_TAIL_SENTINEL_EV"
        let fillerCount = 16_492 - prefix16k.count - suffix16k.count
        let raw16492 = prefix16k + String(repeating: "A", count: fillerCount) + suffix16k
        XCTAssertEqual(raw16492.count, 16_492)
        try f.captureEvent("ev-large-raw", offsetMs: 0, text: raw16492)

        // Place third-party email after ":" (no recent space!) so "[masked:email]" straddles the exact 4,000-byte cut (~3,733).
        let maskPrefix = "BOUNDARY_HEAD:" + String(repeating: "x", count: 3_710) + ":"
        let maskBoundaryText = maskPrefix + "boundarypeer@vendor-synth.test:" + String(repeating: "y", count: 500)
        try f.captureEvent("ev-mask-boundary", offsetMs: 1_000, text: maskBoundaryText)

        // Literal prose starting with "[masked note: " (no closing "]") must NEVER be wiped out or drop the event.
        let literalMaskedText = "[masked note: rollout status confirmed for North " + String(repeating: "detail ", count: 700) + "TAIL"
        try f.captureEvent("ev-literal-masked", offsetMs: 1_500, text: literalMaskedText)

        // Short permitted event & medium drill-down event (~2,870 chars > 2,000 excerpt cap, < 4,000 event cap).
        try f.captureEvent("ev-short", offsetMs: 2_000, text: "SHORT_PERMITTED_EV owner@north-synth.test")
        let midText = "MID_START " + String(repeating: "progress ", count: 310) + "MID_FAILURE_SENTINEL_EV"
        try f.captureEvent("ev-mid", offsetMs: 3_000, text: midText)

        // 1. tools/list preserves required=["ids"] and exposes optional token_budget (64..16384).
        let listed = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/list",
        ])
        let tools = try XCTUnwrap((listed.json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let getEventsTool = try XCTUnwrap(tools.first { $0["name"] as? String == "get_events" })
        let schema = try XCTUnwrap(getEventsTool["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["ids"])
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        let budgetSchema = try XCTUnwrap(props["token_budget"] as? [String: Any])
        XCTAssertEqual(budgetSchema["type"] as? String, "integer")
        XCTAssertEqual(budgetSchema["minimum"] as? Int, 64)
        XCTAssertEqual(budgetSchema["maximum"] as? Int, 16_384)

        // 2. Single 16,492-char event is bounded at both per-event (<= 4,000 B) and serialized response (<= 16,384 B).
        let largeReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-large-raw"]]],
        ])
        XCTAssertEqual(largeReply.status, 200)
        let (largePayload, largeRawText) = try toolPayloadAndRawText(largeReply.json)
        XCTAssertLessThanOrEqual(largeRawText.utf8.count, 16_384, "Serialized response exceeded agreed ceiling")
        XCTAssertEqual(largePayload["truncated"] as? Bool, true)
        let largeItems = try XCTUnwrap(largePayload["items"] as? [[String: Any]])
        XCTAssertEqual(largeItems.count, 1)
        let largeItem = largeItems[0]
        XCTAssertLessThanOrEqual(try serializedBytes(largeItem), 4_000, "Single serialized event exceeded 4,000-byte per-event bound")
        XCTAssertEqual(largeItem["id"] as? String, "ev-large-raw")
        XCTAssertEqual(largeItem["app"] as? String, "SynthEditor")
        XCTAssertEqual(largeItem["source"] as? String, "minni")
        XCTAssertEqual(largeItem["truncated"] as? Bool, true)
        let largeText = try XCTUnwrap(largeItem["text"] as? String)
        XCTAssertTrue(largeText.hasPrefix("SYNTH_LARGE_HEADER"))
        XCTAssertTrue(largeText.hasSuffix("…"))
        XCTAssertTrue(largeText.contains("[masked:email]"))
        XCTAssertTrue(largeText.contains("owner@north-synth.test"))
        XCTAssertFalse(largeText.contains("peer@vendor-synth.test"))
        XCTAssertFalse(largeText.contains("synth-secret-ev"))
        XCTAssertFalse(largeText.contains("LARGE_TAIL_SENTINEL_EV"))

        // 3. Direct MCPHandler.call enforces the same bound.
        let directLarge = try f.handler.call("get_events", args: ["ids": ["ev-large-raw"]], consumer: f.cloudRaw)
        XCTAssertEqual(directLarge["truncated"] as? Bool, true)
        XCTAssertLessThanOrEqual(try serializedBytes(directLarge), 16_384)
        let directItems = try XCTUnwrap(directLarge["items"] as? [[String: Any]])
        XCTAssertLessThanOrEqual(try serializedBytes(directItems[0]), 4_000)

        // 4. Mask placeholder straddling the exact 4,000-byte cut is stripped cleanly with zero dangling "[" fragment.
        let boundaryReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-mask-boundary"]]],
        ])
        let (boundaryPayload, _) = try toolPayloadAndRawText(boundaryReply.json)
        let boundaryItem = try XCTUnwrap((boundaryPayload["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(boundaryItem["truncated"] as? Bool, true)
        XCTAssertLessThanOrEqual(try serializedBytes(boundaryItem), 4_000)
        let boundaryText = try XCTUnwrap(boundaryItem["text"] as? String)
        XCTAssertFalse(boundaryText.contains("boundarypeer@vendor-synth.test"))
        XCTAssertEqual(boundaryText, maskPrefix + "…", "Expected partial [masked:email] straddling cut to strip back cleanly to maskPrefix")
        XCTAssertFalse(boundaryText.contains("["), "Dangling mask placeholder fragment left: \(boundaryText.suffix(30))")

        // 5. Literal prose beginning with "[masked note: " (no closing "]") is NOT wiped out or dropped.
        let literalReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 31, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-literal-masked"]]],
        ])
        let (literalPayload, _) = try toolPayloadAndRawText(literalReply.json)
        let literalItems = try XCTUnwrap(literalPayload["items"] as? [[String: Any]])
        XCTAssertEqual(literalItems.count, 1, "Literal '[masked note:' event must not be silently dropped")
        let literalText = try XCTUnwrap(literalItems[0]["text"] as? String)
        XCTAssertTrue(literalText.hasPrefix("[masked note: rollout status confirmed for North"))
        XCTAssertGreaterThan(literalText.count, 2_000)
        XCTAssertLessThanOrEqual(try serializedBytes(literalItems[0]), 4_000)

        // 6. Short and medium (~2,870-char) events remain completely untruncated.
        let shortReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-short"]]],
        ])
        let (shortPayload, _) = try toolPayloadAndRawText(shortReply.json)
        XCTAssertNil(shortPayload["truncated"])
        let shortItem = try XCTUnwrap((shortPayload["items"] as? [[String: Any]])?.first)
        XCTAssertNil(shortItem["truncated"])
        XCTAssertEqual(shortItem["text"] as? String, "SHORT_PERMITTED_EV owner@north-synth.test")

        let midReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-mid"]]],
        ])
        let (midPayload, _) = try toolPayloadAndRawText(midReply.json)
        XCTAssertNil(midPayload["truncated"])
        let midItem = try XCTUnwrap((midPayload["items"] as? [[String: Any]])?.first)
        XCTAssertNil(midItem["truncated"])
        XCTAssertTrue((midItem["text"] as? String ?? "").contains("MID_FAILURE_SENTINEL_EV"))
    }

    func testMultiEventMultibyteMetadataTightBudgetsValidationWithheldAndDenials() throws {
        // Slice 2 & Slice 4: Public MCPHandler.handle seam across multi-event exhaustion,
        // multibyte grapheme boundaries, huge metadata (window/url/observation) without destroying
        // short window attribution or starving event text, tight token_budget (512, 100, 64),
        // strict token_budget validation, mixed withheld + permitted batches, cloud vs local positives,
        // tier-before-budget denial, and access_log count accuracy.
        // Misses: live minni serve binary over TCP and independent tiktoken cl100k_base measurement.
        let f = try makeFixture()

        // 6 large events (8,000 chars each) so multi-event fetch exhausts the 16,384-byte response cap.
        for idx in 1...6 {
            let body = "MULTI_\(idx)_HEAD " + String(repeating: "segment-\(idx) ", count: 750) + "MULTI_\(idx)_TAIL"
            try f.captureEvent("ev-multi-\(idx)", offsetMs: Int64(idx * 1_000), text: body)
        }
        // Multibyte event mixing CJK, 4-byte emoji, ZWJ family/profession grapheme clusters, and combining marks.
        let multiUnit = "日本語テスト🚀👩🏽‍🔬e\u{0301} "
        let multibyteText = "MB_HEAD " + String(repeating: multiUnit, count: 400) + "MB_TAIL"
        try f.captureEvent("ev-multibyte", offsetMs: 10_000, text: multibyteText)

        // (A) Short body with huge window (6,300+ B), huge url (4,500+ B), and huge OCR observation.
        let hugeWindow = "WIN_HEAD " + String(repeating: "wtitle-", count: 900) + "WIN_TAIL"
        let hugeUrl = "https://docs.synth.test/" + String(repeating: "path-", count: 900)
        let ocrBody = "SHORT_BODY_HUGE_META_EV"
        let hugeLangs = (0..<120).map { "en-US-pad-\($0)-" + String(repeating: "x", count: 30) }
        let hugeObs = makeSingleRegionObservation(text: ocrBody, startedMs: f.t0 + 11_000, languages: hugeLangs, confidence: 0.94)
        try f.captureEvent("ev-huge-meta", offsetMs: 11_000, text: ocrBody, window: hugeWindow, url: hugeUrl, kind: "ocr", obs: hugeObs)

        // (B) Normal short window + oversized url (4,500+ B) + substantial 2,000-char text body:
        // short window must NEVER be deleted by oversized url, and text must NEVER be starved down to ~64 bytes.
        let substantialBody = "SUBSTANTIAL_TEXT_HEAD " + String(repeating: "evidence ", count: 220) + "SUBSTANTIAL_TEXT_TAIL"
        try f.captureEvent("ev-short-win-huge-url", offsetMs: 11_200, text: substantialBody, window: "Rollout Notes", url: hugeUrl)

        // (C) Normal short window + OCR observation + 2,200-char text body:
        // under tight token_budget (4,000), oversized observation must be dropped rather than starving primary text.
        let ocrSubstantial = "OCR_PRIMARY_HEAD " + String(repeating: "finding ", count: 270) + "OCR_PRIMARY_TAIL"
        let midLangs = (0..<70).map { "en-US-mid-\($0)-" + String(repeating: "m", count: 28) }
        let midObs = makeSingleRegionObservation(text: ocrSubstantial, startedMs: f.t0 + 11_400, languages: midLangs, confidence: 0.96)
        try f.captureEvent("ev-obs-starve", offsetMs: 11_400, text: ocrSubstantial, window: "Rollout Notes", kind: "ocr", obs: midObs)

        // (D) Valid stored multi-region OCR observation exceeding 16,384 bytes (~25 KB, valid under StoredOCRObservationV1 64 KB cap):
        // even at default 16,384 token_budget, observation must be dropped cleanly rather than exceeding the response budget.
        let over16kLines = (0..<64).map { "ocr-line-\($0)" }
        let over16kText = over16kLines.joined(separator: "\n")
        let over16kRegions = (0..<32).map { rIdx in
            let lineA = over16kLines[rIdx * 2]
            let lineB = over16kLines[rIdx * 2 + 1]
            let obsList = [
                OCRObservationTextInput(ordinal: 0, text: lineA, boundingBox: OCRObservationRect(x: 0, y: 0, width: 1, height: 0.4), confidence: 0.9),
                OCRObservationTextInput(ordinal: 1, text: lineB, boundingBox: OCRObservationRect(x: 0, y: 0.5, width: 1, height: 0.4), confidence: 0.9),
            ]
            return OCRObservationRegionInput(
                ordinal: rIdx,
                pixelSize: OCRObservationPixelSize(width: 10, height: 10),
                sourceRectInCapturePixels: OCRObservationRect(x: Double(rIdx * 10), y: 0, width: 10, height: 10),
                boundary: .checkedRegionInset,
                candidateTexts: [lineA, lineB],
                textObservations: obsList
            )
        }
        let over16kObs = OCRObservationAcquisition(
            fullText: over16kText,
            captureStartedMs: f.t0 + 11_600,
            captureCompletedMs: f.t0 + 11_650,
            request: OCRObservationRequestSettings(
                revision: 1, recognitionLevel: "accurate", usesLanguageCorrection: true,
                automaticallyDetectsLanguage: false, recognitionLanguages: ["en-US"]
            ),
            captureImagePixelSize: OCRObservationPixelSize(width: 1920, height: 1080),
            captureScope: .checkedWebAreaRegions,
            regions: over16kRegions
        )
        try f.captureEvent("ev-obs-over-16k", offsetMs: 11_600, text: over16kText, window: "Rollout Notes", kind: "ocr", obs: over16kObs)

        try f.captureEvent("ev-short", offsetMs: 12_000, text: "SHORT_ITEM_EV")
        try f.captureEvent("ev-local-only", offsetMs: 13_000, text: "LOCAL_ONLY_SECRET_EV " + String(repeating: "L", count: 6_000), flags: ["local-only"])

        // 1. Multi-event response fits <= 16,384 bytes, each item <= 4,000 bytes, preserves requested order, logs exact delivered count.
        let logsBeforeMulti = try f.store.count("access_log")
        let multiReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": (1...6).map { "ev-multi-\($0)" }]],
        ])
        XCTAssertEqual(multiReply.status, 200)
        let (multiPayload, multiRaw) = try toolPayloadAndRawText(multiReply.json)
        XCTAssertLessThanOrEqual(multiRaw.utf8.count, 16_384)
        XCTAssertEqual(multiPayload["truncated"] as? Bool, true)
        let multiItems = try XCTUnwrap(multiPayload["items"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(multiItems.count, 3)
        XCTAssertLessThan(multiItems.count, 6)
        let deliveredIDs = multiItems.compactMap { $0["id"] as? String }
        XCTAssertEqual(deliveredIDs, Array((1...multiItems.count).map { "ev-multi-\($0)" }))
        for item in multiItems {
            XCTAssertLessThanOrEqual(try serializedBytes(item), 4_000)
            XCTAssertEqual(item["truncated"] as? Bool, true)
        }
        let recordsAfterMulti = try f.store.accessRecords()
        XCTAssertEqual(recordsAfterMulti.count, logsBeforeMulti + 1)
        XCTAssertEqual(recordsAfterMulti.last?.resultCount, multiItems.count)

        // 2. Multibyte event stays <= 4,000 bytes and preserves extended grapheme clusters intact.
        let mbReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-multibyte"]]],
        ])
        let (mbPayload, mbRaw) = try toolPayloadAndRawText(mbReply.json)
        XCTAssertLessThanOrEqual(mbRaw.utf8.count, 16_384)
        XCTAssertEqual(mbPayload["truncated"] as? Bool, true)
        let mbItem = try XCTUnwrap((mbPayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(mbItem), 4_000)
        let mbText = try XCTUnwrap(mbItem["text"] as? String)
        XCTAssertTrue(mbText.hasPrefix("MB_HEAD "))
        XCTAssertTrue(mbText.hasSuffix("…"))
        XCTAssertEqual(String(decoding: Data(mbText.utf8), as: UTF8.self), mbText)
        let mbBodyWithoutEllipsis = String(mbText.dropLast())
        XCTAssertTrue(multibyteText.hasPrefix(mbBodyWithoutEllipsis), "Multibyte cut split a grapheme cluster")

        // 3a. Huge metadata (window + url + OCR observation) stays <= 4,000 bytes while preserving bounded window, attribution, and short text body.
        let metaReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-huge-meta"]]],
        ])
        let (metaPayload, metaRaw) = try toolPayloadAndRawText(metaReply.json)
        XCTAssertLessThanOrEqual(metaRaw.utf8.count, 16_384)
        XCTAssertEqual(metaPayload["truncated"] as? Bool, true)
        let metaItem = try XCTUnwrap((metaPayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(metaItem), 4_000)
        XCTAssertEqual(metaItem["id"] as? String, "ev-huge-meta")
        XCTAssertEqual(metaItem["app"] as? String, "SynthEditor")
        XCTAssertEqual(metaItem["kind"] as? String, "ocr")
        XCTAssertEqual(metaItem["text"] as? String, ocrBody)
        XCTAssertTrue((metaItem["window"] as? String ?? "").hasPrefix("WIN_HEAD"), "window attribution must survive alongside huge url")
        XCTAssertEqual(metaItem["truncated"] as? Bool, true)

        // 3b. Short window attribution survives oversized url AND primary text is not starved.
        let shortWinReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 121, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-short-win-huge-url"]]],
        ])
        let (shortWinPayload, _) = try toolPayloadAndRawText(shortWinReply.json)
        let shortWinItem = try XCTUnwrap((shortWinPayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(shortWinItem), 4_000)
        XCTAssertEqual(shortWinItem["window"] as? String, "Rollout Notes", "Normal window attribution must not be deleted by huge url")
        XCTAssertEqual(shortWinItem["text"] as? String, substantialBody, "Primary 2,000-char text must not be starved by huge url")
        XCTAssertEqual(shortWinItem["truncated"] as? Bool, true)

        // 3c. Under tight token_budget=4,000, OCR observation is dropped rather than starving substantial primary event text.
        let obsStarveReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 122, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-obs-starve"], "token_budget": 4_000]],
        ])
        let (obsStarvePayload, obsStarveRaw) = try toolPayloadAndRawText(obsStarveReply.json)
        XCTAssertLessThanOrEqual(obsStarveRaw.utf8.count, 4_000)
        let obsStarveItem = try XCTUnwrap((obsStarvePayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(obsStarveItem), 4_000)
        XCTAssertEqual(obsStarveItem["window"] as? String, "Rollout Notes")
        XCTAssertEqual(obsStarveItem["text"] as? String, ocrSubstantial, "Primary text must not be starved by oversized OCR observation")
        XCTAssertNil(obsStarveItem["observation"])
        XCTAssertEqual(obsStarveItem["truncated"] as? Bool, true)

        // 3d. Valid >16 KB stored OCR observation is dropped at default 16,384 budget while preserving full text and attribution.
        let storedOver16k = try XCTUnwrap(f.store.storedOCRObservationPayload(eventID: "ev-obs-over-16k"))
        XCTAssertGreaterThan(storedOver16k.utf8.count, 16_384, "Precondition: stored OCR observation must exceed 16,384 bytes")
        let over16kReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 123, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-obs-over-16k"]]],
        ])
        let (over16kPayload, over16kRaw) = try toolPayloadAndRawText(over16kReply.json)
        XCTAssertLessThanOrEqual(over16kRaw.utf8.count, 16_384)
        XCTAssertEqual(over16kPayload["truncated"] as? Bool, true)
        let over16kItem = try XCTUnwrap((over16kPayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(over16kItem), 4_000)
        XCTAssertEqual(over16kItem["id"] as? String, "ev-obs-over-16k")
        XCTAssertEqual(over16kItem["window"] as? String, "Rollout Notes")
        XCTAssertEqual(over16kItem["text"] as? String, over16kText)
        XCTAssertNil(over16kItem["observation"])
        XCTAssertEqual(over16kItem["truncated"] as? Bool, true)

        // 4. Tight token_budget (512, 100, 64) bounds complete serialized response strictly <= token_budget.
        let tight512 = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 13, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-multi-1"], "token_budget": 512]],
        ])
        let (t512Payload, t512Raw) = try toolPayloadAndRawText(tight512.json)
        XCTAssertLessThanOrEqual(t512Raw.utf8.count, 512, "token_budget=512 exceeded: \(t512Raw.utf8.count)")
        XCTAssertEqual(t512Payload["truncated"] as? Bool, true)
        let t512Items = try XCTUnwrap(t512Payload["items"] as? [[String: Any]])
        XCTAssertEqual(t512Items.count, 1)
        XCTAssertEqual(t512Items[0]["id"] as? String, "ev-multi-1")
        XCTAssertFalse((t512Items[0]["text"] as? String ?? "").isEmpty)

        // Budget too tight to fit attribution + non-empty text (100 and 64) still stays <= budget with explicit truncated=true and items=[].
        for tiny in [100, 64] {
            let tinyReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
                "jsonrpc": "2.0", "id": 14, "method": "tools/call",
                "params": ["name": "get_events", "arguments": ["ids": ["ev-multi-1"], "token_budget": tiny]],
            ])
            let (tinyPayload, tinyRaw) = try toolPayloadAndRawText(tinyReply.json)
            XCTAssertLessThanOrEqual(tinyRaw.utf8.count, tiny, "token_budget=\(tiny) exceeded: \(tinyRaw.utf8.count)")
            XCTAssertEqual(tinyPayload["truncated"] as? Bool, true)
            XCTAssertEqual((tinyPayload["items"] as? [[String: Any]])?.count, 0)
        }

        // 4b. Mixed withheld + permitted batch at default budget (permitted fits untruncated) and tight budget 64 (truncated=true, items=[]).
        let mixedDefault = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 141, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-local-only", "ev-short"]]],
        ])
        let (mdPayload, mdRaw) = try toolPayloadAndRawText(mixedDefault.json)
        XCTAssertEqual(mdPayload["localOnlyWithheld"] as? Int, 1)
        XCTAssertNil(mdPayload["truncated"])
        XCTAssertEqual((mdPayload["items"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["ev-short"])
        XCTAssertFalse(mdRaw.contains("LOCAL_ONLY_SECRET_EV"))

        let mixedTight64 = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 142, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-local-only", "ev-short"], "token_budget": 64]],
        ])
        let (mtPayload, mtRaw) = try toolPayloadAndRawText(mixedTight64.json)
        XCTAssertLessThanOrEqual(mtRaw.utf8.count, 64)
        XCTAssertEqual(mtPayload["localOnlyWithheld"] as? Int, 1)
        XCTAssertEqual(mtPayload["truncated"] as? Bool, true)
        XCTAssertEqual((mtPayload["items"] as? [[String: Any]])?.count, 0)
        XCTAssertFalse(mtRaw.contains("LOCAL_ONLY_SECRET_EV"))

        // Empty or withheld-only request at minimum budget 64 succeeds without setting truncated=true.
        let withheldMin = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 15, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-local-only"], "token_budget": 64]],
        ])
        let (wmPayload, wmRaw) = try toolPayloadAndRawText(withheldMin.json)
        XCTAssertLessThanOrEqual(wmRaw.utf8.count, 64)
        XCTAssertEqual(wmPayload["localOnlyWithheld"] as? Int, 1)
        XCTAssertEqual((wmPayload["items"] as? [[String: Any]])?.count, 0)
        XCTAssertNil(wmPayload["truncated"])
        XCTAssertFalse(wmRaw.contains("LOCAL_ONLY_SECRET_EV"))

        // Matching local positive sees ev-local-only AND still enforces the 4,000-byte per-event bound!
        let localPos = try postMCP(f.handler, token: f.localRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 16, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-local-only"]]],
        ])
        let (lpPayload, lpRaw) = try toolPayloadAndRawText(localPos.json)
        XCTAssertLessThanOrEqual(lpRaw.utf8.count, 16_384)
        XCTAssertEqual(lpPayload["localOnlyWithheld"] as? Int, 0)
        XCTAssertEqual(lpPayload["truncated"] as? Bool, true)
        let lpItem = try XCTUnwrap((lpPayload["items"] as? [[String: Any]])?.first)
        XCTAssertLessThanOrEqual(try serializedBytes(lpItem), 4_000)
        XCTAssertTrue((lpItem["text"] as? String ?? "").hasPrefix("LOCAL_ONLY_SECRET_EV"))

        // 5. Invalid token_budget values fail closed with -32602.
        let invalidBudgets: [Any] = [63, 16_385, 0, -1, true, false, 128.5, "512", NSNull()]
        for bad in invalidBudgets {
            let badReply = try postMCP(f.handler, token: f.cloudRawTok, bodyObject: [
                "jsonrpc": "2.0", "id": 17, "method": "tools/call",
                "params": ["name": "get_events", "arguments": ["ids": ["ev-short"], "token_budget": bad]],
            ])
            XCTAssertEqual((badReply.json["error"] as? [String: Any])?["code"] as? Int, -32602, "Accepted invalid token_budget: \(bad)")
            XCTAssertNil(badReply.json["result"])
        }

        // 6. Tier authorization runs BEFORE token_budget validation; unauthorized 401 writes 0 access_log rows.
        let tierBadBudget = try postMCP(f.handler, token: f.cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 18, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-short"], "token_budget": 1]],
        ])
        XCTAssertEqual((tierBadBudget.json["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertTrue(((tierBadBudget.json["error"] as? [String: Any])?["message"] as? String ?? "").contains("raw tier required"))

        let logsBeforeUnauth = try f.store.count("access_log")
        let unauth = try postMCP(f.handler, token: "invalid-token", bodyObject: [
            "jsonrpc": "2.0", "id": 19, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-short"], "token_budget": 512]],
        ])
        XCTAssertEqual(unauth.status, 401)
        XCTAssertEqual(try f.store.count("access_log"), logsBeforeUnauth)
    }
}
