import Foundation
import XCTest
@testable import MinniCore

final class DesktopSummaryContactMaskingTests: XCTestCase {
    private func postMCP(
        _ handler: MCPHandler,
        token: String?,
        bodyObject: Any
    ) throws -> (status: Int, text: String, json: [String: Any]?) {
        var headers = ["content-type": "application/json"]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = try JSONSerialization.data(withJSONObject: bodyObject)
        let reply = handler.handle(path: "/mcp", method: "POST", headers: headers, body: body, peer: "127.0.0.1")
        let text = String(decoding: reply.body, as: UTF8.self)
        let json = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
        return (reply.status, text, json)
    }

    private func toolPayload(_ json: [String: Any]?) throws -> [String: Any] {
        let result = try XCTUnwrap(json?["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let rawText = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(rawText.utf8)) as? [String: Any])
    }

    private func makeCaptured(_ input: EventInput, config: MinniConfig) throws -> CapturedContent {
        let gate = CaptureGate(config: config)
        let app = AppIdentity(bundleID: input.bundleID, name: input.app)
        let window = WindowMetadata(title: input.windowTitle, url: input.url)
        return try XCTUnwrap(gate.capture(app: app, window: window, read: { _ in input.text }))
    }

    func testCloudSummariesMaskThirdPartyContactsRespectOwnerExceptionsAndLiveConfigWithoutRestart() throws {
        // Slice 1: Public MCPHandler.handle seam (`search` & `timeline`) for cloud summary/raw vs local consumers.
        // Catches: unmasked third-party emails & phones (+, -, (), .) in cloud summary text/snippet/name/app,
        // ownerEmails exception handling, live config.json ownerEmails changes without restart, benign text preservation,
        // and local-consumer positive parity (contacts unmasked, credentials still masked).
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = [" OWNER@north-synth.test "]
        config.appDecisions = [
            "dev.synth.mail": AppDecision(decision: .allow, name: "SynthMail", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-16T10:15:00Z")
        let benign = "build 2026-12-16T10:15:00Z date 2026-12-16 port 39410 host 192.168.100.200 uuid 123e4567-e89b-12d3-a456-426614174000 sha 0123456789abcdef0123456789abcdef01234567"

        try store.insertSummary(
            id: "sum-contacts-1",
            start: t0,
            end: t0 + 60_000,
            name: "Sync peer@vendor-synth.test and (202) 555-0199",
            text: "cmprobe1 owner@north-synth.test peer@vendor-synth.test +1 202 555 0143 (202) 555-0199 202.555.0188 +44 20 7946 0192 \(benign)",
            apps: ["Mail peer@vendor-synth.test"],
            eventIDs: []
        )
        try store.insertSummary(
            id: "sum-cred-check",
            start: t0 + 1_000,
            end: t0 + 2_000,
            name: "Cred summary",
            text: "cmprobe1 token sk-proj-abcdefghijklmnop for peer@vendor-synth.test",
            apps: ["SynthMail"],
            eventIDs: []
        )

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudSumTok) = try registry.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Synthetic cloud sum", reviewBy: review)
        let (_, cloudRawTok) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Synthetic cloud raw", reviewBy: review)
        let (_, localTok) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Synthetic local", reviewBy: review)

        // Production live-config mode (config: nil) — reloads config.json without restarting handler.
        let handler = MCPHandler(store: store, registry: registry)

        // 1. Cloud tier-1 search & cloud tier-2 timeline must mask ALL third-party emails & phones in summary text/snippet/name/app,
        //    keep owner@north-synth.test unmasked, and preserve benign text verbatim.
        for (label, token, req) in [
            ("cloudSum_search", cloudSumTok, ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "search", "arguments": ["query": "cmprobe1", "limit": 20]]] as [String: Any]),
            ("cloudRaw_timeline", cloudRawTok, ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:00:00Z", "end": "2026-12-16T11:00:00Z", "limit": 20]]]),
        ] {
            let reply = try postMCP(handler, token: token, bodyObject: req)
            XCTAssertEqual(reply.status, 200, label)
            let payload = try toolPayload(reply.json)
            let items = try XCTUnwrap(payload["items"] as? [[String: Any]], label)
            let item = try XCTUnwrap(items.first(where: { $0["id"] as? String == "sum-contacts-1" }), label)
            let body = try XCTUnwrap((item["snippet"] ?? item["text"]) as? String, label)
            let name = try XCTUnwrap(item["name"] as? String, label)
            let app = try XCTUnwrap(item["app"] as? String, label)

            XCTAssertEqual(name, "Sync [masked:email] and [masked:phone]", "\(label) name")
            XCTAssertEqual(app, "Mail [masked:email]", "\(label) app")
            XCTAssertTrue(body.contains("owner@north-synth.test"), "\(label) must preserve owner email")
            XCTAssertFalse(body.contains("peer@vendor-synth.test"), "\(label) leaked third-party email")
            XCTAssertFalse(body.contains("202 555 0143"), "\(label) leaked +1 phone")
            XCTAssertFalse(body.contains("555-0199"), "\(label) leaked paren phone")
            XCTAssertFalse(body.contains("([masked:phone]"), "\(label) left stray open paren on phone")
            XCTAssertFalse(body.contains("202.555.0188"), "\(label) leaked dot-separated phone")
            XCTAssertFalse(body.contains("7946 0192"), "\(label) leaked intl phone")
            XCTAssertTrue(body.contains("[masked:email]"), "\(label) expected email mask marker")
            XCTAssertTrue(body.contains("[masked:phone]"), "\(label) expected phone mask marker")
            XCTAssertTrue(body.contains(benign), "\(label) mangled benign text: \(body)")
        }

        // 2. Local consumer positive control: sees third-party contacts unmasked in summary, while credentials stay masked.
        let localSearch = try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe1", "limit": 20]],
        ])
        XCTAssertEqual(localSearch.status, 200)
        XCTAssertTrue(localSearch.text.contains("peer@vendor-synth.test"), "Local positive must see contacts unmasked")
        XCTAssertTrue(localSearch.text.contains("202.555.0188"), "Local positive must see phone unmasked")
        XCTAssertFalse(localSearch.text.contains("sk-proj-abcdefghijklmnop"), "Local consumer must still mask credentials")
        XCTAssertTrue(localSearch.text.contains("[masked:openai-key]"))

        // 3. Live config.json changes WITHOUT restarting handler:
        //    (a) Narrow ownerEmails -> [] masks owner@north-synth.test immediately on cloud summary.
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = [] }
        let afterNarrow = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe1", "limit": 20]],
        ])
        XCTAssertEqual(afterNarrow.status, 200)
        XCTAssertFalse(afterNarrow.text.contains("owner@north-synth.test"), "Narrowing ownerEmails must mask owner email immediately without restart")

        //    (b) Widen ownerEmails -> ["peer@vendor-synth.test"] unmasks peer@vendor-synth.test and keeps owner@north-synth.test masked, while phones stay masked.
        try DataDirectory.updateConfig(at: dir) { $0.ownerEmails = ["peer@vendor-synth.test"] }
        let afterSwap = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe1", "limit": 20]],
        ])
        XCTAssertEqual(afterSwap.status, 200)
        XCTAssertTrue(afterSwap.text.contains("peer@vendor-synth.test"), "Updated ownerEmails must apply immediately without restart")
        XCTAssertFalse(afterSwap.text.contains("owner@north-synth.test"), "Removed owner email must stay masked")
        XCTAssertFalse(afterSwap.text.contains("202.555.0188"), "Phones must stay masked regardless of ownerEmails")
    }

    func testMetadataCursorsErrorsLocalOnlyFollowupsAndAnchorIdDistinction() throws {
        // Slice 2: Public MCPHandler.handle seam across search, timeline, get_events, get_conversation, and error paths.
        // Catches: contact/credential echo in JSON-RPC -32602 errors, raw contact/credential leak in base64 nextCursor
        // on timeline/get_conversation, contact leak in OCR observation metadata, local-only conversation follow-up leak,
        // withheld summary/event contacts staying hidden from cloud (with matching local positives), mid-request ownerEmails
        // narrowing on summaries, and explicit withheld-item-ID vs allowed-delta anchorId checks on timeline/get_events/search.
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@north-synth.test"]
        config.appDecisions = [
            "dev.synth.mail": AppDecision(decision: .allow, name: "SynthMail", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-16T10:15:00Z")

        // 1. Summary whose ID embeds a third-party email (cursor metadata test).
        try store.insertSummary(
            id: "sum-id-peer@vendor-synth.test",
            start: t0,
            end: t0 + 10_000,
            name: "Cursor summary",
            text: "cmprobe2 summary body owner@north-synth.test peer@vendor-synth.test",
            apps: ["SynthMail"],
            eventIDs: []
        )
        // Withheld local-only summary with synthetic contacts.
        try store.insertSummary(
            id: "sum-withheld-local",
            start: t0 + 1_000,
            end: t0 + 5_000,
            name: "Withheld summary",
            text: "cmprobe2 withheld@local-synth.test +44 20 7946 0192",
            apps: ["SynthMail"],
            eventIDs: [],
            flags: ["local-only"]
        )

        // 2. Conversation flagged local-only whose child messages are unflagged (follow-up read test).
        try store.insertConversation(
            id: "conv-local-only",
            name: "Local Chat peer@vendor-synth.test",
            type: "chat",
            created: t0,
            updated: t0 + 10_000,
            annotations: [],
            flags: ["local-only"]
        )
        try store.insertMessage(
            id: "msg-local-conv-1",
            conversationID: "conv-local-only",
            role: "user",
            created: t0 + 2_000,
            text: "cmprobe2 convsecret@local-synth.test +1 202 555 0177",
            sentiment: nil
        )

        // 3. Allowed conversation whose message ID embeds a third-party phone number (get_conversation cursor test).
        try store.insertConversation(
            id: "conv-allowed-cursor",
            name: "Allowed Chat peer@vendor-synth.test",
            type: "chat",
            created: t0,
            updated: t0 + 10_000,
            annotations: []
        )
        try store.insertMessage(
            id: "msg-202-555-0144",
            conversationID: "conv-allowed-cursor",
            role: "user",
            created: t0 + 3_000,
            text: "cmprobe2 allowed msg owner@north-synth.test peer@vendor-synth.test",
            sentiment: nil
        )

        // 4. OCR event with observation metadata containing a synthetic contact in recognitionLanguages.
        let ocrInput = EventInput(
            id: "ev-ocr-meta",
            ts: t0 + 4_000,
            app: "SynthMail",
            bundleID: "dev.synth.mail",
            windowTitle: "OCR Window",
            url: nil,
            kind: "ocr",
            text: "cmprobe2 ocr line peer@vendor-synth.test",
            source: "minni",
            flags: []
        )
        let ocrContent = try makeCaptured(ocrInput, config: config)
        let obs = OCRObservationAcquisition(
            fullText: ocrInput.text,
            captureStartedMs: t0 + 4_000,
            captureCompletedMs: t0 + 4_050,
            request: OCRObservationRequestSettings(
                revision: 1,
                recognitionLevel: "accurate",
                usesLanguageCorrection: true,
                automaticallyDetectsLanguage: false,
                recognitionLanguages: ["en-US", "lang-peer@vendor-synth.test"]
            ),
            captureImagePixelSize: OCRObservationPixelSize(width: 800, height: 600),
            captureScope: .fullWindow,
            regions: [
                OCRObservationRegionInput(
                    ordinal: 0,
                    pixelSize: OCRObservationPixelSize(width: 800, height: 600),
                    boundary: .fullWindow,
                    text: ocrInput.text,
                    textObservations: [
                        OCRObservationTextInput(
                            ordinal: 0,
                            text: ocrInput.text,
                            boundingBox: OCRObservationRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1),
                            confidence: 0.99
                        ),
                    ]
                ),
            ]
        )
        XCTAssertTrue(try store.insertCapturedEvent(ocrInput, content: ocrContent, ocrObservation: obs))

        // 5. Distinct local-only keyframe anchor + allowed delta for timeline/get_events vs search checks.
        let anchorText = "cmprobe2 local anchor base withheld@local-synth.test\n" + String(repeating: "anchorline ", count: 35)
        let anchorIn = EventInput(
            id: "local-anchor",
            ts: t0 + 20_000,
            app: "SynthMail",
            bundleID: "dev.synth.mail",
            windowTitle: "Delta Window",
            url: nil,
            kind: "ax",
            text: anchorText,
            source: "minni",
            flags: ["local-only"]
        )
        let deltaIn = EventInput(
            id: "allowed-delta",
            ts: t0 + 25_000,
            app: "SynthMail",
            bundleID: "dev.synth.mail",
            windowTitle: "Delta Window",
            url: nil,
            kind: "ax",
            text: anchorText + "\ncmprobe2 allowed delta peer@vendor-synth.test",
            source: "minni",
            flags: []
        )
        XCTAssertTrue(try store.insertCapturedEvent(anchorIn, content: try makeCaptured(anchorIn, config: config)))
        XCTAssertTrue(try store.insertCapturedEvent(deltaIn, content: try makeCaptured(deltaIn, config: config)))

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudSumTok) = try registry.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Synthetic cloud sum", reviewBy: review)
        let (_, cloudRawTok) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Synthetic cloud raw", reviewBy: review)
        let (_, localTok) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Synthetic local", reviewBy: review)
        let handler = MCPHandler(store: store, registry: registry)

        // (A) Error messages must never echo unmasked third-party contacts or credentials to cloud.
        let badStartEmail = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "errpeer@vendor-synth.test", "end": "2026-12-16T11:00:00Z"]],
        ])
        XCTAssertEqual(badStartEmail.status, 200)
        XCTAssertFalse(badStartEmail.text.contains("errpeer@vendor-synth.test"), "Error message leaked third-party email: \(badStartEmail.text)")
        XCTAssertTrue(badStartEmail.text.contains("[masked:email]"))

        let badStartPhone = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "+1 202 555 0143", "end": "2026-12-16T11:00:00Z"]],
        ])
        XCTAssertEqual(badStartPhone.status, 200)
        XCTAssertFalse(badStartPhone.text.contains("202 555 0143"), "Error message leaked phone: \(badStartPhone.text)")
        XCTAssertTrue(badStartPhone.text.contains("[masked:phone]"))

        let badStartCred = try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "sk-proj-abcdefghijklmnop", "end": "2026-12-16T11:00:00Z"]],
        ])
        XCTAssertEqual(badStartCred.status, 200)
        XCTAssertFalse(badStartCred.text.contains("sk-proj-abcdefghijklmnop"), "Local error leaked credential")
        XCTAssertTrue(badStartCred.text.contains("[masked:openai-key]"))

        // (B) nextCursor on timeline and get_conversation must never leak raw third-party contacts in base64!
        let tlCursorReply = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 13, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:15:00Z", "end": "2026-12-16T10:15:00Z", "limit": 1]],
        ])
        let tlPayload = try toolPayload(tlCursorReply.json)
        XCTAssertNil(tlPayload["nextCursor"], "Timeline nextCursor must be omitted when last.id contains a masked third-party email")

        let convCursorReply = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 14, "method": "tools/call",
            "params": ["name": "get_conversation", "arguments": ["id": "conv-allowed-cursor", "limit": 1]],
        ])
        let convCursorPayload = try toolPayload(convCursorReply.json)
        XCTAssertNil(convCursorPayload["nextCursor"], "get_conversation nextCursor must be omitted when last.id contains a masked phone")
        XCTAssertFalse(convCursorReply.text.contains("202-555-0144"), "get_conversation leaked contact-bearing message id")
        XCTAssertFalse(convCursorReply.text.contains("peer@vendor-synth.test"))
        XCTAssertTrue(convCursorReply.text.contains("owner@north-synth.test"))

        // Local positive control still gets nextCursor on get_conversation when no credential is in id.
        let localConvCursor = try toolPayload(try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 15, "method": "tools/call",
            "params": ["name": "get_conversation", "arguments": ["id": "conv-allowed-cursor", "limit": 1]],
        ]).json)
        XCTAssertNotNil(localConvCursor["nextCursor"], "Local positive should still emit nextCursor for non-credential id")

        // (C) get_events observation metadata must mask third-party contacts for cloud while keeping benign "en-US".
        let ocrReply = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 16, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-ocr-meta"]]],
        ])
        XCTAssertEqual(ocrReply.status, 200)
        XCTAssertFalse(ocrReply.text.contains("peer@vendor-synth.test"), "OCR observation metadata leaked third-party email: \(ocrReply.text)")
        XCTAssertTrue(ocrReply.text.contains("en-US"))

        // (D) Local-only conversation follow-up read must be withheld from cloud and returned to local positive.
        let cloudLocalConv = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 17, "method": "tools/call",
            "params": ["name": "get_conversation", "arguments": ["id": "conv-local-only"]],
        ])
        let cloudLocalConvPayload = try toolPayload(cloudLocalConv.json)
        XCTAssertEqual((cloudLocalConvPayload["items"] as? [[String: Any]])?.count, 0, "Local-only conversation messages must be withheld from cloud")
        XCTAssertEqual(cloudLocalConvPayload["localOnlyWithheld"] as? Int, 1)
        XCTAssertFalse(cloudLocalConv.text.contains("convsecret@local-synth.test"))

        let localLocalConv = try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 18, "method": "tools/call",
            "params": ["name": "get_conversation", "arguments": ["id": "conv-local-only"]],
        ])
        let localLocalConvPayload = try toolPayload(localLocalConv.json)
        XCTAssertEqual((localLocalConvPayload["items"] as? [[String: Any]])?.count, 1)
        XCTAssertTrue(localLocalConv.text.contains("convsecret@local-synth.test"))

        // (E) Distinguish withheld item ID ("local-anchor") vs allowed delta anchorId on timeline/get_events/search,
        //     with matching local positives.
        let cloudSearch = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 19, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe2", "limit": 50]],
        ])
        let cloudSearchItems = try XCTUnwrap(try toolPayload(cloudSearch.json)["items"] as? [[String: Any]])
        XCTAssertFalse(cloudSearchItems.contains(where: { $0["id"] as? String == "local-anchor" }))
        XCTAssertFalse(cloudSearchItems.contains(where: { $0["id"] as? String == "sum-withheld-local" }))
        XCTAssertFalse(cloudSearch.text.contains("withheld@local-synth.test"))
        let cloudSearchDelta = try XCTUnwrap(cloudSearchItems.first(where: { $0["id"] as? String == "allowed-delta" }))
        XCTAssertNil(cloudSearchDelta["anchorId"], "Cloud search hides local-only anchorId on allowed delta")

        let cloudTimeline = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 20, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:15:00Z", "end": "2026-12-16T10:20:00Z", "limit": 50]],
        ])
        let cloudTimelinePayload = try toolPayload(cloudTimeline.json)
        let cloudTimelineItems = try XCTUnwrap(cloudTimelinePayload["items"] as? [[String: Any]])
        XCTAssertFalse(cloudTimelineItems.contains(where: { $0["id"] as? String == "local-anchor" }), "Withheld local-anchor item must be absent from cloud timeline items")
        XCTAssertFalse(cloudTimelineItems.contains(where: { $0["id"] as? String == "sum-withheld-local" }), "Withheld summary item must be absent from cloud timeline items")
        XCTAssertFalse(cloudTimeline.text.contains("withheld@local-synth.test"))
        XCTAssertEqual(cloudTimelinePayload["localOnlyWithheld"] as? Int, 2)
        // Explicit distinction: allowed-delta's anchorId on timeline/get_events is preserved per existing Store.swift:789 contract (reported separately).
        let cloudTimelineDelta = try XCTUnwrap(cloudTimelineItems.first(where: { $0["id"] as? String == "allowed-delta" }))
        XCTAssertEqual(cloudTimelineDelta["anchorId"] as? String, "local-anchor")

        let cloudGetEvents = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 21, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["local-anchor", "allowed-delta"]]],
        ])
        let cloudGetEventsPayload = try toolPayload(cloudGetEvents.json)
        let cloudGetEventsItems = try XCTUnwrap(cloudGetEventsPayload["items"] as? [[String: Any]])
        XCTAssertEqual(cloudGetEventsItems.map { $0["id"] as? String }, ["allowed-delta"])
        XCTAssertEqual(cloudGetEventsItems.first?["anchorId"] as? String, "local-anchor")
        XCTAssertEqual(cloudGetEventsPayload["localOnlyWithheld"] as? Int, 1)
        XCTAssertFalse(cloudGetEvents.text.contains("withheld@local-synth.test"))
        XCTAssertFalse(cloudGetEvents.text.contains("peer@vendor-synth.test"))

        // Matching local positives on BOTH timeline and get_events see withheld summary & local-anchor item + unmasked contacts.
        let localTimeline = try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 23, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:15:00Z", "end": "2026-12-16T10:20:00Z", "limit": 50]],
        ])
        let localTimelineItems = try XCTUnwrap(try toolPayload(localTimeline.json)["items"] as? [[String: Any]])
        XCTAssertTrue(localTimelineItems.contains(where: { $0["id"] as? String == "local-anchor" }), "Local positive timeline must see local-anchor")
        XCTAssertTrue(localTimelineItems.contains(where: { $0["id"] as? String == "sum-withheld-local" }), "Local positive timeline must see withheld summary")
        XCTAssertTrue(localTimeline.text.contains("withheld@local-synth.test"))
        XCTAssertTrue(localTimeline.text.contains("peer@vendor-synth.test"))

        let localGetEvents = try postMCP(handler, token: localTok, bodyObject: [
            "jsonrpc": "2.0", "id": 22, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["local-anchor", "allowed-delta"]]],
        ])
        let localGetEventsItems = try XCTUnwrap(try toolPayload(localGetEvents.json)["items"] as? [[String: Any]])
        XCTAssertEqual(localGetEventsItems.map { $0["id"] as? String }, ["local-anchor", "allowed-delta"])
        XCTAssertTrue(localGetEvents.text.contains("withheld@local-synth.test"))
    }

    func testInternationalParenPhoneTruncationBoundaryMidRequestNarrowingAndContactAnchor() throws {
        // Slice 2b: Public MCPHandler.handle + TextMask seam for edge cases:
        // (1) UK/EU single-digit trunk code "+44 (0) 20 7946 0192", "tel:+1-202-555-0143", "mailto:peer+tag@sub.vendor-synth.test"
        // (2) Contact straddling the 2,000-character summary truncation boundary (must mask BEFORE prefix(2000))
        // (3) Mid-request ownerEmails narrowing on cloud summary search (403, zero leaked owner email, zero access_log)
        // (4) Allowed delta whose local-only anchorId itself embeds a third-party email -> masked inside anchorId for cloud
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@north-synth.test"]
        config.appDecisions = [
            "dev.synth.mail": AppDecision(decision: .allow, name: "SynthMail", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-16T10:15:00Z")

        let pad = String(repeating: "a", count: 1_985)
        try store.insertSummary(
            id: "sum-edge-contacts",
            start: t0,
            end: t0 + 10_000,
            name: "Edge contacts",
            text: "cmprobe2b uk +44 (0) 20 7946 0192 tel:+1-202-555-0143 mailto:peer+tag@sub.vendor-synth.test owner@north-synth.test",
            apps: ["SynthMail"],
            eventIDs: []
        )
        try store.insertSummary(
            id: "sum-trunc-boundary",
            start: t0 + 1_000,
            end: t0 + 2_000,
            name: "Boundary summary",
            text: "cmprobe2b \(pad) boundarypeer@vendor-synth.test trailing",
            apps: ["SynthMail"],
            eventIDs: []
        )
        let anchorText = "cmprobe2b anchor base\n" + String(repeating: "line ", count: 60)
        let anchorIn = EventInput(
            id: "local-anchor-peer@vendor-synth.test",
            ts: t0 + 5_000,
            app: "SynthMail",
            bundleID: "dev.synth.mail",
            windowTitle: "ContactAnchorWin",
            url: nil,
            kind: "ax",
            text: anchorText,
            source: "minni",
            flags: ["local-only"]
        )
        let deltaIn = EventInput(
            id: "delta-contact-anchor",
            ts: t0 + 10_000,
            app: "SynthMail",
            bundleID: "dev.synth.mail",
            windowTitle: "ContactAnchorWin",
            url: nil,
            kind: "ax",
            text: anchorText + "\ncmprobe2b delta body",
            source: "minni",
            flags: []
        )
        XCTAssertTrue(try store.insertCapturedEvent(anchorIn, content: try makeCaptured(anchorIn, config: config)))
        XCTAssertTrue(try store.insertCapturedEvent(deltaIn, content: try makeCaptured(deltaIn, config: config)))

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (_, cloudSumTok) = try registry.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Edge cloud sum", reviewBy: review)
        let (_, cloudRawTok) = try registry.add(client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false, termsNote: "Edge cloud raw", reviewBy: review)
        let handler = MCPHandler(store: store, registry: registry)

        let edgeReply = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 30, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe2b", "limit": 10]],
        ])
        XCTAssertEqual(edgeReply.status, 200)
        let items = try XCTUnwrap(try toolPayload(edgeReply.json)["items"] as? [[String: Any]])
        let edgeItem = try XCTUnwrap(items.first(where: { $0["id"] as? String == "sum-edge-contacts" }))
        XCTAssertEqual(
            edgeItem["snippet"] as? String,
            "cmprobe2b uk [masked:phone] tel:[masked:phone] mailto:[masked:email] owner@north-synth.test"
        )
        let truncItem = try XCTUnwrap(items.first(where: { $0["id"] as? String == "sum-trunc-boundary" }))
        let truncSnippet = try XCTUnwrap(truncItem["snippet"] as? String)
        XCTAssertFalse(truncSnippet.contains("boundarypeer"), "Email straddling 2000-char boundary must be masked before truncation")
        XCTAssertEqual(truncItem["truncated"] as? Bool, true)

        // Contact embedded inside delta's anchorId is masked for cloud get_events.
        let anchorDeltaReply = try postMCP(handler, token: cloudRawTok, bodyObject: [
            "jsonrpc": "2.0", "id": 31, "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["delta-contact-anchor"]]],
        ])
        XCTAssertEqual(anchorDeltaReply.status, 200)
        XCTAssertFalse(anchorDeltaReply.text.contains("peer@vendor-synth.test"))
        let deltaItem = try XCTUnwrap((try toolPayload(anchorDeltaReply.json)["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(deltaItem["anchorId"] as? String, "[masked:email]")

        // Mid-request ownerEmails narrowing on cloud summary search -> 403, zero leaked owner email, zero access_log delta.
        let logsBefore = try store.count("access_log")
        handler.beforeDeliveryHook = {
            _ = try? DataDirectory.updateConfig(at: dir) { $0.ownerEmails = [] }
        }
        defer { handler.beforeDeliveryHook = nil }
        let narrowedMidFlight = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 32, "method": "tools/call",
            "params": ["name": "search", "arguments": ["query": "cmprobe2b", "limit": 10]],
        ])
        XCTAssertEqual(narrowedMidFlight.status, 403)
        XCTAssertFalse(narrowedMidFlight.text.contains("owner@north-synth.test"))
        XCTAssertEqual(try store.count("access_log"), logsBefore)
    }

    func testReviewHardeningBenignUUIDsUnicodePhonesDirectCallErrorsAndCursorPreservation() throws {
        // Slice 4 (Standards Blocking #1, Important #1 & Spec Blocking #1, Important #2-#3):
        // (1) Standard UUIDv4 IDs with all-decimal groups stay unmasked and preserve timeline nextCursor.
        // (2) Protected benign spans (UUIDs, ISO dates/timestamps, single-dot decimals/coords, IPv4/IPv4:port, short ports, hex SHAs) stay untouched.
        // (3) Strict-superset 9+ digit masking plus Unicode/slash/dot/trunk/adjacent phone formats mask cleanly without shadowing or truncation.
        // (4) Direct MCPHandler.call(...) masks third-party contacts and credentials in thrown MinniError messages.
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        var config = MinniConfig()
        config.ownerEmails = ["owner@north-synth.test"]
        config.appDecisions = [
            "dev.synth.mail": AppDecision(decision: .allow, name: "SynthMail", decidedAt: 1, source: .prompt),
        ]
        try DataDirectory.updateConfig(at: dir) { $0 = config }

        let store = try EventStore(directory: dir)
        let t0 = try Clock.parse("2026-12-16T10:15:00Z")

        let trickyUUID = "a1b2c3d4-1234-4567-8901-abcdef123456"
        let benignCases = [
            "12345678-1234-4a56-8b89-426614174000",
            "123e4567-1234-4567-8901-abcdef012345",
            "123e4567-e89b-42d3-8456-426614174000",
            trickyUUID,
            "uuid_a1b2c3df-1234-4567-8901-abcdef123456",
            "id_a1b2c3da-1234-4567-8901-abcdef123456",
            "2026-12-16 10:15:00",
            "2026-12-16T10:15:00Z",
            "2026-12-16 - 2026-12-17",
            "3.1415926535",
            "0.000123456",
            "lat 37.7749295 lon -122.4194155",
            "37.7749295 -122.4194155",
            "192.168.1.1:8080",
            "192.168.1.1 8080",
            "192.168.100.200 39410",
            "port 39410",
            "git 0123456789abcdef0123456789abcdef01234567",
        ]
        for benign in benignCases {
            XCTAssertEqual(TextMask.thirdPartyContacts(benign, ownerEmails: ["owner@north-synth.test"]), benign, "Benign text mangled: \(benign)")
        }

        // Pin both existing 9+ digit recipient rules (no narrowing, shadowing, or truncation regressions) and extended desktop formats.
        let phoneCases: [(String, String)] = [
            ("2025550143", "[masked:phone]"),
            ("+1 2025550143", "[masked:phone]"),
            ("202 555-0143", "[masked:phone]"),
            ("0161 496 0000", "[masked:phone]"),
            ("07911 123456", "[masked:phone]"),
            ("030 12345678", "[masked:phone]"),
            ("+31 6 12345678", "[masked:phone]"),
            ("+91 98765 43210", "[masked:phone]"),
            ("+49 (0)30-12345678", "[masked:phone]"),
            ("+41 (0) 44 123 45 67", "[masked:phone]"),
            ("+41 (0) 79 123 45 67", "[masked:phone]"),
            ("+46 (0) 70 123 45 67", "[masked:phone]"),
            ("+49 (0) 30 123 45 67", "[masked:phone]"),
            ("+49 (0) 30 123 456 78", "[masked:phone]"),
            ("+7 9 123 456 789", "[masked:phone]"),
            ("+1 2 345 678 901", "[masked:phone]"),
            ("+1 2 345 678 90", "[masked:phone]"),
            ("(01) 23-456-7890", "[masked:phone]"),
            ("(02) 345 678 90", "[masked:phone]"),
            ("(02) 345 678-90", "[masked:phone]"),
            ("(123) 45 678-90", "[masked:phone]"),
            ("+49 (0) 30 1234-5678", "[masked:phone]"),
            ("+49 (0)30 1234-5678", "[masked:phone]"),
            ("+44 (0) 20 7946-0192", "[masked:phone]"),
            ("+44 (0) 7911 123 456", "[masked:phone]"),
            ("+49 (0) 170 123 45 67", "[masked:phone]"),
            ("+46 8 123 456 78", "[masked:phone]"),
            ("+49 30 123 456 78", "[masked:phone]"),
            ("+49 30 123 456 7890", "[masked:phone]"),
            ("(202) 555.0199", "[masked:phone]"),
            ("1 (202) 555.0199", "[masked:phone]"),
            ("+1 (202) 555.0199", "[masked:phone]"),
            ("(202).555.0199", "[masked:phone]"),
            ("+1.2025550143", "[masked:phone]"),
            ("+1.202 555 0199", "[masked:phone]"),
            ("+1.202-555-0199", "[masked:phone]"),
            ("+44.20 7946 0192", "[masked:phone]"),
            ("1.202-555-0199", "[masked:phone]"),
            ("1.202 555 0199", "[masked:phone]"),
            ("+33.1.42.68.53.00", "[masked:phone]"),
            ("+1.202.212.123", "[masked:phone]"),
            ("(202) 555-0199 and +41 (0) 44 123 45 67", "[masked:phone] and [masked:phone]"),
            ("+1 202 555 0143 0161 496 0000", "[masked:phone] [masked:phone]"),
            ("+1 202 555 0143 07911 123456", "[masked:phone] [masked:phone]"),
            ("+1\u{00A0}202\u{00A0}555\u{2011}0143", "[masked:phone]"),
            ("(202) 555\u{2013}0199", "[masked:phone]"),
            ("202\u{2011}555\u{2011}0199", "[masked:phone]"),
            ("1 (202) 555-0199", "[masked:phone]"),
            ("0044 (0) 20 7946 0192", "[masked:phone]"),
            ("+44 20 (7946) 0192", "[masked:phone]"),
            ("030/12345678", "[masked:phone]"),
            ("+49 30 / 1234567", "[masked:phone]"),
            ("+33 1 42 68 53 00", "[masked:phone]"),
            ("phone_202-555-0199", "phone_[masked:phone]"),
            ("+1 202 555 0143 2026-12-16", "[masked:phone] 2026-12-16"),
            ("(202) 555-0199 202.555.0188", "[masked:phone] [masked:phone]"),
            ("+1 202 555 0143 202.555.0188", "[masked:phone] [masked:phone]"),
            ("+1 202 555 0143 202-555-0199", "[masked:phone] [masked:phone]"),
            ("+1-202-555-0143 202-555-0199", "[masked:phone] [masked:phone]"),
            ("+1 202 555 0143 / 202-555-0199", "[masked:phone] / [masked:phone]"),
            ("+44 20 7946 0192 202-555-0199", "[masked:phone] [masked:phone]"),
            ("+1 202 555 0143, 94105", "[masked:phone], 94105"),
            ("+1 202 555 0143 94105", "[masked:phone]"),
            ("202.555.0188 10:15", "[masked:phone] 10:15"),
            ("202.555.0188 2026", "[masked:phone] 2026"),
            ("Call 202.555.0188 42 Main St", "Call [masked:phone] 42 Main St"),
            ("202.555.0188 - 202.555.0199", "[masked:phone] - [masked:phone]"),
            ("202.555.0188/202.555.0199", "[masked:phone]/[masked:phone]"),
            ("202.555.0188 - 202-555-0199", "[masked:phone] - [masked:phone]"),
            ("(202) 555.0199 42", "[masked:phone] 42"),
            ("+1.202.555.0199 2026", "[masked:phone] 2026"),
            ("+33.1.42.68.53.00 10:15", "[masked:phone] 10:15"),
            ("030/123456 42", "[masked:phone] 42"),
            ("030/12345678 10:15", "[masked:phone] 10:15"),
            ("+49 30 / 1234567 10:15", "[masked:phone] 10:15"),
            ("+49 (0) 221 123 45678", "[masked:phone]"),
            ("0049 (0) 30 123 45678", "[masked:phone]"),
            ("+44 (0) 7911 123 45678", "[masked:phone]"),
            ("+91 (0) 22 2345 67890", "[masked:phone]"),
            ("030 123456 78901", "[masked:phone]"),
            ("(02) 771 5007 29748", "[masked:phone]"),
            ("+49 30 123456  78", "[masked:phone]"),
            ("+49 30 123456 (7890)", "[masked:phone])"),
            ("+49 30 123456 - (78)", "[masked:phone])"),
            ("030 123456--78", "[masked:phone]"),
            ("001.2025550143", "[masked:phone]"),
            ("0049.30 12345678", "[masked:phone]"),
            ("0044.20 7946-0192", "[masked:phone]"),
            ("0044.20 (7946) 0192", "[masked:phone]"),
            ("0033.1 42 68 53 00", "[masked:phone]"),
            ("0041.44 123 45 67", "0041.[masked:phone]"),
            ("0049.30 / 1234567", "[masked:phone]"),
            ("1.202 555-0199", "[masked:phone]"),
            ("1.202 (555) 0199", "1.[masked:phone]"),
            ("202-555-0199 202 555 0188", "[masked:phone] [masked:phone]"),
            ("202 555 0199 202 555 0188", "[masked:phone] [masked:phone]"),
            ("1-800-555-0199", "[masked:phone]"),
            ("1-202-555-0199", "[masked:phone]"),
            ("1.202.555.0199", "[masked:phone]"),
            ("1 202 555 0199", "[masked:phone]"),
            ("1(202)555-0199", "[masked:phone]"),
            ("+49 (0)30 12345678", "[masked:phone]"),
        ]
        for (input, expected) in phoneCases {
            XCTAssertEqual(TextMask.thirdPartyContacts(input, ownerEmails: ["owner@north-synth.test"]), expected, "Phone case failed: \(input)")
        }

        // Tricky UUIDv4 as summary ID must NOT be corrupted and MUST emit nextCursor on timeline.
        try store.insertSummary(
            id: trickyUUID,
            start: t0,
            end: t0 + 5_000,
            name: "UUID summary",
            text: "cmprobe4 benign \(benignCases.joined(separator: " | "))",
            apps: ["SynthMail"],
            eventIDs: []
        )

        let registry = try ConsumerRegistry(directory: dir)
        let review = Clock.iso(Clock.milliseconds() + 86_400_000)
        let (cloudSum, cloudSumTok) = try registry.add(client: "grok", provider: "xai", tiers: ["summaries"], local: false, termsNote: "Hardening cloud", reviewBy: review)
        let (localCons, _) = try registry.add(client: "hermes", provider: "ollama", tiers: ["summaries", "raw"], local: true, termsNote: "Hardening local", reviewBy: review)
        let handler = MCPHandler(store: store, registry: registry)

        let tlReply = try postMCP(handler, token: cloudSumTok, bodyObject: [
            "jsonrpc": "2.0", "id": 40, "method": "tools/call",
            "params": ["name": "timeline", "arguments": ["start": "2026-12-16T10:15:00Z", "end": "2026-12-16T10:16:00Z", "limit": 1]],
        ])
        let tlPayload = try toolPayload(tlReply.json)
        let tlItems = try XCTUnwrap(tlPayload["items"] as? [[String: Any]])
        XCTAssertEqual(tlItems.first?["id"] as? String, trickyUUID, "UUIDv4 item.id must not be corrupted")
        XCTAssertNotNil(tlPayload["nextCursor"], "UUIDv4 item.id must not drop timeline nextCursor")

        // Direct MCPHandler.call(...) must mask contacts & credentials in thrown MinniError messages.
        XCTAssertThrowsError(try handler.call("timeline", args: ["start": "directpeer@vendor-synth.test", "end": "2026-12-16T11:00:00Z"], consumer: cloudSum)) { error in
            let msg = String(describing: error)
            XCTAssertFalse(msg.contains("directpeer@vendor-synth.test"), "Direct call error leaked email: \(msg)")
            XCTAssertTrue(msg.contains("[masked:email]"), "Direct call error missing mask: \(msg)")
        }
        XCTAssertThrowsError(try handler.call("timeline", args: ["start": "+1 202 555 0143", "end": "2026-12-16T11:00:00Z"], consumer: cloudSum)) { error in
            let msg = String(describing: error)
            XCTAssertFalse(msg.contains("202 555 0143"), "Direct call error leaked phone: \(msg)")
            XCTAssertTrue(msg.contains("[masked:phone]"))
        }
        XCTAssertThrowsError(try handler.call("timeline", args: ["start": "sk-proj-abcdefghijklmnop", "end": "2026-12-16T11:00:00Z"], consumer: localCons)) { error in
            let msg = String(describing: error)
            XCTAssertFalse(msg.contains("sk-proj-abcdefghijklmnop"), "Direct local call error leaked credential: \(msg)")
            XCTAssertTrue(msg.contains("[masked:openai-key]"))
        }
    }
}
