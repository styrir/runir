import Foundation
import XCTest
@testable import MinniCore

final class FixRound2Tests: XCTestCase {
    private func consumer(_ registry: ConsumerRegistry, raw: Bool = true, local: Bool = false) throws -> Consumer {
        let (consumer, _) = try registry.add(
            client: local ? "hermes" : raw ? "codex" : "grok", provider: local ? "ollama" : raw ? "openai" : "xai",
            tiers: raw ? ["summaries", "raw"] : ["summaries"], local: local,
            termsNote: "Synthetic reviewed terms", reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000)
        )
        return consumer
    }
    private func ids(_ result: [String:Any]) throws -> [String] {
        try XCTUnwrap(result["items"] as? [[String:Any]]).compactMap { $0["id"] as? String }
    }

    func testCloudTimelineFiltersBeforeLimitAndCursorUsesReturnedRow() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00Z")
        try store.insertSummary(id:"a-excluded",start:t,end:t,name:"Excluded",text:"withheld",apps:["Editor"],eventIDs:[],flags:["contains-excluded-source"])
        try store.insertSummary(id:"b-local",start:t+1,end:t+1,name:"Local",text:"withheld",apps:["Editor"],eventIDs:[],flags:["local-only"])
        try store.insertImportedEvent(EventInput(id:"c-audio",ts:t+2,app:"Editor",bundleID:"audio",windowTitle:"Audio",kind:"audio",text:"withheld",source:"pieces-import"))
        try store.insertImportedEvent(EventInput(id:"d-flagged",ts:t+3,app:"Editor",bundleID:"flagged",windowTitle:"Flagged",kind:"ax",text:"withheld",source:"pieces-import",flags:["audio"]))
        try store.insertImportedEvent(EventInput(id:"e-safe",ts:t+4,app:"Editor",bundleID:"safe",windowTitle:"Safe",kind:"ax",text:"allowed first",source:"pieces-import"))
        try store.insertSummary(id:"f-safe",start:t+5,end:t+5,name:"Safe",text:"allowed second",apps:["Editor"],eventIDs:[])
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        let cloud = try consumer(registry), local = try consumer(registry,local:true)
        let args: [String:Any] = ["start":"2026-09-20T00:00:00Z","end":"2026-09-20T02:00:00Z","limit":1]
        let first = try handler.call("timeline",args:args,consumer:cloud)
        XCTAssertEqual(try ids(first),["e-safe"])
        XCTAssertEqual(first["localOnlyWithheld"] as? Int,4)
        let cursor = try XCTUnwrap(first["nextCursor"] as? String)
        XCTAssertEqual(String(data:try XCTUnwrap(Data(base64Encoded:cursor)),encoding:.utf8),"\(t+4)|e-safe")
        var nextArgs = args; nextArgs["cursor"] = cursor
        let second = try handler.call("timeline",args:nextArgs,consumer:cloud)
        XCTAssertEqual(try ids(second),["f-safe"])
        XCTAssertEqual(second["localOnlyWithheld"] as? Int,4)
        XCTAssertEqual(try ids(handler.call("timeline",args:args,consumer:local)),["a-excluded"])
    }

    func testCloudSearchFiltersBetterRankedWithheldHitsBeforeLimit() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00Z")
        for n in 0..<8 {
            try store.insertSummary(id:"hidden-summary-\(n)",start:t,end:t,name:"needle needle needle",text:"needle needle needle",apps:["Editor"],eventIDs:[],flags:[n.isMultiple(of:2) ? "audio" : "contains-excluded-source"])
            try store.insertImportedEvent(EventInput(id:"hidden-event-\(n)",ts:t,app:"Editor",bundleID:"hidden-\(n)",windowTitle:"Private \(n)",kind:"ax",text:"rawneedle rawneedle rawneedle",source:"pieces-import",flags:["local-only"]))
        }
        try store.insertSummary(id:"safe-summary",start:t,end:t,name:"Safe",text:"needle",apps:["Editor"],eventIDs:[])
        try store.insertImportedEvent(EventInput(id:"safe-event",ts:t,app:"Editor",bundleID:"safe",windowTitle:"Safe",kind:"ax",text:"rawneedle",source:"pieces-import"))
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig()), cloud = try consumer(registry)
        let range: [String:Any] = ["start":"2026-09-20T00:00:00Z","end":"2026-09-20T02:00:00Z","limit":1]
        var summaryArgs = range; summaryArgs["query"] = "needle"
        let summary = try handler.call("search",args:summaryArgs,consumer:cloud)
        XCTAssertEqual(try ids(summary),["safe-summary"])
        XCTAssertEqual(summary["localOnlyWithheld"] as? Int,0)
        var eventArgs = range; eventArgs["query"] = "rawneedle"
        let raw = try handler.call("search",args:eventArgs,consumer:cloud)
        XCTAssertEqual(try ids(raw),["safe-event"])
        XCTAssertEqual(raw["localOnlyWithheld"] as? Int,0)
        let tier1 = try consumer(registry,raw:false)
        XCTAssertEqual(try ids(handler.call("search",args:eventArgs,consumer:tier1)),[])
        XCTAssertEqual(try ids(handler.call("timeline",args:range,consumer:tier1)),["safe-summary"])
    }

    func testCloudEventAndConversationQueriesExcludeWithheldInSQL() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00Z")
        try store.insertImportedEvent(EventInput(id:"audio-kind",ts:t,app:"Editor",bundleID:"audio",windowTitle:"Audio",kind:"audio",text:"private",source:"pieces-import"))
        try store.insertImportedEvent(EventInput(id:"audio-flag",ts:t,app:"Editor",bundleID:"flag",windowTitle:"Flag",kind:"ax",text:"private",source:"pieces-import",flags:["audio"]))
        try store.insertImportedEvent(EventInput(id:"safe",ts:t,app:"Editor",bundleID:"safe",windowTitle:"Safe",kind:"ax",text:"public",source:"pieces-import"))
        try store.insertConversation(id:"chat",name:"Chat",type:"chat",created:t,updated:t,annotations:[])
        for n in 0..<4 { try store.insertMessage(id:"hidden-\(n)",conversationID:"chat",role:"user",created:t+Int64(n),text:"private",sentiment:nil,flags:["local-only"]) }
        try store.insertMessage(id:"visible",conversationID:"chat",role:"user",created:t+4,text:"public",sentiment:nil)
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig()), cloud = try consumer(registry)
        let events = try handler.call("get_events",args:["ids":["audio-kind","audio-flag","safe"]],consumer:cloud)
        XCTAssertEqual(try ids(events),["safe"])
        XCTAssertEqual(events["localOnlyWithheld"] as? Int,2)
        let chat = try handler.call("get_conversation",args:["id":"chat","limit":1],consumer:cloud)
        XCTAssertEqual(try ids(chat),["visible"])
        XCTAssertEqual(chat["localOnlyWithheld"] as? Int,4)
    }

    func testNullAppImportedAudioSurvivesAndNonAudioStillFailsClosed() throws {
        let dir = try temporary(self), source = dir.appendingPathComponent("export",isDirectory:true)
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        let time = "2026-09-20T01:00:00Z"
        let audio: [String:Any] = ["id":"audio","created":time,"kind":"native_audio","app":NSNull(),"bundle_id":NSNull(),"audio":"synthetic\nAPI_KEY=secretvalue"]
        var secondAudio = audio; secondAudio["id"] = "audio-again"
        let nonAudio: [String:Any] = ["id":"missing-app","created":time,"kind":"native_ocr","app":NSNull(),"bundle_id":NSNull(),"text":"must drop"]
        let lines = try [audio,secondAudio,nonAudio].map { String(decoding:try JSONSerialization.data(withJSONObject:$0),as:UTF8.self) }.joined(separator:"\n")
        try lines.write(to:source.appendingPathComponent("workstream_events.jsonl"),atomically:true,encoding:.utf8)
        try Data().write(to:source.appendingPathComponent("workstream_summaries.jsonl"))
        try Data("[]".utf8).write(to:source.appendingPathComponent("conversations.json"))
        let store = try EventStore(directory:dir)
        let report = try PiecesImporter.run(directory:source,store:store,config:MinniConfig())
        XCTAssertEqual(report.events,2)
        XCTAssertEqual(report.dropped["app"],1)
        XCTAssertEqual(report.masked,2)
        let item = try XCTUnwrap(store.event(id:"audio"))
        XCTAssertEqual(item.app,"Audio (Pieces)")
        XCTAssertEqual(item.bundleId,"")
        XCTAssertEqual(item.window,"")
        XCTAssertEqual(item.kind,"audio")
        XCTAssertTrue(item.flags.contains("audio"))
        XCTAssertTrue(item.flags.contains("local-only"))
        XCTAssertEqual(item.text,"synthetic\n[masked:secret-value]")
        XCTAssertNotNil(try store.event(id:"audio-again"))
        XCTAssertNil(try store.event(id:"missing-app"))
        let again = try PiecesImporter.run(directory:source,store:store,config:MinniConfig())
        XCTAssertEqual(again.events,0)
        XCTAssertEqual(try store.count("events"),2)
    }

    func testOversizedConversationsFileFailsBeforeWholeFileLoad() throws {
        let dir = try temporary(self), source = dir.appendingPathComponent("export",isDirectory:true)
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        try Data().write(to:source.appendingPathComponent("workstream_events.jsonl"))
        try Data().write(to:source.appendingPathComponent("workstream_summaries.jsonl"))
        let path = source.appendingPathComponent("conversations.json")
        try Data().write(to:path)
        let handle = try FileHandle(forWritingTo:path)
        try handle.seek(toOffset:UInt64(PiecesImporter.conversationsMaxBytes))
        try handle.write(contentsOf:Data([0x20]))
        try handle.close()
        let store = try EventStore(directory:dir)
        XCTAssertThrowsError(try PiecesImporter.run(directory:source,store:store,config:MinniConfig())) { error in
            XCTAssertTrue(String(describing:error).contains("conversations.json exceeds 64 MB import limit"))
        }
    }
}
