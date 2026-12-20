import Foundation
import CSQLite
import XCTest
@testable import MinniCore

final class FixRound1Tests: XCTestCase {
    private func export(_ test: XCTestCase, events: [[String:Any]], summaries: [[String:Any]] = [], conversations: [[String:Any]] = []) throws -> (URL,URL) {
        let dir = try temporary(test), source = dir.appendingPathComponent("export",isDirectory:true)
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        func writeLines(_ rows: [[String:Any]], _ name: String) throws {
            let lines = try rows.map { String(decoding:try JSONSerialization.data(withJSONObject:$0),as:UTF8.self) }.joined(separator:"\n")
            try lines.write(to:source.appendingPathComponent(name),atomically:true,encoding:.utf8)
        }
        try writeLines(events,"workstream_events.jsonl")
        try writeLines(summaries,"workstream_summaries.jsonl")
        try JSONSerialization.data(withJSONObject:conversations).write(to:source.appendingPathComponent("conversations.json"))
        return (dir,source)
    }
    private func input(_ id: String, time: String = "2026-09-20T01:00:00Z", kind: String = "native_ocr", text: String = "synthetic") -> [String:Any] {
        ["id":id,"created":time,"kind":kind,"app":"Editor","bundle_id":"dev.synthetic","window_title":"Window \(id)","urls":[],"text":text]
    }
    private func consumer(_ registry: ConsumerRegistry, raw: Bool, local: Bool = false) throws -> Consumer {
        let (consumer,_) = try registry.add(client:local ? "hermes" : raw ? "codex" : "grok",provider:local ? "ollama" : raw ? "openai" : "xai",tiers:raw ? ["summaries","raw"] : ["summaries"],local:local,termsNote:"Synthetic reviewed terms",reviewBy:Clock.iso(Clock.milliseconds()+86_400_000))
        return consumer
    }
    func testImportBadTimesFallbackISOFormsAndPerKindReport() throws {
        let (dir,source) = try export(self,events:[
            input("z",time:"2026-09-20T01:00:00Z"),
            input("fraction",time:"2026-09-20T01:00:00.123+01:00"),
            input("offset",time:"2026-09-20T01:00:00+01:00"),
            input("bad",time:""),
            input("after",time:"2026-09-20T01:02:00Z")
        ],summaries:[
            ["id":"sbad","created":"","updated":"","summary_text":"drop"],
            ["id":"sgood","created":"2026-09-20T01:00:00Z","summary_text":"keep"]
        ],conversations:[
            ["id":"c1","name":"chat","created":"2026-09-20T01:00:00Z","updated":"","messages":[
                ["id":"m1","created":"","text":"fallback"],
                ["id":"m2","created":"2026-09-20T01:00:01.500Z","text":"fraction"],
                ["id":"m3","created":"not-a-time","text":"also fallback"]]],
            ["id":"c2","created":"","updated":"","messages":[["id":"m4","text":"drop"]]]])
        let store = try EventStore(directory:dir)
        let report = try PiecesImporter.run(directory:source,store:store,config:MinniConfig())
        XCTAssertEqual(report.events,4); XCTAssertEqual(report.messages,3)
        XCTAssertEqual(report.importedEventKinds["ocr"],4)
        XCTAssertEqual(report.droppedEventKinds["native_ocr"]?["bad-time"],1)
        XCTAssertEqual(report.droppedByKind["events"]?["bad-time"],1)
        XCTAssertEqual(report.droppedByKind["summaries"]?["bad-time"],1)
        XCTAssertEqual(report.droppedByKind["conversations"]?["bad-time"],1)
        XCTAssertEqual(report.droppedByKind["messages"]?["bad-time"],1)
        XCTAssertEqual(try Clock.parse(try XCTUnwrap(store.item(id:"m1")?.ts)),try Clock.parse("2026-09-20T01:00:00Z"))
        XCTAssertNotNil(try store.item(id:"after"))
        XCTAssertTrue(report.description.contains("droppedByKind"))
        XCTAssertTrue(report.description.contains("messages=3"))
    }
    func testMalformedArraysAndAudioField() throws {
        var malformed = input("malformed"); malformed["urls"] = "https://example.org"
        var audio = input("audio",kind:"native_audio",text:""); audio["readable"] = ""; audio["audio"] = "audio transcript only"
        let (dir,source) = try export(self,events:[malformed,audio],summaries:[
            ["id":"contaminated","created":"2026-09-20T01:00:00Z","event_ids":["malformed"],"summary_text":"recap"],
            ["id":"malformed-ids","created":"2026-09-20T01:00:00Z","event_ids":"wrong","summary_text":"recap"]])
        let store = try EventStore(directory:dir)
        let report = try PiecesImporter.run(directory:source,store:store,config:MinniConfig())
        XCTAssertEqual(report.droppedByKind["events"]?["malformed"],1)
        XCTAssertEqual(try store.event(id:"audio")?.text,"audio transcript only")
        XCTAssertEqual(try store.event(id:"audio")?.kind,"audio")
        for id in ["contaminated","malformed-ids"] {
            XCTAssertEqual(try store.item(id:id)?.flags.contains("contains-excluded-source"),true)
            XCTAssertEqual(try store.item(id:id)?.flags.contains("local-only"),true)
        }
    }
    func testChunkedReaderBoundedBatches() throws {
        let dir = try temporary(self), file = dir.appendingPathComponent("generated.jsonl")
        let handle = try FileHandle(forWritingTo: { try Data().write(to:file); return file }())
        for n in 0..<12_000 { try handle.write(contentsOf:Data("{\"id\":\"\(n)\",\"text\":\"\(String(repeating:"x",count:400))\"}\n".utf8)) }
        try handle.close()
        let store = try EventStore(directory:dir)
        var rows = 0, largestRows = 0, largestBytes = 0, batches = 0
        try PiecesImporter.lines(at:file,store:store,onBatch:{ count, bytes in
            batches += 1; largestRows = max(largestRows,count); largestBytes = max(largestBytes,bytes)
        }) { _ in rows += 1 }
        XCTAssertEqual(rows,12_000)
        XCTAssertGreaterThan(batches,1)
        XCTAssertLessThanOrEqual(largestRows,1_000)
        XCTAssertLessThanOrEqual(largestBytes,4*1024*1024+1_000)
    }
    func testOversizedJSONLRecordSkippedAndFollowingRecordRead() throws {
        let dir = try temporary(self), file = dir.appendingPathComponent("oversized.jsonl")
        let handle = try FileHandle(forWritingTo: { try Data().write(to:file); return file }())
        try handle.write(contentsOf:Data(repeating:120,count:17*1024*1024))
        try handle.write(contentsOf:Data("\n{\"id\":\"good\"}\n".utf8))
        try handle.close()
        let store = try EventStore(directory:dir)
        var bad = 0, good = 0
        try PiecesImporter.lines(at:file,store:store,onMalformedLine:{ bad += 1 }) { _ in good += 1 }
        XCTAssertEqual(bad,1); XCTAssertEqual(good,1)
    }
    func testAreasMissingPathsAndBankAppNames() throws {
        let dir = try temporary(self), areas = dir.appendingPathComponent("unmounted/Areas"), outside = dir.appendingPathComponent("Outside")
        try FileManager.default.createDirectory(at:outside,withIntermediateDirectories:true)
        var config = MinniConfig(); config.areasRoot = areas.path
        let gate = CaptureGate(config:config), editor = AppIdentity(bundleID:"editor",name:"Editor")
        XCTAssertEqual(reason(gate.authorize(app:editor,window:WindowMetadata(title:"Note",documentPath:areas.appendingPathComponent("new.md").path))),.areas)
        XCTAssertNil(reason(gate.authorize(app:editor,window:WindowMetadata(title:"Note",documentPath:outside.appendingPathComponent("new.md").path))))
        let inside = outside.appendingPathComponent("inside")
        try FileManager.default.createSymbolicLink(at:inside,withDestinationURL:areas)
        XCTAssertEqual(reason(gate.authorize(app:editor,window:WindowMetadata(title:"Note",documentPath:inside.appendingPathComponent("new.md").path))),.areas)
        config.areasRoot = nil
        XCTAssertEqual(config.statsWarnings,["areasRoot not configured; AXDocument paths cannot be checked against Personal Areas"])
        XCTAssertEqual(reason(CaptureGate(config:config).authorize(app:AppIdentity(bundleID:"md.obsidian",name:"Obsidian"),window:WindowMetadata(title:"Note",documentPath:outside.path))),.personalAreasApp)
        for name in ["Chase","HSBC","Barclays","ING","Nordea","Swedbank","PayPal","Wise","Revolut"] {
            XCTAssertEqual(reason(CaptureGate(config:MinniConfig()).authorize(app:AppIdentity(bundleID:"unknown",name:name),window:WindowMetadata(title:"Normal"))),.app,name)
        }
    }
    func testTypedSearchCollisionAndSQLFilters() throws {
        let store = try EventStore(directory:temporary(self)), t = try Clock.parse("2026-09-20T01:00:00Z")
        try store.insertImportedEvent(event("collision",ts:t,text:"private collision marker",source:"pieces-import"))
        try store.insertSummary(id:"collision",start:t,end:t,name:"Public",text:"public collision marker",apps:["Editor"],eventIDs:[])
        XCTAssertEqual(try store.search("collision",includeRaw:false).first?.type,"summary")
        XCTAssertEqual(try store.search("collision",includeRaw:false).first?.text,"public collision marker")
        XCTAssertThrowsError(try store.item(id:"collision"))
        for index in 0..<600 {
            try store.insertSummary(id:"old-\(index)",start:t-86_400_000,end:t-86_400_000,name:"strong strong strong",text:"needle strong",apps:["Other"],eventIDs:[])
        }
        try store.insertSummary(id:"wanted",start:t,end:t,name:"Wanted",text:"needle",apps:["Editor"],eventIDs:[])
        XCTAssertEqual(try store.search("needle",start:t,end:t,includeRaw:false,apps:["Editor"],limit:1).map(\.id),["wanted"])
        XCTAssertEqual(try store.search("needle",start:t,end:t,includeRaw:false,apps:["Other"]).count,0)
        for index in 0..<600 {
            try store.insertImportedEvent(EventInput(id:"raw-old-\(index)",ts:t-86_400_000,app:"Other",bundleID:"dev.other",windowTitle:"Window \(index)",kind:"ax",text:"rawneedle strong strong",source:"pieces-import"))
        }
        try store.insertImportedEvent(EventInput(id:"raw-wanted",ts:t,app:"Editor",bundleID:"dev.editor",windowTitle:"Wanted",kind:"ax",text:"rawneedle",source:"pieces-import"))
        XCTAssertEqual(try store.search("rawneedle",start:t,end:t,includeRaw:true,apps:["Editor"],limit:1).map(\.id),["raw-wanted"])
    }
    func testServeWithholdingAllRowsAndMaskingAllFields() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00Z")
        for index in 0..<3 { try store.insertSummary(id:"s\(index)",start:t,end:t,name:"peer\(index)@other.net",text:"shared needle",apps:["Editor"],eventIDs:[],flags:["contains-excluded-source"]) }
        try store.insertSummary(id:"safe",start:t,end:t,name:"safe",text:"shared needle",apps:["Editor"],eventIDs:[])
        try store.insertImportedEvent(EventInput(id:"audio",ts:t,app:"peer@other.net",bundleID:"dev.synthetic",windowTitle:"Call +1 202 555 0143",url:"https://peer@other.net/path",kind:"audio",text:"private audio",source:"pieces-import"))
        try store.insertImportedEvent(EventInput(id:"raw",ts:t,app:"peer@other.net",bundleID:"dev.synthetic",windowTitle:"Call +1 202 555 0143",url:"https://peer@other.net/path",kind:"ax",text:"ordinary peer@other.net",source:"pieces-import"))
        let cloud = try consumer(registry,raw:true), local = try consumer(registry,raw:true,local:true)
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        let start = "2026-09-20T00:00:00Z", end = "2026-09-20T02:00:00Z"
        let timeline = try handler.call("timeline",args:["start":start,"end":end,"limit":1],consumer:cloud)
        XCTAssertEqual(timeline["localOnlyWithheld"] as? Int,4)
        let search = try handler.call("search",args:["query":"shared","start":start,"end":end,"limit":1],consumer:cloud)
        XCTAssertEqual((search["items"] as? [[String:Any]])?.map { $0["id"] as? String },["safe"])
        XCTAssertEqual(search["localOnlyWithheld"] as? Int,0)
        let cloudAudio = try handler.call("get_events",args:["ids":["audio"]],consumer:cloud)
        XCTAssertEqual(cloudAudio["localOnlyWithheld"] as? Int,1)
        XCTAssertEqual((cloudAudio["items"] as? [[String:Any]])?.count,0)
        let localAudio = try handler.call("get_events",args:["ids":["audio"]],consumer:local)
        XCTAssertEqual((localAudio["items"] as? [[String:Any]])?.first?["text"] as? String,"private audio")
        let raw = try handler.call("get_events",args:["ids":["raw"]],consumer:cloud)
        let item = try XCTUnwrap((raw["items"] as? [[String:Any]])?.first)
        XCTAssertEqual(item["kind"] as? String,"ax")
        XCTAssertEqual(item["app"] as? String,"[masked:email]")
        XCTAssertEqual(item["window"] as? String,"Call [masked:phone]")
        XCTAssertEqual(item["url"] as? String,"https://[masked:email]/path")
        XCTAssertEqual(item["text"] as? String,"ordinary [masked:email]")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("minni.sqlite").path,&db),SQLITE_OK)
        let secret = "sk-proj-abcdefghijklmnop"
        let sql = "UPDATE events SET app='\(secret)',window_title='\(secret)',url='https://example.org/\(secret)',text='\(secret)' WHERE id='raw'"
        XCTAssertEqual(sqlite3_exec(db,sql,nil,nil,nil),SQLITE_OK)
        sqlite3_close(db)
        let remasked = try handler.call("get_events",args:["ids":["raw"]],consumer:cloud)
        let reitem = try XCTUnwrap((remasked["items"] as? [[String:Any]])?.first)
        for field in ["app","window","url","text"] {
            XCTAssertFalse((reitem[field] as? String ?? "").contains(secret),field)
            XCTAssertTrue((reitem[field] as? String ?? "").contains("[masked:openai-key]"),field)
        }
    }
    func testCapturePermitCannotStoreOtherTextAndPausedState() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir)
        let gate = CaptureGate(config:MinniConfig())
        let app = AppIdentity(bundleID:"dev.synthetic",name:"Editor"), window = WindowMetadata(title:"Window")
        XCTAssertNil(try gate.capture(app:app,window:window,state:CaptureState(paused:true),read:{ _ in XCTFail("read called"); return "text" }))
        let content = try XCTUnwrap(gate.capture(app:app,window:window,read:{ _ in "approved text" }))
        let bad = event("bad",ts:1,text:"other window text")
        XCTAssertThrowsError(try store.insertCapturedEvent(bad,content:content))
        XCTAssertEqual(try store.count("events"),0)
        var config = MinniConfig(); config.excludedApps.append("Editor")
        try JSONEncoder().encode(config).write(to:dir.appendingPathComponent("config.json"))
        XCTAssertThrowsError(try store.insertCapturedEvent(event("good",ts:1,text:"approved text"),content:content))
    }
    func testForgetLastOverflow() throws {
        let store = try EventStore(directory:temporary(self))
        XCTAssertThrowsError(try store.forgetLast(minutes:Int.max))
        XCTAssertThrowsError(try store.forgetLast(minutes:-1))
    }
    func testListenerAndStoreCloseCleanly() throws {
        let dir = try temporary(self)
        var store: EventStore? = try EventStore(directory:dir)
        let registry = try ConsumerRegistry(directory:dir)
        let handler = MCPHandler(store:try XCTUnwrap(store),registry:registry,config:MinniConfig())
        let server = MCPHTTPServer(handler:handler)
        try server.start(port:0)
        let stopped = expectation(description:"listener stopped on queue")
        DispatchQueue.global().async { server.stop(); stopped.fulfill() }
        wait(for:[stopped],timeout:60)
        store = nil
        XCTAssertEqual(try EventStore(directory:dir).count("events"),0)
    }
    func testMCPToolSchemaPeerTierAndAccessLogContent() throws {
        let dir = try temporary(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00Z")
        try store.insertImportedEvent(event("event",ts:t,text:"needle secret event",source:"pieces-import"))
        try store.insertSummary(id:"summary",start:t,end:t,name:"Public",text:"needle summary",apps:["Editor"],eventIDs:[])
        let tier1 = try consumer(registry,raw:false), raw = try consumer(registry,raw:true)
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        let results = try handler.call("search",args:["query":"needle","start":"2026-09-20T00:00:00Z","end":"2026-09-20T02:00:00Z"],consumer:tier1)
        let items = try XCTUnwrap(results["items"] as? [[String:Any]])
        XCTAssertEqual(items.count,1); XCTAssertEqual(items.first?["type"] as? String,"summary")
        XCTAssertFalse(String(describing:results).contains("secret event"))
        XCTAssertFalse(String(describing:results).contains("event\""))
        let outside = try handler.call("search",args:["query":"needle","start":"2026-09-21T00:00:00Z","end":"2026-09-21T02:00:00Z"],consumer:raw)
        XCTAssertEqual((outside["items"] as? [[String:Any]])?.count,0)
        try store.insertImportedEvent(EventInput(id:"long",ts:t,app:"Editor",bundleID:"dev.long",windowTitle:"Long",kind:"ax",text:String(repeating:"z",count:300)+" needle "+String(repeating:"q",count:500),source:"pieces-import"))
        let snippet = try handler.call("search",args:["query":"needle"],consumer:raw)
        for item in try XCTUnwrap(snippet["items"] as? [[String:Any]]) {
            XCTAssertNil(item["text"])
            XCTAssertLessThanOrEqual((item["snippet"] as? String)?.count ?? 999,2_000)
        }
        let (_,token) = try registry.add(client:"codex",provider:"openai",tiers:["summaries","raw"],local:false,termsNote:"Synthetic reviewed terms",reviewBy:Clock.iso(Clock.milliseconds()+86_400_000))
        func request(_ method: String, peer: String) throws -> HTTPReply {
            handler.handle(path:"/mcp",method:"POST",headers:["content-type":"application/json","authorization":"Bearer \(token)"],body:try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":1,"method":method]),peer:peer)
        }
        XCTAssertEqual(try request("tools/list",peer:"192.0.2.1").status,403)
        let listed = try JSONSerialization.jsonObject(with:request("tools/list",peer:"127.0.0.1").body) as? [String:Any]
        let tools = (listed?["result"] as? [String:Any])?["tools"] as? [[String:Any]] ?? []
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }),Set(["timeline","search","get_events","get_conversation"]))
        for tool in tools {
            let description = tool["description"] as? String ?? ""
            XCTAssertTrue(description.contains("local timezone")); XCTAssertTrue(description.contains("Widen the range"))
            let schema = tool["inputSchema"] as? [String:Any] ?? [:]
            let required = schema["required"] as? [String] ?? []
            // timeline takes either day, or start and end, so neither is listed as required; the handler refuses a call
            // with no complete form (NamedDayRecallTests.testAmbiguousOrInvalidNamedDayRequestsAreRejected).
            let expected = ["timeline":[],"search":["query"],"get_events":["ids"],"get_conversation":["id"]]
            XCTAssertEqual(Set(required),Set(expected[tool["name"] as? String ?? ""] ?? []))
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("minni.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db,"SELECT sql FROM sqlite_master WHERE name='access_log'",-1,&stmt,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt),SQLITE_ROW)
        let schema = String(cString:sqlite3_column_text(stmt,0))
        sqlite3_finalize(stmt)
        XCTAssertFalse(schema.contains("query")); XCTAssertFalse(schema.contains("content"))
        XCTAssertEqual(sqlite3_prepare_v2(db,"SELECT consumer_id,tool,start_ms,end_ms,result_count,withheld_count FROM access_log ORDER BY id LIMIT 1",-1,&stmt,nil),SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt),SQLITE_ROW)
        var row = ""
        for column in 0..<sqlite3_column_count(stmt) {
            if let value = sqlite3_column_text(stmt,column) { row += String(cString:value) }
        }
        sqlite3_finalize(stmt)
        XCTAssertFalse(row.contains("needle")); XCTAssertFalse(row.contains("secret event"))
        XCTAssertEqual(try store.accessRecords().first?.tool,"search")
    }
}
