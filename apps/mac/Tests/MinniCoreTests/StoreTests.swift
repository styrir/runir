import Foundation
import XCTest
@testable import MinniCore

final class StoreTests: XCTestCase {
    func testDedupeFTSRetentionAndPermissions() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory:dir)
        let now: Int64 = 2_000_000_000_000
        XCTAssertTrue(try store.insertCapturedEvent(event("a",ts:now-31*86_400_000,text:"alpha secret\nPASSWORD=hidden"),content:captured(event("a",ts:now-31*86_400_000,text:"alpha secret\nPASSWORD=hidden"))))
        XCTAssertFalse(try store.insertCapturedEvent(event("b",ts:now,text:"alpha secret\nPASSWORD=hidden"),content:captured(event("b",ts:now,text:"alpha secret\nPASSWORD=hidden"))))
        XCTAssertTrue(try store.insertImportedEvent(event("c",ts:now-40*86_400_000,text:"archive beta",source:"pieces-import")))
        XCTAssertEqual(try store.count("events"),2)
        XCTAssertEqual(try store.search("alpha",includeRaw:true).count,1)
        XCTAssertFalse(try store.item(id:"a")?.text.contains("hidden") ?? true)
        try store.purge(now:now)
        XCTAssertEqual(try store.count("events"),1)
        XCTAssertTrue(try store.search("alpha",includeRaw:true).isEmpty)
        XCTAssertEqual(try store.search("beta",includeRaw:true).count,1)
        let mode = try FileManager.default.attributesOfItem(atPath:dir.appendingPathComponent("minni.sqlite").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode,0o600)
    }
    func testForgetControlsAndFTSDelete() throws {
        let store = try EventStore(directory:temporaryBeforeConsent(self)), now: Int64 = 2_000_000_000_000
        try store.insertCapturedEvent(event("a",ts:now-60_000,text:"one apple",url:"https://sub.example.org/a"),content:captured(event("a",ts:now-60_000,text:"one apple",url:"https://sub.example.org/a")))
        try store.insertCapturedEvent(event("b",ts:now-600_000,text:"two banana",app:"Other",bundle:"other.app"),content:captured(event("b",ts:now-600_000,text:"two banana",app:"Other",bundle:"other.app")))
        try store.insertImportedEvent(event("c",ts:now,text:"archive cherry",source:"pieces-import",bundle:"archive.app"))
        try store.forgetLast(minutes:2,now:now)
        XCTAssertNil(try store.item(id:"a")); XCTAssertEqual(try store.search("apple",includeRaw:true).count,0)
        try store.forgetApp("other.app")
        XCTAssertNil(try store.item(id:"b"))
        try store.clearAll(allSources:false)
        XCTAssertNotNil(try store.item(id:"c"))
        try store.clearAll(allSources:true)
        XCTAssertEqual(try store.count("events"),0)
        try store.insertCapturedEvent(event("d",ts:now,text:"domain delta",url:"https://sub.example.org/a"),content:captured(event("d",ts:now,text:"domain delta",url:"https://sub.example.org/a")))
        try store.forgetDomain("example.org")
        XCTAssertNil(try store.item(id:"d"))
        try store.insertCapturedEvent(event("e",ts:now,text:"range epsilon"),content:captured(event("e",ts:now,text:"range epsilon")))
        try store.forgetRange(start:now,end:now)
        XCTAssertNil(try store.item(id:"e"))
    }
    func testConfigSeedAndRegistry() throws {
        let dir = try temporary(self), config = try DataDirectory.loadConfig(at:dir)
        XCTAssertTrue(config.excludedBundleIDs.contains("com.apple.Passwords"))
        let mode = try FileManager.default.attributesOfItem(atPath:dir.appendingPathComponent("config.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode,0o600)
        let registry = try ConsumerRegistry(directory:dir)
        let review = Clock.iso(Clock.milliseconds()+86_400_000)
        XCTAssertThrowsError(try registry.add(client:"hermes",provider:"mistral",tiers:["summaries","raw"],local:false,termsNote:"Reviewed synthetic terms",reviewBy:review))
        let (consumer,token) = try registry.add(client:"codex",provider:"openai",tiers:["summaries","raw"],local:false,termsNote:"Reviewed synthetic retention/training/region terms",reviewBy:review)
        XCTAssertEqual(try registry.authenticate(token)?.id,consumer.id)
        XCTAssertNil(try registry.authenticate("unknown"))
        let raw = try String(contentsOf:dir.appendingPathComponent("consumers.json"),encoding:.utf8)
        XCTAssertFalse(raw.contains(token))
        try registry.revoke(consumer.id)
        XCTAssertNil(try registry.authenticate(token))
    }
    func testTimelineCursorPreservesSameTimestampRows() throws {
        let store = try EventStore(directory:temporaryBeforeConsent(self)), ts: Int64 = 2_000_000_000_000
        XCTAssertTrue(try store.insertCapturedEvent(event("a",ts:ts,text:"first"),content:captured(event("a",ts:ts,text:"first"))))
        XCTAssertTrue(try store.insertCapturedEvent(event("b",ts:ts,text:"second"),content:captured(event("b",ts:ts,text:"second"))))
        let first = try store.timeline(start:ts,end:ts,includeRaw:true,limit:1)
        XCTAssertEqual(first.map(\.id),["a"])
        let second = try store.timeline(start:ts,end:ts,includeRaw:true,limit:1,cursor:(ts,"a"))
        XCTAssertEqual(second.map(\.id),["b"])
    }
}

final class PerfLogRotationTests: XCTestCase {
    func testPerfLogRotatesOnceAtLimit() throws {
        let url = try temporary(self).appendingPathComponent("perf.log")
        try Data(repeating: 65, count: 10).write(to: url)
        PerfLog.rotate(url, limit: 11)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        PerfLog.rotate(url, limit: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("1")).count, 10)
        try Data(repeating: 66, count: 12).write(to: url)
        PerfLog.rotate(url, limit: 10)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("1")).count, 12)
    }

    func testSnapshotDefaultsStayUnderDailyWriteBudget() {
        let config = MinniConfig()
        XCTAssertEqual(config.snapshotIntervalHours * config.snapshotKeep, 24)
        XCTAssertLessThanOrEqual(24 / config.snapshotIntervalHours, 2)
    }
}
