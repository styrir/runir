import Foundation
import XCTest
@testable import MinniCore

final class MCPInteropTests: XCTestCase {
    private func fixture(bundleInfo: [String: Any]? = nil) throws -> (MCPHandler, String) {
        let directory = try temporary(self)
        let store = try EventStore(directory:directory)
        let registry = try ConsumerRegistry(directory:directory)
        let (_, token) = try registry.add(client:"codex",provider:"openai",tiers:["summaries","raw"],local:false,termsNote:"Synthetic terms reviewed",reviewBy:Clock.iso(Clock.milliseconds()+86_400_000))
        let handler = MCPHandler(store: store, registry: registry, config: MinniConfig(),
                                 now: { Clock.milliseconds() }, systemTimeZone: { .current }, bundleInfo: bundleInfo)
        return (handler, token)
    }

    private func post(_ handler: MCPHandler, _ token: String, _ message: Any) throws -> HTTPReply {
        handler.handle(path:"/mcp",method:"POST",headers:[
            "content-type":"application/json",
            "accept":"application/json, text/event-stream",
            "mcp-protocol-version":"2025-06-18",
            "authorization":"Bearer \(token)"
        ],body:try JSONSerialization.data(withJSONObject:message),peer:"127.0.0.1")
    }

    private func object(_ reply: HTTPReply) throws -> [String:Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with:reply.body) as? [String:Any])
    }

    func testInitializedNotificationHasAcceptedEmptyReply() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","method":"notifications/initialized"])
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
        let unknown = try post(handler,token,["jsonrpc":"2.0","method":"notifications/unknown"])
        XCTAssertEqual(unknown.status,202)
        XCTAssertTrue(unknown.body.isEmpty)
    }

    func testClientResponseHasAcceptedEmptyReply() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","id":9,"result":[:]])
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testInitializeEchoesSupportedVersions() throws {
        let (handler,token) = try fixture(bundleInfo: ["RunirReleaseTag": "v2.3.4-rc.7", "CFBundleShortVersionString": "2.3.4"])
        for version in ["2025-06-18","2025-03-26"] {
            let reply = try post(handler,token,["jsonrpc":"2.0","id":"init","method":"initialize","params":["protocolVersion":version]])
            XCTAssertEqual(reply.status,200)
            let result = try XCTUnwrap(object(reply)["result"] as? [String:Any])
            XCTAssertEqual(result["protocolVersion"] as? String,version)
            XCTAssertNotNil((result["capabilities"] as? [String:Any])?["tools"])
            XCTAssertEqual((result["serverInfo"] as? [String:Any])?["name"] as? String,"minni")
            XCTAssertEqual((result["serverInfo"] as? [String:Any])?["version"] as? String, "2.3.4-rc.7")
        }
    }

    func testInitializeUnsupportedVersionReturnsLatest() throws {
        let (handler,token) = try fixture(bundleInfo: ["CFBundleShortVersionString": "1.2.3"])
        let reply = try post(handler,token,["jsonrpc":"2.0","id":1,"method":"initialize","params":["protocolVersion":"2099-01-01"]])
        let result = try XCTUnwrap(object(reply)["result"] as? [String:Any])
        XCTAssertEqual(result["protocolVersion"] as? String,"2025-06-18")
        XCTAssertEqual((result["serverInfo"] as? [String:Any])?["version"] as? String, "1.2.3")
    }

    func testGetWithoutContentLengthReturnsMethodNotAllowed() throws {
        let (handler,_) = try fixture()
        let server = MCPHTTPServer(handler:handler)
        let reply = try XCTUnwrap(server.parse(Data("GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n".utf8),peer:"127.0.0.1"))
        XCTAssertEqual(reply.status,405)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testWirePostNotificationReturnsAcceptedEmptyBody() throws {
        let (handler,token) = try fixture()
        let server = MCPHTTPServer(handler:handler)
        let body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
        let request = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nMCP-Protocol-Version: 2025-06-18\r\nAuthorization: Bearer \(token)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let reply = try XCTUnwrap(server.parse(Data(request.utf8),peer:"127.0.0.1"))
        XCTAssertEqual(reply.status,202)
        XCTAssertTrue(reply.body.isEmpty)
    }

    func testUnknownRequestMethodKeepsId() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,["jsonrpc":"2.0","id":"missing","method":"does/not/exist"])
        XCTAssertEqual(reply.status,200)
        let message = try object(reply)
        XCTAssertEqual(message["id"] as? String,"missing")
        XCTAssertEqual((message["error"] as? [String:Any])?["code"] as? Int,-32601)
    }

    func testBatchProcessesRequestsAndIgnoresNotifications() throws {
        let (handler,token) = try fixture()
        let reply = try post(handler,token,[
            ["jsonrpc":"2.0","method":"notifications/initialized"],
            ["jsonrpc":"2.0","id":3,"method":"ping"]
        ])
        XCTAssertEqual(reply.status,200)
        let messages = try XCTUnwrap(JSONSerialization.jsonObject(with:reply.body) as? [[String:Any]])
        XCTAssertEqual(messages.count,1)
        XCTAssertEqual(messages[0]["id"] as? Int,3)
        XCTAssertNotNil(messages[0]["result"])
        let notifications = try post(handler,token,[["jsonrpc":"2.0","method":"notifications/initialized"]])
        XCTAssertEqual(notifications.status,202)
        XCTAssertTrue(notifications.body.isEmpty)
        let empty = try post(handler,token,[Any]())
        XCTAssertEqual(empty.status,400)
        XCTAssertEqual((try object(empty)["error"] as? [String:Any])?["code"] as? Int,-32600)
    }

    func testInitializeInstructionsAndReadOnlyDesktopTools() throws {
        let (handler, token) = try fixture()
        let initReply = try post(handler, token, ["jsonrpc": "2.0", "id": "init-desc", "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        XCTAssertEqual(initReply.status, 200)
        let initResult = try XCTUnwrap(object(initReply)["result"] as? [String: Any])
        XCTAssertEqual((initResult["serverInfo"] as? [String: Any])?["version"] as? String, "0.0.0-dev")
        let instructions = try XCTUnwrap(initResult["instructions"] as? String)
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("desktop"), "instructions must identify desktop screen/page/window recall")
        XCTAssertTrue(instructions.contains("timeline"), "instructions must route time-based questions to timeline")
        XCTAssertTrue(instructions.contains("search"), "instructions must explain search")
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("untrusted"), "instructions must warn screen text is untrusted")
        XCTAssertTrue(instructions.contains("minus 1 ms") || instructions.contains("23:59:59.999"), "instructions must document inclusive next-midnight-minus-1ms end boundary for named days")
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("never guess"), "instructions must forbid guessing the owner timezone")
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("ambient"), "instructions must forbid guessing from ambient timezone")
        XCTAssertTrue(instructions.contains(#"day: "yesterday""#), "instructions must route a named day to Minni's own resolution")
        XCTAssertTrue(instructions.contains("this Mac"), "instructions must say the day comes from this Mac's clock and timezone")
        XCTAssertTrue(instructions.contains("do not ask for the timezone"), "a routine yesterday must not require asking the user")
        XCTAssertTrue(instructions.contains("For any other day") && instructions.contains("ask the user for it"), "for other days an unknown timezone must be asked for, not guessed")
        XCTAssertFalse(instructions.contains("America/Chicago"), "the example zone must not be the zone the trials state")
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("substitute"), "instructions must forbid substituting another store when trusted boundaries are missing")
        XCTAssertTrue(instructions.localizedCaseInsensitiveContains("vague"), "instructions must reserve widening for genuinely vague ranges")
        XCTAssertNil(instructions.range(of: #"20\d{2}-\d{2}-\d{2}"#, options: .regularExpression), "instructions must not embed a concrete calendar date")
        XCTAssertTrue(instructions.contains("never add AM or PM"), "instructions must say localTime is copied as written, not converted to a 12-hour clock")
        XCTAssertTrue(instructions.contains("localOnlyWithheld"), "instructions must say to tell the user when local-only items were withheld")
        XCTAssertTrue(instructions.contains("the same count on every page"), "instructions must say the withheld count covers the whole range so pages are not added up")

        let listReply = try post(handler, token, ["jsonrpc": "2.0", "id": "list-ro", "method": "tools/list", "params": [:]])
        XCTAssertEqual(listReply.status, 200)
        let listResult = try XCTUnwrap(object(listReply)["result"] as? [String: Any])
        let tools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), Set(["timeline", "search", "get_events", "get_conversation"]))
        for tool in tools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let annotations = try XCTUnwrap(tool["annotations"] as? [String: Any], "missing read-only annotations on \(name)")
            XCTAssertEqual(annotations["readOnlyHint"] as? Bool, true, name)
            XCTAssertEqual(annotations["destructiveHint"] as? Bool, false, name)
            XCTAssertEqual(annotations["idempotentHint"] as? Bool, true, name)
            XCTAssertEqual(annotations["openWorldHint"] as? Bool, false, name)
            let desc = try XCTUnwrap(tool["description"] as? String)
            XCTAssertNil(desc.range(of: #"20\d{2}-\d{2}-\d{2}"#, options: .regularExpression), "\(name) description must not embed a concrete calendar date")
            XCTAssertFalse(String(describing: tool).contains("America/Chicago"), "\(name) must not use the zone the trials state as its example")
            if name == "get_events" || name == "get_conversation" {
                XCTAssertTrue(desc.contains("to timeline or search"), "\(name) takes no day, so its description must point the day form at timeline or search")
            }
            if name == "timeline" || name == "search" {
                XCTAssertTrue(desc.localizedCaseInsensitiveContains("desktop"), "\(name) description must name desktop screen/page recall")
                XCTAssertTrue(desc.contains(#"day: "yesterday""#), "\(name) description must route a named day to Minni's own resolution")
                XCTAssertFalse(desc.contains("prefer timeline(start, end)"), "\(name) description must not route yesterday to caller-computed bounds")
                XCTAssertTrue(desc.contains("never add AM or PM"), "\(name) description must say localTime is copied as written")
                XCTAssertTrue(desc.localizedCaseInsensitiveContains("ambient"), "\(name) description must forbid guessing from ambient timezone")
                let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
                let props = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
                XCTAssertEqual(props["day"]?["enum"] as? [String], ["yesterday"], "\(name).day must accept only yesterday")
                XCTAssertEqual(props["timezone"]?["type"] as? String, "string", "\(name).timezone must be a string")
                // Hosts rewrite or refuse top-level combinators, so the either/or rule is stated in text
                // and enforced by Minni rather than by anyOf.
                XCTAssertNil(schema["anyOf"], "\(name) schema must not use a top-level combinator")
                XCTAssertNil(schema["oneOf"], "\(name) schema must not use a top-level combinator")
                if name == "timeline" {
                    XCTAssertTrue(desc.contains("Pass either day, or start and end"), "timeline must state its either/or rule")
                }
                let startDesc = try XCTUnwrap(props["start"]?["description"] as? String, "\(name).start must document ISO 8601 format")
                let endDesc = try XCTUnwrap(props["end"]?["description"] as? String, "\(name).end must document ISO 8601 format")
                XCTAssertTrue(startDesc.contains("YYYY-MM-DDTHH:MM:SSZ"), "\(name).start must document symbolic ISO 8601 format")
                XCTAssertTrue(endDesc.contains("YYYY-MM-DDTHH:MM:SSZ"), "\(name).end must document symbolic ISO 8601 format")
                XCTAssertNil(startDesc.range(of: #"20\d{2}-\d{2}-\d{2}"#, options: .regularExpression), "\(name).start must not embed a concrete calendar date")
                XCTAssertNil(endDesc.range(of: #"20\d{2}-\d{2}-\d{2}"#, options: .regularExpression), "\(name).end must not embed a concrete calendar date")
            }
        }

        // Summaries-only (non-raw) desktop consumers must NOT be instructed to call get_events.
        let summaryDir = try temporary(self)
        let summaryStore = try EventStore(directory: summaryDir)
        let summaryRegistry = try ConsumerRegistry(directory: summaryDir)
        let (_, summaryToken) = try summaryRegistry.add(
            client: "codex",
            provider: "openai",
            tiers: ["summaries"],
            local: false,
            termsNote: "Synthetic summary-only terms",
            reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000)
        )
        let summaryHandler = MCPHandler(store: summaryStore, registry: summaryRegistry, config: MinniConfig())
        let summaryInit = try post(summaryHandler, summaryToken, ["jsonrpc": "2.0", "id": "init-sum", "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        XCTAssertEqual(summaryInit.status, 200)
        let summaryResult = try XCTUnwrap(object(summaryInit)["result"] as? [String: Any])
        let summaryInstructions = try XCTUnwrap(summaryResult["instructions"] as? String)
        XCTAssertTrue(summaryInstructions.contains("timeline"))
        XCTAssertFalse(summaryInstructions.contains("get_events"), "non-raw consumer instructions must not advertise get_events")
        XCTAssertTrue(summaryInstructions.contains(#"day: "yesterday""#), "non-raw consumer instructions must route a named day to Minni's own resolution")
        XCTAssertTrue(summaryInstructions.localizedCaseInsensitiveContains("truncat"))

        let summaryList = try post(summaryHandler, summaryToken, ["jsonrpc": "2.0", "id": "list-sum", "method": "tools/list", "params": [:]])
        XCTAssertEqual(summaryList.status, 200)
        let summaryTools = try XCTUnwrap((object(summaryList)["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(summaryTools.compactMap { $0["name"] as? String }), Set(["timeline", "search"]))
        for tool in summaryTools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let desc = try XCTUnwrap(tool["description"] as? String)
            XCTAssertFalse(desc.contains("get_events"), "non-raw \(name) description must not recommend get_events")
            XCTAssertTrue(desc.contains("local timezone"), "non-raw \(name) description must preserve local timezone guidance")
            XCTAssertTrue(desc.contains("Widen the range"), "non-raw \(name) description must preserve Widen the range guidance")
            XCTAssertTrue(desc.contains(#"day: "yesterday""#), "non-raw \(name) description must route a named day to Minni's own resolution")
        }
        XCTAssertTrue(summaryInstructions.contains("never assume UTC"), "instructions must forbid assuming UTC as the owner's timezone")

        let summaryDeniedRaw = try post(summaryHandler, summaryToken, [
            "jsonrpc": "2.0",
            "id": "call-sum-raw",
            "method": "tools/call",
            "params": ["name": "get_events", "arguments": ["ids": ["ev-1"]]],
        ])
        XCTAssertEqual(summaryDeniedRaw.status, 200)
        let deniedError = try XCTUnwrap(object(summaryDeniedRaw)["error"] as? [String: Any])
        XCTAssertEqual(deniedError["code"] as? Int, -32602)

        // Deterministic 25h DST local-day inclusive-millisecond boundary check:
        // ending at 23:59:59 drops final-second fixtures; inclusive next midnight admits next day;
        // next local midnight minus 1 ms (23:59:59.999) captures both final-second fixtures and excludes next day.
        let dstDir = try temporary(self)
        let dstStore = try EventStore(directory: dstDir)
        let dstRegistry = try ConsumerRegistry(directory: dstDir)
        let (_, dstToken) = try dstRegistry.add(
            client: "codex", provider: "openai", tiers: ["summaries", "raw"], local: false,
            termsNote: "Synthetic DST boundary test", reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000)
        )
        let dstConfig = MinniConfig()
        let dstHandler = MCPHandler(store: dstStore, registry: dstRegistry, config: dstConfig)
        let startLocalDay = "2026-11-01T00:00:00.000-04:00"
        let endSecTruncated = "2026-11-01T23:59:59-05:00"
        let endMinus1Ms = "2026-11-01T23:59:59.999-05:00"
        let endNextMidnight = "2026-11-02T00:00:00.000-05:00"
        // Confirm 25-hour local calendar day (90,000,000 ms) minus 1 ms
        XCTAssertEqual(try Clock.parse(endNextMidnight) - (try Clock.parse(startLocalDay)), 25 * 3600 * 1000)
        XCTAssertEqual(try Clock.parse(endMinus1Ms), (try Clock.parse(endNextMidnight)) - 1)
        try dstStore.insertImportedEvent(EventInput(id: "ev-midday", ts: try Clock.parse("2026-11-01T12:00:00.000-05:00"), app: "Synth", bundleID: "dev.synth", windowTitle: "Midday", kind: "ax", text: "MIDDAY_EVENT", source: "pieces-import"))
        try dstStore.insertImportedEvent(EventInput(id: "ev-last-half", ts: try Clock.parse("2026-11-01T23:59:59.500-05:00"), app: "Synth", bundleID: "dev.synth", windowTitle: "LastHalf", kind: "ax", text: "LAST_HALF_SECOND", source: "pieces-import"))
        try dstStore.insertImportedEvent(EventInput(id: "ev-last-ms", ts: try Clock.parse("2026-11-01T23:59:59.999-05:00"), app: "Synth", bundleID: "dev.synth", windowTitle: "LastMs", kind: "ax", text: "LAST_MILLISECOND", source: "pieces-import"))
        try dstStore.insertImportedEvent(EventInput(id: "ev-next-day", ts: try Clock.parse(endNextMidnight), app: "Synth", bundleID: "dev.synth", windowTitle: "NextDay", kind: "ax", text: "NEXT_DAY_MIDNIGHT", source: "pieces-import"))

        func timelineIDs(start: String, end: String) throws -> Set<String> {
            let reply = try post(dstHandler, dstToken, [
                "jsonrpc": "2.0", "id": "tl-\(end)", "method": "tools/call",
                "params": ["name": "timeline", "arguments": ["start": start, "end": end]],
            ])
            XCTAssertEqual(reply.status, 200)
            let result = try XCTUnwrap(object(reply)["result"] as? [String: Any])
            let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first)?["text"] as? String)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let items = try XCTUnwrap(payload["items"] as? [[String: Any]])
            return Set(items.compactMap { $0["id"] as? String })
        }
        XCTAssertEqual(try timelineIDs(start: startLocalDay, end: endSecTruncated), Set(["ev-midday"]))
        XCTAssertEqual(try timelineIDs(start: startLocalDay, end: endMinus1Ms), Set(["ev-midday", "ev-last-half", "ev-last-ms"]))
        XCTAssertEqual(try timelineIDs(start: startLocalDay, end: endNextMidnight), Set(["ev-midday", "ev-last-half", "ev-last-ms", "ev-next-day"]))
    }
}
