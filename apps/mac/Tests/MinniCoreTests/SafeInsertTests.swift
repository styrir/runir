import Foundation
import XCTest
@testable import MinniCore

/// An insert can wait for another writer. What the owner does meanwhile must count: the gate and the
/// stop signal are asked after the wait, and Pause does not wait for the store.
final class SafeInsertTests: XCTestCase {
    private var dir: URL!
    private var store: EventStore!
    private let stop = CaptureStopSignal()

    override func setUpWithError() throws {
        dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        try DataDirectory.updateConfig(at: dir) { $0.appDecisions = ["dev.synthetic": AppDecision(decision: .allow, name: "Editor", decidedAt: 1, source: .prompt)] }
        store = try EventStore(directory: dir)
    }
    override func tearDown() { store = nil }

    private func clip(_ id: String, kind: String = "clipboard") -> EventInput {
        var input = event(id, ts: Clock.milliseconds(), text: "copied \(id)"); input.kind = kind; return input
    }
    private func deny() throws {
        try DataDirectory.updateConfig(at: dir) { $0.setDecision(bundleID: "dev.synthetic", name: "Editor", .deny, source: .settings, now: Clock.milliseconds()) }
    }
    /// Starts an insert the way the agent does, and returns once it is waiting.
    private func insertInBackground(_ input: EventInput) throws -> (XCTestExpectation, () -> Result<CaptureInsertResult, Error>?) {
        let done = expectation(description: "insert"), content = try captured(input), store = store!, stop = stop
        final class Box: @unchecked Sendable { var value: Result<CaptureInsertResult, Error>? }
        let box = Box()
        DispatchQueue.global().async {
            box.value = Result { try store.insertCapturedEventResult(input, content: content, whileRunning: { insert in try stop.withRunning(insert) }) }
            done.fulfill()
        }
        usleep(200_000)
        return (done, { box.value })
    }
    private func holdWriteLock(_ sql: String = "DELETE FROM access_log") throws -> OtherProcess {
        let other = try OtherProcess(database: dir.appendingPathComponent("minni.sqlite"))
        try other.run("BEGIN IMMEDIATE; \(sql)")
        return other
    }

    func testAWriteWaitsAndIsStoredWhenNothingChanged() throws {
        let other = try holdWriteLock()
        for kind in ["clipboard", "ax"] {
            let (done, result) = try insertInBackground(clip(kind, kind: kind))
            XCTAssertNil(result(), "still waiting")
            try other.run("COMMIT")
            wait(for: [done], timeout: 60)
            XCTAssertEqual(try result()?.get().didInsert, true)
            XCTAssertNotNil(try store.event(id: kind))
            try other.run("BEGIN IMMEDIATE")
        }
    }

    func testDontAllowDuringTheWaitStoresNothing() throws {
        for kind in ["clipboard", "ax"] {
            let other = try holdWriteLock()
            let (done, result) = try insertInBackground(clip(kind, kind: kind))
            try deny()
            try other.run("COMMIT")
            wait(for: [done], timeout: 60)
            XCTAssertThrowsError(try result()?.get())
            XCTAssertEqual(try store.count("events"), 0, kind)
        }
    }

    /// The worst case: another process forgets an app, and the owner stops allowing it meanwhile.
    func testAForgottenAndDeniedAppStaysEmpty() throws {
        let first = clip("first")
        try store.insertCapturedEvent(first, content: captured(first))
        let other = try holdWriteLock("DELETE FROM events WHERE bundle_id='dev.synthetic'")
        let (done, _) = try insertInBackground(clip("second"))
        try deny()
        try other.run("COMMIT")
        wait(for: [done], timeout: 60)
        XCTAssertEqual(try store.count("events"), 0)
    }

    /// The same within the agent, where the insert waits for the store's own lock.
    func testDontAllowDuringAForgetInThisProcessStoresNothing() throws {
        var waiting: XCTestExpectation?
        try store.importBatch {
            waiting = try insertInBackground(clip("a")).0
            try deny()
        }
        wait(for: [try XCTUnwrap(waiting)], timeout: 60)
        XCTAssertEqual(try store.count("events"), 0)
    }

    func testPauseDuringTheWaitIsImmediateAndStoresNothing() throws {
        let other = try holdWriteLock()
        let (done, result) = try insertInBackground(clip("a"))
        let before = Date()
        stop.update { $0.pausedUntil = .distantFuture }
        let pause = Date().timeIntervalSince(before)
        _ = try store.latestAccessTimes(consumerIDs: ["a"])
        let read = Date().timeIntervalSince(before) - pause
        XCTAssertNil(result(), "the insert still waits, so neither waited for it")
        XCTAssertLessThan(pause + read, 5)
        print(String(format: "MEASURED pause during the wait %.4f s, read %.4f s", pause, read))
        try other.run("COMMIT")
        wait(for: [done], timeout: 60)
        XCTAssertEqual(try result()?.get(), .stopped)
        XCTAssertEqual(try store.count("events"), 0)
    }

    /// Once Pause has returned, an insert that was already being made is in the store or never will be.
    func testPauseWaitsOnlyForAnInsertThatHasTheLock() throws {
        let input = clip("a"), stop = stop, store = store!
        let paused = expectation(description: "paused")
        let reader = try EventStore(directory: dir)
        try store.insertCapturedEventResult(input, content: captured(input), whileRunning: { insert in
            try stop.withRunning {
                DispatchQueue.global().async { stop.update { $0.locked = true }; paused.fulfill() }
                usleep(50_000)
                let result = try insert()
                XCTAssertEqual(try reader.count("events"), 1, "committed while Pause still waits")
                return result
            }
        })
        wait(for: [paused], timeout: 60)
        XCTAssertEqual(try store.insertCapturedEventResult(clip("b"), content: captured(clip("b")), whileRunning: { try stop.withRunning($0) }), .stopped)
    }

    func testAWriteGivesUpWhenTheLockIsHeldTooLong() throws {
        XCTAssertEqual(store.writePatience, 10, "longer than a large Forget usually takes")
        store.writePatience = 0.5
        let other = try holdWriteLock()
        let start = Date()
        XCTAssertThrowsError(try store.log(consumer: "c", tool: "search", start: nil, end: nil, count: 0, withheld: 0))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), store.writePatience)
        store.writePatience = 10
        try other.run("ROLLBACK")
        try store.log(consumer: "c", tool: "search", start: nil, end: nil, count: 0, withheld: 0)
        XCTAssertEqual(try store.count("access_log"), 1)
    }

    /// The settings the caller gives are the ones the last check uses.
    func testTheLastCheckUsesTheCallersSettings() throws {
        let input = clip("a")
        XCTAssertThrowsError(try store.insertCapturedEventResult(input, content: captured(input), settings: {
            var config = try DataDirectory.loadConfig(at: self.dir)
            config.setDecision(bundleID: "dev.synthetic", name: "Editor", .deny, source: .menu, now: 2)
            return config
        }))
        XCTAssertThrowsError(try store.insertCapturedEventResult(input, content: captured(input), settings: { throw MinniError.invalid("unreadable") }))
        XCTAssertEqual(try store.count("events"), 0)
    }
}
