import Foundation
import XCTest
@testable import MinniCore

private struct FakeOCR: OCRRecognizer {
    let expected: Data
    func recognize(_ image: Data) throws -> String? {
        XCTAssertEqual(image,expected)
        return "synthetic recognized"
    }
}

final class Phase2SliceBTests: XCTestCase {
    func testScheduleCoalescingIdleAndStops() {
        var schedule = CaptureSchedule()
        XCTAssertTrue(schedule.trigger(at: 10))
        XCTAssertFalse(schedule.trigger(at: 10.5))
        XCTAssertTrue(schedule.trigger(at: 10.75))
        XCTAssertEqual(schedule.pollInterval(idleSeconds: 119), 4)
        XCTAssertEqual(schedule.pollInterval(idleSeconds: 120), 30)
        let now = Date()
        schedule.pausedUntil = now.addingTimeInterval(100)
        XCTAssertTrue(schedule.stopped(at: now))
        schedule.pausedUntil = now.addingTimeInterval(-1)
        XCTAssertFalse(schedule.stopped(at: now))
        schedule.locked = true; XCTAssertTrue(schedule.stopped(at: now)); schedule.locked = false
        schedule.screensaver = true; XCTAssertTrue(schedule.stopped(at: now)); schedule.screensaver = false
        schedule.asleep = true; XCTAssertTrue(schedule.stopped(at: now))
    }
    func testOCRLimiterAndInMemoryRecognizer() throws {
        var limiter = OCRLimiter(); let now = Date()
        XCTAssertTrue(limiter.allows(windowKey:"1",title:"One",now:now))
        limiter.recordRecognition(windowKey:"1",title:"One",now:now)
        XCTAssertFalse(limiter.allows(windowKey:"1",title:"One",now:now.addingTimeInterval(19)))
        XCTAssertTrue(limiter.allows(windowKey:"1",title:"One",now:now.addingTimeInterval(20)))
        XCTAssertTrue(limiter.allows(windowKey:"1",title:"Two",now:now.addingTimeInterval(1)))
        limiter.recordRecognition(windowKey:"1",title:"Two",now:now.addingTimeInterval(1))
        XCTAssertFalse(limiter.allows(windowKey:"1",title:"Two",now:now.addingTimeInterval(20)))
        XCTAssertTrue(limiter.allows(windowKey:"1",title:"Two",now:now.addingTimeInterval(21)))
        let pixels = Data([1,2,3])
        let result = try InMemoryOCRPipeline.run(capture: { pixels }, recognizer: FakeOCR(expected: pixels))
        XCTAssertEqual(result,"synthetic recognized")
    }
    func testClipboardAndMenuStatesAndPerfLine() throws {
        XCTAssertTrue(ClipboardPolicy.eligible(types:["public.utf8-plain-text"]))
        XCTAssertFalse(ClipboardPolicy.eligible(types:["org.nspasteboard.ConcealedType","public.utf8-plain-text"]))
        let first = ClipboardPolicy.Snapshot(pid: 12, windowKey: 3, urls: ["https://example.org"])
        let other = ClipboardPolicy.Snapshot(pid: 13, windowKey: 3, urls: ["https://example.org"])
        XCTAssertTrue(ClipboardPolicy.canAttribute(previous: first, current: first, previousAllowed: true, currentAllowed: true, webCapable: true))
        XCTAssertFalse(ClipboardPolicy.canAttribute(previous: first, current: other, previousAllowed: true, currentAllowed: true, webCapable: true))
        XCTAssertFalse(ClipboardPolicy.canAttribute(previous: nil, current: first, previousAllowed: true, currentAllowed: true, webCapable: true))
        let gate = CaptureGate(config:MinniConfig())
        XCTAssertEqual(reason(gate.authorizeClipboard(app:AppIdentity(bundleID:"com.apple.Passwords",name:"Passwords"),window:WindowMetadata(title:"X"),pasteboardTypes:[])),.app)
        XCTAssertEqual(MenuCaptureState.capturing("Editor").line,"Capturing · Editor")
        XCTAssertEqual(MenuCaptureState.excluded("Bank").line,"Not capturing · Bank is excluded")
        XCTAssertEqual(MenuCaptureState.privateWindow.line,"Not capturing · private window")
        XCTAssertEqual(MenuCaptureState.excludedDomain("example.org").line,"Not capturing · example.org is excluded")
        XCTAssertEqual(MenuCaptureState.passwordField.line,"Not capturing · password field")
        XCTAssertEqual(MenuCaptureState.uncertainArea.line,"Not capturing · note may be in Personal Areas")
        XCTAssertEqual(MenuCaptureState.windowUnavailable.line,"Not capturing · focused window unavailable")
        XCTAssertEqual(MenuCaptureState.stopped.line,"Not capturing · Mac is inactive")
        XCTAssertTrue(MenuCaptureState.paused(Date(timeIntervalSince1970:0)).line.hasPrefix("Paused until "))
        XCTAssertEqual(MenuCaptureState.permission.line,"Not capturing · Accessibility permission needed")
        XCTAssertEqual(MenuCaptureState.portTaken.line,"Not capturing · MCP port 39410 is in use")
        XCTAssertEqual(MenuCaptureState.excluded(.privateWindow,app:AppIdentity(bundleID:"browser",name:"Browser"),window:WindowMetadata(title:"Private window")).line,MenuCaptureState.privateWindow.line)
        let browserWindow = WindowMetadata(title:"Tab",url:"https://example.org", webAreaURLs:["https://example.org"])
        var domainConfig = MinniConfig(); domainConfig.excludedDomains.append("example.org")
        XCTAssertEqual(MenuCaptureState.excluded(.domain,app:AppIdentity(bundleID:"browser",name:"Browser"),window:browserWindow,config:domainConfig).line,"Not capturing · example.org is excluded")
        XCTAssertEqual(MenuCaptureState.excluded(.secureField,app:AppIdentity(bundleID:"browser",name:"Browser"),window:browserWindow).line,MenuCaptureState.passwordField.line)
        XCTAssertEqual(MenuCaptureState.excluded(.personalAreasApp,app:AppIdentity(bundleID:"md.obsidian",name:"Obsidian"),window:browserWindow).line,"Not capturing · Obsidian (Personal Areas)")
        XCTAssertEqual(MenuCaptureState.excluded(.areas,app:AppIdentity(bundleID:"md.obsidian",name:"Obsidian"),window:browserWindow).line,MenuCaptureState.uncertainArea.line)
        let minute = PerfMinute(timestamp:Date(timeIntervalSince1970:120),captures:3,axDurationsMs:[1,2,10],ocrDurationsMs:[25],cpuSeconds:0.1)
        XCTAssertTrue(minute.line.hasPrefix("t=2 captures=3 ax_p50_ms=2.0 ax_p95_ms=10.0 metadata_ms=0.0 content_ms=13.0 ocr=1 ocr_ms=25.0 cpu_s=0.100"))
        XCTAssertTrue(minute.line.contains("fastpath_ticks=0 fastpath_no_web_focus=0"))
        let dir = try temporary(self)
        try PerfLog.append(minute,directory:dir)
        XCTAssertTrue(PerfLog.summary(directory:dir).contains("fast path 0 ticks / 0 no web focus"))
        let browser = AppIdentity(bundleID:"com.apple.Safari",name:"Safari")
        XCTAssertEqual(reason(gate.authorize(app:browser,window:WindowMetadata(title:"Tab"))), .pageNotReadable)
        XCTAssertEqual(MenuCaptureState.windowTooLarge.line,"Not capturing · window too large to check")
    }
    func testProductionOCRPipelineWritesNoPixelFiles() throws {
        let dataDir = try temporary(self), temp = try temporary(self)
        let beforeData = Set(try FileManager.default.contentsOfDirectory(atPath:dataDir.path))
        let beforeTemp = Set(try FileManager.default.contentsOfDirectory(atPath:temp.path))
        let pixels = Data(repeating:7,count:100)
        let result = try InMemoryOCRPipeline.run(capture: { pixels }, recognizer: FakeOCR(expected:pixels))
        XCTAssertEqual(result,"synthetic recognized")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath:dataDir.path)),beforeData)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath:temp.path)),beforeTemp)
    }
    func testImportRejectsConversationBeforeAnyCommit() throws {
        let dir = try temporaryBeforeConsent(self), export = dir.appendingPathComponent("export")
        try FileManager.default.createDirectory(at:export,withIntermediateDirectories:true)
        try "{\"id\":\"e1\",\"created\":\"2026-09-20T00:00:00+01:00\",\"kind\":\"native_ocr\",\"app\":\"Editor\",\"bundle_id\":\"dev.editor\",\"text\":\"synthetic\"}".write(to:export.appendingPathComponent("workstream_events.jsonl"),atomically:true,encoding:.utf8)
        try Data().write(to:export.appendingPathComponent("workstream_summaries.jsonl"))
        try "not-json".write(to:export.appendingPathComponent("conversations.json"),atomically:true,encoding:.utf8)
        let store = try EventStore(directory:dir)
        XCTAssertThrowsError(try PiecesImporter.run(directory:export,store:store,config:MinniConfig()))
        XCTAssertEqual(try store.count("events"),0)
    }
    func testConversations64MBBoundary() throws {
        let dir = try temporaryBeforeConsent(self), export = dir.appendingPathComponent("export")
        try FileManager.default.createDirectory(at:export,withIntermediateDirectories:true)
        try Data().write(to:export.appendingPathComponent("workstream_events.jsonl"))
        try Data().write(to:export.appendingPathComponent("workstream_summaries.jsonl"))
        let file = export.appendingPathComponent("conversations.json")
        try Data("[]".utf8).write(to:file)
        let handle = try FileHandle(forWritingTo:file)
        defer { try? handle.close() }
        try handle.truncate(atOffset:64 * 1024 * 1024)
        let store = try EventStore(directory:dir)
        XCTAssertThrowsError(try PiecesImporter.run(directory:export,store:store,config:MinniConfig())) { error in
            XCTAssertFalse(String(describing:error).contains("exceeds 64 MB"))
        }
        try handle.truncate(atOffset:64 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try PiecesImporter.run(directory:export,store:store,config:MinniConfig())) { error in
            XCTAssertTrue(String(describing:error).contains("exceeds 64 MB"))
        }
        XCTAssertEqual(try store.count("events"),0)
    }
    func testForgetSheetCombinesRangeWithAppOrSite() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00+01:00")
        for (id, offset, app, url) in [("a",Int64(0),"Editor","https://example.org/a"),("b",Int64(10_000),"Editor","https://example.org/b"),("c",Int64(0),"Browser","https://other.org/c")] {
            let input = event(id,ts:t+offset,text:"synthetic \(id)",app:app,url:url)
            try store.insertCapturedEvent(input,content:captured(input))
        }
        try store.forgetApp("Editor",start:t,end:t)
        XCTAssertNil(try store.event(id:"a"))
        XCTAssertNotNil(try store.event(id:"b"))
        try store.forgetDomain("example.org",start:t+1,end:t+20_000)
        XCTAssertNil(try store.event(id:"b"))
        XCTAssertNotNil(try store.event(id:"c"))
    }
    func testRecallDefaultLimitsCursorsAndTruncation() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00+01:00")
        for index in 0..<23 {
            let input = event("r\(index)",ts:t+Int64(index),text:"needle " + String(repeating:"x",count:3_000),source:"pieces-import")
            try store.insertImportedEvent(input)
        }
        let review = Clock.iso(Clock.milliseconds()+86_400_000)
        let (consumer,_) = try registry.add(client:"hermes",provider:"ollama",tiers:["summaries","raw"],local:true,termsNote:"Synthetic",reviewBy:review)
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        let first = try handler.call("search",args:["query":"needle"],consumer:consumer)
        let items = try XCTUnwrap(first["items"] as? [[String:Any]])
        XCTAssertEqual(items.count,20)
        XCTAssertEqual((items[0]["snippet"] as? String)?.count,2_000)
        XCTAssertEqual(items[0]["truncated"] as? Bool,true)
        let next = try handler.call("search",args:["query":"needle","cursor":try XCTUnwrap(first["nextCursor"] as? String)],consumer:consumer)
        XCTAssertEqual((next["items"] as? [[String:Any]])?.count,3)
        let full = try handler.call("get_events",args:["ids":["r0"]],consumer:consumer)
        XCTAssertEqual(((full["items"] as? [[String:Any]])?.first?["text"] as? String)?.count,3_007)
        try store.insertImportedEvent(event("exact",ts:t+100,text:"exactterm " + String(repeating:"x",count:1_990),source:"pieces-import"))
        let exact = try handler.call("search",args:["query":"exactterm"],consumer:consumer)
        let exactItem = try XCTUnwrap((exact["items"] as? [[String:Any]])?.first)
        XCTAssertEqual((exactItem["snippet"] as? String)?.count,2_000)
        XCTAssertNil(exactItem["truncated"])
    }
    func testConversationCursorKeepsSameTimestampMessages() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory:dir), registry = try ConsumerRegistry(directory:dir)
        let t = try Clock.parse("2026-09-20T01:00:00+01:00")
        try store.insertConversation(id:"c",name:"Synthetic",type:"chat",created:t,updated:t,annotations:[])
        for index in 0..<3 { try store.insertMessage(id:"m\(index)",conversationID:"c",role:"user",created:t,text:"synthetic \(index)",sentiment:nil) }
        let (consumer,_) = try registry.add(client:"hermes",provider:"ollama",tiers:["summaries","raw"],local:true,termsNote:"Synthetic",reviewBy:Clock.iso(Clock.milliseconds()+86_400_000))
        let handler = MCPHandler(store:store,registry:registry,config:MinniConfig())
        let first = try handler.call("get_conversation",args:["id":"c","limit":2],consumer:consumer)
        XCTAssertEqual((first["items"] as? [[String:Any]])?.map { $0["id"] as? String },["m0","m1"])
        let second = try handler.call("get_conversation",args:["id":"c","limit":2,"cursor":try XCTUnwrap(first["nextCursor"] as? String)],consumer:consumer)
        XCTAssertEqual((second["items"] as? [[String:Any]])?.map { $0["id"] as? String },["m2"])
    }
}
