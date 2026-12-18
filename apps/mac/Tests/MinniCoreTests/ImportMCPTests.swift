import Foundation
import XCTest
@testable import MinniCore

final class ImportMCPTests: XCTestCase {
    /// Some imported events have an app name and no bundle ID.
    func testAnImportWithoutABundleIDIsRefusedWhenItsNameWasDenied() throws {
        let dir = try temporary(self), export = try temporary(self), store = try EventStore(directory: dir)
        func line(_ id: String, _ app: String, _ bundle: String?) -> String {
            #"{"id":"\#(id)","kind":"native_ocr","created":"2026-01-01T00:00:00Z","app":"\#(app)","text":"words \#(id)""# + (bundle.map { #","bundle_id":"\#($0)""# } ?? "") + "}"
        }
        try Data([line("a", "secret notes", nil), line("b", "Sketchpad", nil), line("c", "Secret Notes", "dev.namesake"), line("d", "Other", "dev.secret")].joined(separator: "\n").utf8)
            .write(to: export.appendingPathComponent("workstream_events.jsonl"))
        try Data().write(to: export.appendingPathComponent("workstream_summaries.jsonl"))
        let config = MinniConfig(appDecisions: ["dev.secret": AppDecision(decision: .deny, name: "Secret Notes", decidedAt: 1, source: .prompt),
                                                "dev.sketch": AppDecision(decision: .allow, name: "Sketchpad", decidedAt: 1, source: .prompt)])
        let report = try PiecesImporter.run(directory: export, store: store, config: config)
        XCTAssertEqual(try store.eventIDs(), ["b", "c"], "a bundle ID, where there is one, decides alone")
        XCTAssertEqual(report.dropped, ["consentDenied": 2])
    }

