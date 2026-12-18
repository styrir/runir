import CSQLite
import Foundation
import TestSupport
import XCTest
@testable import MinniCore

/// What a Forget says and does when it cannot finish, the one clean of a store from before this build, and expiry.
final class ForgetLimitsTests: XCTestCase {
    private func lab(rows: Int = 1_200, words: Int = 120, _ setup: String? = nil) throws -> (ForgetLab, EventStore) {
        let dir = try temporaryBeforeConsent(self)
        if let setup { try OtherProcess(database: dir.appendingPathComponent("minni.sqlite"), onSystemLibrary: true).run(setup) }
        let lab = try ForgetLab(dir, rows: rows, every: 2, words: words)
        return (lab, try EventStore(directory: dir))
    }

    // MARK: Room on the disk

    func testWithTooLittleRoomNothingIsTouched() throws {
        let (lab, store) = try lab(rows: 300)
        let before = try ForgetLab.state(of: lab.directory)
        store.upkeep!.freeSpace = { _ in 100_000_000 }
        XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) { XCTAssertTrue("\($0)".contains("too little free space") && "\($0)".contains("Nothing was removed"), "\($0)") }
        XCTAssertEqual(try ForgetLab.state(of: lab.directory), before)
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertEqual(try store.forgetApp("dev.nobody"), 0, "nothing to do needs no room")
    }

    /// A snapshot made by a Forget is a clone. What the next Forget rewrites then needs new room.
    func testRoomIsCountedForWhatTheStoreSharesWithItsSnapshot() throws {
        let (lab, store) = try lab(rows: 2_000, words: 300)
        XCTAssertEqual(StoreUpkeep.sharedSize(lab.file), 0)
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 1_000)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: lab.file.path)[.size] as? Int64), shared = StoreUpkeep.sharedSize(lab.file)
        XCTAssertGreaterThan(shared, size * 8 / 10)
        // Measured at 4 GB: five rows took 2.1 GB of new room, and a seventh of them all of the store's size.
        XCTAssertEqual(StoreUpkeep.spaceNeeded(store: 4_000_000_000, shared: 4_000_000_000, rows: 5), 2_650_204_800)
        XCTAssertEqual(StoreUpkeep.spaceNeeded(store: 4_000_000_000, shared: 4_000_000_000, rows: 400_000), 4_650_000_000)
        XCTAssertEqual(StoreUpkeep.spaceNeeded(store: 4_000_000_000, shared: 0, rows: 400_000), 650_000_000)
        XCTAssertEqual(StoreUpkeep.spaceNeeded(store: 4_000_000_000, shared: 1_000, rows: .max), 650_001_000)
    }

    func testWhenTheDiskFillsCapturesGoOnAndTheForgetContinuesLater() throws {
        let outside = try temporary(self), image = outside.appendingPathComponent("small.dmg"), volume = outside.appendingPathComponent("volume")
        func hdiutil(_ arguments: [String]) throws {
            let process = childProcess()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments + ["-quiet"]
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try hdiutil(["create", "-size", "120m", "-fs", "APFS", "-volname", "small", image.path])
        try hdiutil(["attach", image.path, "-mountpoint", volume.path, "-nobrowse"])
        defer { try? hdiutil(["detach", volume.path, "-force"]) }
        let dir = volume.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try JSONEncoder().encode(MinniConfig(appDecisions: nil)).write(to: dir.appendingPathComponent("config.json"))
        let lab = try ForgetLab(dir, rows: 6_000, every: 2, words: 300), kept = try ForgetLab.keptRows(lab.file)
        do {
            let store = try EventStore(directory: dir)
            store.upkeep!.freeSpace = { _ in .max }
            // Something else fills the disk right after the Forget was recorded.
            let filler = volume.appendingPathComponent("filler"), spare = volume.appendingPathComponent("spare")
            try Data((0..<(3 << 20)).map { _ in UInt8.random(in: 0...255) }).write(to: spare)
            var isFull = false
            store.watching { step in
                guard !isFull else { return }
                isFull = true
                FileManager.default.createFile(atPath: filler.path, contents: nil)
                guard let handle = try? FileHandle(forWritingTo: filler) else { return XCTFail("no filler") }
                for size in [1 << 20, 64 << 10, 4 << 10] {
                    let noise = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
                    while (try? handle.write(contentsOf: noise)) != nil, (try? handle.synchronize()) != nil {}
                }
                try? handle.close()
            }
            XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) { XCTAssertTrue("\($0)".contains("full"), "\($0)") }
            XCTAssertTrue(isFull)
            XCTAssertTrue(EventStore.finishingForget(in: dir), "what is left of it is not shown")
            // With a little room captures go on, though the Forget may not.
            try FileManager.default.removeItem(at: spare)
            let input = event("late", ts: ForgetLab.now + 5, text: "ordinary kettle", bundle: "dev.later")
            XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input)))
            try FileManager.default.removeItem(at: filler)
            try waitUntilFinished(store)
            XCTAssertNotNil(try store.event(id: "late"))
            XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 0)
        }
        XCTAssertEqual(try lab.left(), [:])
        XCTAssertEqual(try ForgetLab.keptRows(lab.file), kept)
        XCTAssertNil(try soundness(lab.file))
    }

    // MARK: What cannot be confirmed

    func testAPageThatCannotBeCheckedIsReportedAndDoesNotBlockTheRest() throws {
        let (lab, store) = try lab()
        try store.insertConversation(id: "c", name: "talk", type: "chat", created: 1, updated: 2, annotations: [])
        let connection = try StoreConnection(lab.file), page = try connection.int("SELECT rootpage FROM sqlite_schema WHERE name='conversations'")
        func setFragments(_ count: String) throws {
            try connection.run("UPDATE sqlite_dbpage SET data=CAST(substr(data,1,7)||x'\(count)'||substr(data,9) AS BLOB) WHERE pgno=?", [page])
        }
        try setFragments("05")
        for attempt in 1...2 {
            XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) { XCTAssertTrue("\($0)".contains("could not confirm that every page is clear"), "\(attempt): \($0)") }
            XCTAssertTrue(try store.hasPendingForget(), "it stays open")
            // Everything else is done, and the store is as usable as ever.
            XCTAssertEqual(try lab.left(), [:])
            XCTAssertEqual(try store.snapshots().count, 1)
            XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 0)
            XCTAssertFalse(EventStore.clearingForget(in: lab.directory) || EventStore.finishingForget(in: lab.directory))
        }
        XCTAssertNoThrow(try ReadOnlyStore.withConnection(directory: try copy(lab.directory)) { _ in })
        // Once the page is in order, asking again ends it.
        try setFragments("00")
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 0)
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertNil(try soundness(lab.file))
    }
    private func copy(_ folder: URL) throws -> URL {
        let copy = try temporary(self).appendingPathComponent("copy")
        XCTAssertEqual(clonefile(folder.path, copy.path, 0), 0)
        return copy
    }

    func testAStoreThatCannotBeClearedSaysWhy() throws {
        let (lab, store) = try lab(rows: 400, "PRAGMA auto_vacuum=FULL; CREATE TABLE first(x); PRAGMA journal_mode=WAL")
        let kept = try ForgetLab.keptRows(lab.file)
        XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) {
            XCTAssertTrue("\($0)".contains("could not confirm that every page is clear") && "\($0)".contains("shrink by itself"), "\($0)")
        }
        XCTAssertTrue(try store.hasPendingForget())
        XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 0)
        XCTAssertEqual(try ForgetLab.keptRows(lab.file), kept)
    }

    // MARK: The one clean of a store from before

    /// What an older agent deleted is gone from view and still in its files.
    private func oldStore() throws -> ForgetLab {
        let (lab, store) = try lab()
        let name = try store.snapshotNow().name, copy = lab.directory.appendingPathComponent("pre-restore-saved/minni.sqlite")
        try OtherProcess(database: lab.file, onSystemLibrary: true).run("PRAGMA foreign_keys=ON; DELETE FROM events WHERE id GLOB 'g*'")
        try OtherProcess(database: lab.directory.appendingPathComponent("snapshots/\(name)"), onSystemLibrary: true).run("PRAGMA foreign_keys=ON; DELETE FROM events WHERE id GLOB 'g*'")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: lab.directory.appendingPathComponent("snapshots/\(name)"), to: copy)
        XCTAssertEqual(try lab.left().filter { $0.value > 1_000 }.count, 4, "the test can see the text")
        return lab
    }

    func testAnOldStoreIsCleanedOnceInTheBackground() throws {
        let lab = try oldStore(), kept = try ForgetLab.keptRows(lab.file)
        let store = try EventStore(directory: lab.directory), agent = try EventStore(directory: lab.directory)
        store.watching { _ in usleep(5_000) }
        let used = try cpuSeconds { try store.cleanOnce() }
        XCTAssertLessThan(used, 0.1)
        XCTAssertTrue(try store.hasPendingForget(), "it runs behind this")
        // Reads and captures go on meanwhile.
        XCTAssertGreaterThan(try store.count("events"), 0)
        for id in 0..<20 {
            let input = event("during\(id)", ts: ForgetLab.now + Int64(id), text: "ordinary kettle \(id)", bundle: "dev.later")
            XCTAssertTrue(try agent.insertCapturedEvent(input, content: captured(input)))
        }
        try waitUntilFinished(store)
        XCTAssertEqual(try lab.left(), [:])
        XCTAssertEqual(try ForgetLab.keptRows(lab.file), kept)
        XCTAssertEqual(try store.capturedCount(app: "dev.later", start: 0, end: .max), 20)
        XCTAssertNil(try soundness(lab.file))
        XCTAssertEqual(try store.snapshots().map(\.verified), [true])
        XCTAssertNil(EventStore.noticeSize(in: lab.directory), "no Forget to tell the companion about")
        // Once.
        let before = try ForgetLab.state(of: lab.directory)
        try store.cleanOnce()
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertEqual(try ForgetLab.state(of: lab.directory), before)
    }

    func testAKilledCleanIsContinued() throws {
        let lab = try oldStore(), kept = try ForgetLab.keptRows(lab.file)
        for (step, count) in [("merge", 1), ("merge", 2), ("clear", 1), ("replace", 1)] {
            XCTAssertTrue(try Helper(["clean", lab.directory.path, "step", step, "\(count)"]).finish().wasKilled, "\(step) \(count)")
        }
        let store = try EventStore(directory: lab.directory)
        try waitUntilFinished(store)
        XCTAssertEqual(try lab.left(), [:])
        XCTAssertEqual(try ForgetLab.keptRows(lab.file), kept)
        XCTAssertNil(try soundness(lab.file))
    }

    func testTheCleanWaitsForRoom() throws {
        let lab = try oldStore(), store = try EventStore(directory: lab.directory)
        store.upkeep!.freeSpace = { _ in 1_000 }
        try store.cleanOnce()
        usleep(1_500_000)
        XCTAssertTrue(try store.hasPendingForget())
        XCTAssertFalse(try lab.left().isEmpty)
        store.upkeep!.freeSpace = { _ in .max }
        try waitUntilFinished(store)
        XCTAssertEqual(try lab.left(), [:])
    }

    func testADebugBuildCanRefuseStoreCallsOnTheMainThread() throws {
        let dir = try temporaryBeforeConsent(self), store = try EventStore(directory: dir)
        MainThreadRule.refuse(for: dir)
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertThrowsError(try store.count("events"))
        XCTAssertThrowsError(try store.forgetApp("dev.gone"))
        XCTAssertThrowsError(try store.retentionPurge())
        XCTAssertThrowsError(try store.snapshotNow())
        XCTAssertThrowsError(try store.log(consumer: "c", tool: "t", start: nil, end: nil, count: 0, withheld: 0))
        XCTAssertThrowsError(try EventStore(directory: dir))
        XCTAssertThrowsError(try EventStore.reading(directory: dir) { try $0.count("events") })
        let done = expectation(description: "elsewhere")
        DispatchQueue.global().async { XCTAssertEqual(try? store.count("events"), 0); done.fulfill() }
        wait(for: [done], timeout: 60)
    }

    // MARK: Expiry

    func testExpiryDeletesInShortTurnsAndLeavesNoRowInAFreePage() throws {
        let (lab, store) = try lab(rows: 3_000, words: 600)
        var turns = 0
        let agent = try EventStore(directory: lab.directory)
        store.watching { step in
            guard step == "expire" else { return }
            turns += 1
            let input = event("during\(turns)", ts: ForgetLab.now + 40 * 86_400_000, text: "ordinary kettle \(turns)", bundle: "dev.later")
            do { XCTAssertTrue(try agent.insertCapturedEvent(input, content: captured(input))) } catch { XCTFail("\(error)") }
        }
        let expired = ForgetLab.now + 30 * 86_400_000
        try store.retentionPurge(now: expired + 1)
        XCTAssertGreaterThan(turns, 5)
        XCTAssertEqual(try store.count("events"), turns)
        // Free pages hold nothing. Gaps in used ones can: clearing after expiry is a later piece of work.
        let connection = try StoreConnection(lab.file)
        let free = try connection.int("""
            SELECT count(*) FROM sqlite_dbpage WHERE pgno NOT IN (SELECT pageno FROM dbstat) AND instr(lower(data),CAST('xqvgone' AS BLOB))>0
            """)
        XCTAssertEqual(free, 0)
        XCTAssertGreaterThan(try connection.int("PRAGMA freelist_count"), 500)
        // Again finds nothing.
        turns = 0
        try store.retentionPurge(now: expired + 1)
        XCTAssertEqual(turns, 0)
    }
}