    func testImportSecondaryURLAndAnnotationFallback() throws {
        let dir = try temporaryBeforeConsent(self), export = dir.appendingPathComponent("export",isDirectory:true)
        try FileManager.default.createDirectory(at:export,withIntermediateDirectories:true)
        let event: [String:Any] = ["id":"e1","created":"2026-09-20T00:00:00+01:00","kind":"native_browser","app":"Browser","bundle_id":"dev.browser","window_title":"Normal","urls":["https://example.org","https://login.paypal.com"],"text":"synthetic"]
        let summary: [String:Any] = ["id":"s1","name":"Synthetic","created":"2026-09-20T00:00:00+01:00","updated":"2026-09-20T00:01:00+01:00","event_ids":["e1"],"summary_text":"","annotations":[["id":"a1","type":"SUMMARY","created":"2026-09-20T00:01:00+01:00","text":"fallback recap","missing":false]]]
        try JSONSerialization.data(withJSONObject:event).write(to:export.appendingPathComponent("workstream_events.jsonl"))
        try JSONSerialization.data(withJSONObject:summary).write(to:export.appendingPathComponent("workstream_summaries.jsonl"))
        let store = try EventStore(directory:dir), report = try PiecesImporter.run(directory:export,store:store,config:MinniConfig())
        XCTAssertEqual(report.dropped["domain"],1)
        XCTAssertEqual(try store.count("events"),0)
        XCTAssertEqual(try store.item(id:"s1")?.text,"fallback recap")
        XCTAssertEqual(try store.item(id:"s1")?.flags.contains("local-only"),true)
    }
    func testImportStreamingIdempotencyFlagsAndConversationSearch() throws {
        let dir = try temporaryBeforeConsent(self), export = dir.appendingPathComponent("export",isDirectory:true)
        try FileManager.default.createDirectory(at:export,withIntermediateDirectories:true)
        func json(_ object: [String:Any]) throws -> String { String(decoding:try JSONSerialization.data(withJSONObject:object),as:UTF8.self) }
        var lines: [String] = []
        for index in 0..<2500 {
            let kind = index == 1 ? "native_audio" : "native_ocr"
            let app = index == 2 ? "1Password" : index == 3 ? "Obsidian" : "Editor"
            let body = index == 4 ? "synthetic\nAPI_KEY=secretvalue" : "synthetic unique\(index)"
            lines.append(try json(["id":"e\(index)","created":"2026-09-20T00:00:00+01:00","updated":"2026-09-20T00:00:00+01:00","kind":kind,"app":app,"bundle_id":index == 3 ? "md.obsidian" : "dev.\(app)","window_title":"Window\(index)","urls":[],"text":body]))
        }
        try lines.joined(separator:"\n").write(to:export.appendingPathComponent("workstream_events.jsonl"),atomically:true,encoding:.utf8)
        let summary = try json(["id":"s1","name":"Synthetic session","created":"2026-09-20T00:00:00+01:00","updated":"2026-09-20T00:20:00+01:00","event_ids":["e0","e1","e2"],"summary_text":"Synthetic summary","sources":["Editor"]])
        try summary.write(to:export.appendingPathComponent("workstream_summaries.jsonl"),atomically:true,encoding:.utf8)
        let conversation: [[String:Any]] = [["id":"c1","name":"Synthetic chat","type":"chat","created":"2026-09-20T00:00:00+01:00","updated":"2026-09-20T00:20:00+01:00","annotation_texts":[],"messages":[["id":"m1","role":"user","created":"2026-09-20T00:01:00+01:00","text":"synthetic chatter","sentiment":"neutral"]]]]
        try JSONSerialization.data(withJSONObject:conversation).write(to:export.appendingPathComponent("conversations.json"))
        let store = try EventStore(directory:dir)
        let first = try PiecesImporter.run(directory:export,store:store,config:MinniConfig())
        XCTAssertEqual(first.events,2498); XCTAssertEqual(first.dropped["app"],1); XCTAssertEqual(first.dropped["personalAreasApp"],1)
        XCTAssertEqual(first.masked,1); XCTAssertEqual(first.summaries,1); XCTAssertEqual(first.messages,1)
        XCTAssertEqual(try store.item(id:"e1")?.flags.contains("local-only"),true)
        XCTAssertEqual(try store.item(id:"s1")?.flags.contains("contains-excluded-source"),true)
        XCTAssertEqual(try store.item(id:"s1")?.flags.contains("audio"),true)
        XCTAssertEqual(try store.search("chatter",includeRaw:true).first?.conversationId,"c1")
        let second = try PiecesImporter.run(directory:export,store:store,config:MinniConfig())
        XCTAssertEqual(second.events,0); XCTAssertEqual(second.summaries,0); XCTAssertEqual(try store.count("events"),2498)
        try store.clearAll(allSources:true)
        XCTAssertTrue(try store.search("chatter",includeRaw:true).isEmpty)
        XCTAssertTrue(try store.search("summary",includeRaw:false).isEmpty)
    }
    func testMCPAuthTiersTimeAndAccessLog() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00+01:00")
        try store.insertCapturedEvent(event("ordinary",ts:t,text:"synthetic port 39410 email person@other.net"),content:captured(event("ordinary",ts:t,text:"synthetic port 39410 email person@other.net")))
        try store.insertImportedEvent(event("audio",ts:t+1000,text:"synthetic audio detail",source:"pieces-import",flags:["audio","local-only"]))
        try store.insertSummary(id:"summary",start:t,end:t+60_000,name:"Session",text:"synthetic recap",apps:["Editor"],eventIDs:["ordinary"])
        let review = Clock.iso(Clock.milliseconds()+86_400_000)
        let (_,cloudToken) = try registry.add(client:"codex",provider:"openai",tiers:["summaries","raw"],local:false,termsNote:"Reviewed synthetic terms",reviewBy:review)
        let (_,tier1Token) = try registry.add(client:"grok",provider:"xai",tiers:["summaries"],local:false,termsNote:"Reviewed synthetic terms",reviewBy:review)
        let (localConsumer,_) = try registry.add(client:"hermes",provider:"ollama",tiers:["summaries","raw"],local:true,termsNote:"On-device synthetic registration",reviewBy:review)
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        func call(_ token: String?, origin: String? = nil, name: String = "timeline", args: [String:Any]) throws -> (Int,String) {
            let request: [String:Any] = ["jsonrpc":"2.0","id":1,"method":"tools/call","params":["name":name,"arguments":args]]
            var headers = ["content-type":"application/json"]
            if let token { headers["authorization"] = "Bearer \(token)" }
            if let origin { headers["origin"] = origin }
            let reply = handler.handle(path:"/mcp",method:"POST",headers:headers,body:try JSONSerialization.data(withJSONObject:request),peer:"127.0.0.1")
            return (reply.status,String(decoding:reply.body,as:UTF8.self))
        }
        let range = ["start":"2026-09-20T00:00:00+01:00","end":"2026-09-20T02:00:00+01:00"]
        XCTAssertEqual(try call(nil,args:range).0,401)
        XCTAssertEqual(try call(cloudToken,origin:"https://evil.example",args:range).0,403)
        XCTAssertEqual(try store.count("access_log"),0)
        let tier1 = try call(tier1Token,args:range)
        XCTAssertEqual(tier1.0,200); XCTAssertTrue(tier1.1.contains("synthetic recap")); XCTAssertFalse(tier1.1.contains("person@other.net")); XCTAssertFalse(tier1.1.contains("ordinary"))
        let cloud = try call(cloudToken,args:range)
        XCTAssertTrue(cloud.1.contains("localOnlyWithheld")); XCTAssertTrue(cloud.1.contains("[masked:email]")); XCTAssertFalse(cloud.1.contains("synthetic audio detail"))
        XCTAssertEqual(try handler.call("get_events",args:["ids":["audio"]],consumer:localConsumer)["localOnlyWithheld"] as? Int,0)
        let outside = try call(cloudToken,args:["start":"2026-09-21T00:00:00+01:00","end":"2026-09-21T01:00:00+01:00"])
        XCTAssertFalse(outside.1.contains("ordinary")); XCTAssertFalse(outside.1.contains("synthetic recap"))
        let rawDenied = try call(tier1Token,name:"get_events",args:["ids":["ordinary"]])
        XCTAssertFalse(rawDenied.1.contains("person@other.net"))
        let listed = handler.handle(path:"/mcp",method:"POST",headers:["content-type":"application/json","authorization":"Bearer \(cloudToken)"],body:try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":2,"method":"tools/list"]),peer:"127.0.0.1")
        XCTAssertTrue(String(decoding:listed.body,as:UTF8.self).contains("inputSchema"))
        let records = try store.accessRecords()
        XCTAssertEqual(records.count,5)
        XCTAssertEqual(records.map(\.tool),["timeline","timeline","get_events","timeline","get_events"])
        XCTAssertEqual(records[1].withheldCount,1)
        try store.purge(now:Clock.milliseconds()+91*86_400_000)
        XCTAssertEqual(try store.count("access_log"),0)
    }
}
