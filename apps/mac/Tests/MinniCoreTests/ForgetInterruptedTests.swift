import CSQLite
import Foundation
import TestSupport
import XCTest
@testable import MinniCore

/// `store-helper` in a process of its own.
final class Helper {
    private let process = childProcess(), input = Pipe(), output = Pipe()
    init(_ arguments: [String]) throws {
        process.executableURL = Bundle(for: ForgetInterruptedTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("store-helper")
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }
    /// What it printed, and whether it was killed. A capturing one ends when its input does.
    func finish() -> (numbers: [Double], wasKilled: Bool) {
        try? input.fileHandleForWriting.close()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (said.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }, process.terminationReason == .uncaughtSignal)
    }
}

/// A Forget that is killed anywhere is finished by the next writer, beside captures, and leaves what a Forget leaves
/// that was not killed.
final class ForgetInterruptedTests: XCTestCase {
    private var template: URL!, kept = "", folders = 0

    /// Half of 1,600 rows to forget, with a snapshot and a copy from a restore.
    private func makeTemplate() throws {
        template = try temporaryBeforeConsent(self)
        let lab = try ForgetLab(template, rows: 1_600, every: 2, words: 120)
        let name = try EventStore(directory: template).snapshotNow().name
        let copy = template.appendingPathComponent("pre-restore-saved/minni.sqlite")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: template.appendingPathComponent("snapshots/\(name)"), to: copy)
        kept = try ForgetLab.keptRows(lab.file)
    }
    private func fresh() throws -> URL {
        folders += 1
        let folder = template.deletingLastPathComponent().appendingPathComponent("\(template.lastPathComponent)-\(folders)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(clonefile(template.path, folder.path, 0), 0)
        return folder
    }

    /// Where a Forget was when it was killed.
    private func place(_ folder: URL) throws -> String {
        let connection = try StoreConnection(folder.appendingPathComponent("minni.sqlite"))
        if let step = try connection.text("SELECT step FROM cleanup") { return step }
        return try connection.int("SELECT count(*) FROM pending_forget") > 0 ? "delete" : "outside"
    }

    private func check(_ how: [String]) throws -> String {
        let folder = try fresh(), what = how.joined(separator: " ")
        let agent = try Helper(["capture", folder.path, "live", "5"])
        let forget = try Helper(["forget", folder.path, "dev.ghxqvgone"] + how).finish()
        // How many changes a Forget makes to files varies with the captures beside it. One that ended before its point
        // is checked like the others and counted apart.
        if how.first == "step" { XCTAssertTrue(forget.wasKilled, what) }
        let place = forget.wasKilled ? try place(folder) : "finished"
        // The running agent finishes it. Nothing else opens the store for writing until then.
        let watcher = try StoreConnection(folder.appendingPathComponent("minni.sqlite"))
        var isUnfinished = true, since = Date(), last = Int64(-1)
        while isUnfinished, Date().timeIntervalSince(since) < 60 {
            // Its captures commit too, so this asks for what only the Forget changes.
            let now = try watcher.int("SELECT coalesce(sum(length(step)*1000003+page),0)+(SELECT count(*) FROM events WHERE id GLOB 'g*')*7+(SELECT count(*) FROM events_fts_data WHERE id>10) FROM cleanup")
            if now != last { (last, since) = (now, Date()) }
            isUnfinished = [0, 2].contains(EventStore.noticeSize(in: folder))
            if isUnfinished { usleep(20_000) }
        }
        XCTAssertFalse(isUnfinished, "\(what): nobody finished it")
        do {
            let store = try EventStore(directory: folder)
            // Killed before the request was recorded: then nothing had happened yet.
            if try store.count("events") > 0, try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max) > 0 {
                XCTAssertTrue(place == "outside", "\(what): rows are back at \(place)")
                XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 800, what)
            }
            try waitUntilFinished(store)
        }
        let captured = agent.finish().numbers
        XCTAssertEqual(captured.count, 3, what)
        let file = folder.appendingPathComponent("minni.sqlite")
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:], "\(what), at \(place)")
        XCTAssertEqual(try ForgetLab.keptRows(file), kept, what)
        XCTAssertNil(try soundness(file), what)
        let store = try EventStore(directory: folder)
        XCTAssertEqual(try store.capturedCount(app: "dev.live", start: 0, end: .max), Int(captured.first ?? -1), "\(what): a capture is missing")
        XCTAssertEqual(captured.dropFirst().first, 0, "\(what): a capture failed")
        XCTAssertEqual(try store.snapshots().map(\.verified), [true], what)
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 0, what)
        return place
    }

    /// `RUNIR_FORGET_KILLS` sets how many points are tried.
    func testAKillInsideATurnIsFinishedByTheNextWriter() throws {
        try makeTemplate()
        let whole = try Helper(["forget", fresh().path, "dev.ghxqvgone"]).finish().numbers
        XCTAssertEqual(whole.last, 800)
        let changes = Int(try XCTUnwrap(whole.first)), points = ProcessInfo.processInfo.environment["RUNIR_FORGET_KILLS"].flatMap(Int.init) ?? 16
        var places: [String: Int] = [:]
        // Most changes are made in the copy. So every other point is in the last part, where the store itself is cleared.
        for point in 1...points {
            let part = point % 2 == 0 ? Double(point) / Double(points + 1) : 0.93 + 0.07 * Double(point) / Double(points + 1)
            places[try check(["change", "\(max(1, Int(Double(changes) * part)))"]), default: 0] += 1
        }
        print("KILLED at \(points) of \(changes) changes to files: \(places)")
        XCTAssertGreaterThan(places.filter { $0.key != "finished" }.count, 2)
        XCTAssertLessThan(places["finished", default: 0], points / 2)
    }

    func testAKillBetweenTurnsIsFinishedByTheNextWriter() throws {
        try makeTemplate()
        var places: Set<String> = []
        for step in ["record", "copies", "delete", "merge", "clear", "replace", "done"] {
            places.insert(try check(["step", step, "1"]))
        }
        XCTAssertTrue(places.isSuperset(of: ["delete", "merge", "replace", "outside"]) && !places.isDisjoint(with: ["clear", "free"]), "\(places)")
    }

    /// An older agent on the library of macOS captures and deletes in its own way while this build forgets and clears.
    func testAnAgentOnTheSystemLibraryWorksBesideIt() throws {
        try makeTemplate()
        let folder = try fresh(), file = folder.appendingPathComponent("minni.sqlite")
        let old = try OtherProcess(database: file, onSystemLibrary: true), stop = CaptureStopSignal(), done = expectation(description: "old agent")
        final class Count: @unchecked Sendable { var stored = 0, failed = 0 }
        let count = Count()
        DispatchQueue.global().async {
            try? old.run("PRAGMA foreign_keys=ON")
            while !stop.stopped() {
                let id = count.stored
                do {
                    try old.run("INSERT INTO events SELECT 'old\(id)',\(id),'Older','dev.older','Window \(id)',NULL,'clipboard','older words \(id) '||hex(randomblob(\(50 + id * 97 % 4_000))),'h','minni','[]',\(id)")
                    if id % 10 == 9 { try old.run("DELETE FROM events WHERE id='old\(id - 5)'") }
                } catch { count.failed += 1; break }
                count.stored += 1
                // Far more often than any agent captures, but not without a pause, or the store grows without limit.
                usleep(4_000)
            }
            done.fulfill()
        }
        let store = try EventStore(directory: folder)
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 800)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:])
        for _ in 0..<20 { try clearAgain(file) }
        stop.update { $0.locked = true }
        wait(for: [done], timeout: 60)
        XCTAssertEqual(count.failed, 0)
        XCTAssertGreaterThan(count.stored, 50)
        XCTAssertEqual(try store.capturedCount(app: "dev.older", start: 0, end: .max), count.stored - count.stored / 10)
        XCTAssertEqual(try ForgetLab.keptRows(file), kept)
        XCTAssertNil(try soundness(file))
    }
    private func clearAgain(_ file: URL) throws {
        XCTAssertEqual(try PageClearing(StoreConnection(file)).run(between: { usleep(12_000) }).unclear, 0)
    }

    // MARK: What must wait, and what must not

    func testOpeningNeverWaitsForAnUnfinishedForgetAndRestoresWaitForItsEnd() throws {
        try makeTemplate()
        let folder = try fresh(), snapshot = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path + "/snapshots").first)
        for (step, readable) in [("record", false), ("merge", true)] {
            XCTAssertTrue(try Helper(["forget", folder.path, "dev.ghxqvgone", "step", step, "1"]).finish().wasKilled)
            // The old snapshot still holds the rows, and is the way back should clearing go wrong.
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path + "/snapshots"), [snapshot])
            XCTAssertThrowsError(try SnapshotRestore.restore(snapshot, directory: folder)) { XCTAssertTrue("\($0)".contains("not finished"), "\($0)") }
            XCTAssertThrowsError(try ReadOnlyStore.withConnection(directory: folder) { _ in }) { XCTAssertEqual($0 as? CaptureReadError, .finishingForget) }
            if readable {
                XCTAssertEqual(try EventStore.reading(directory: folder) { try $0.count("events") }, Int(kept.prefix(while: { $0 != ":" })))
                XCTAssertEqual(try EventStore.reading(directory: folder) { try $0.search("xqvgone", includeRaw: true).count }, 0)
            } else {
                XCTAssertThrowsError(try EventStore.reading(directory: folder) { try $0.count("events") })
            }
        }
        // It opens while someone else has the lock that finishing needs, and even a writer's turn.
        let held = open(folder.path + "/snapshot.lock", O_RDWR)
        XCTAssertEqual(fileLock(held, LOCK_EX), 0)
        let start = try cpuSeconds { _ = try EventStore(directory: folder) }
        XCTAssertLessThan(start, 0.1)
        XCTAssertEqual(EventStore.noticeSize(in: folder), 2, "opening did none of it")
        Darwin.close(held)
        let store = try EventStore(directory: folder)
        try waitUntilFinished(store)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:])
        XCTAssertFalse(try store.snapshots().map(\.name).contains(snapshot))
    }

    /// The owner sees that it is not done, the log does not grow without limit, and the work goes on where it can.
    func testAReaderThatHoldsTheLogKeepsItUnfinished() throws {
        try makeTemplate()
        let folder = try fresh(), file = folder.appendingPathComponent("minni.sqlite")
        let reader = try OtherProcess(database: file)
        try reader.run("BEGIN; SELECT count(*) FROM events")
        let store = try EventStore(directory: folder)
        store.writePatience = 1
        XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) { XCTAssertTrue("\($0)".contains("could not be cleared from the disk yet"), "\($0)") }
        XCTAssertEqual(EventStore.noticeSize(in: folder), 2)
        XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 0, "removed all the same")
        XCTAssertLessThan(try StoreConnection(file).logSize, StoreUpkeep.logCap + (16 << 20))
        let input = event("late", ts: ForgetLab.now + 5, text: "ordinary kettle", bundle: "dev.later")
        XCTAssertTrue(try store.insertCapturedEvent(input, content: captured(input)))
        XCTAssertTrue(try store.hasPendingForget())
        try reader.run("COMMIT")
        try waitUntilFinished(store)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:])
        XCTAssertNotNil(try store.event(id: "late"))
    }

    /// Another writer that does not let go keeps a Forget from its turn. It gives up after a while and says so, and what
    /// is not yet deleted is not shown.
    func testAForgetThatDoesNotGetItsTurnThrowsAndKeepsTheRowsHidden() throws {
        try makeTemplate()
        for (step, isHidden) in [("record", true), ("delete", true), ("merge", false), ("clear", false)] {
            let folder = try fresh(), store = try EventStore(directory: folder), other = try OtherProcess(database: folder.appendingPathComponent("minni.sqlite"))
            store.writePatience = 0.3
            store.deleteInShortTurns()
            var isHeld = false
            store.watching { if $0 == step, !isHeld { isHeld = true; do { try other.run("BEGIN IMMEDIATE") } catch { XCTFail("\(error)") } } }
            XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone"), step) { XCTAssertTrue("\($0)".contains("locked"), "\(step): \($0)") }
            XCTAssertTrue(isHeld, step)
            XCTAssertTrue(try store.hasPendingForget(), step)
            XCTAssertEqual(EventStore.finishingForget(in: folder), isHidden, step)
            if isHidden {
                XCTAssertThrowsError(try store.count("events"), step)
                XCTAssertThrowsError(try store.search("xqvgone", includeRaw: true), step)
                XCTAssertThrowsError(try EventStore(directory: folder).timeline(start: 0, end: .max, includeRaw: true), step)
            } else {
                XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 0, step)
                XCTAssertTrue(try store.search("xqvgone", includeRaw: true).isEmpty, step)
            }
            // When the other lets go, the store finishes it by itself.
            store.writePatience = 10
            try other.run("COMMIT")
            try waitUntilFinished(store)
            XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:], step)
            XCTAssertEqual(try ForgetLab.keptRows(folder.appendingPathComponent("minni.sqlite")), kept, step)
        }
    }

    /// Opening a store starts work in the background, and whoever opened it can ask for the same work at once. That is not
    /// someone else who is at it: the store is closed when the call returns, and the background work would end with it.
    func testFinishingIsNotLeftToTheStoresOwnBackgroundWork() throws {
        try makeTemplate()
        let folder = try fresh()
        XCTAssertTrue(try Helper(["forget", folder.path, "dev.ghxqvgone", "step", "merge", "1"]).finish().wasKilled)
        // Waits for its turn, and then keeps the background work in the middle of what it does.
        let other = try OtherProcess(database: folder.appendingPathComponent("minni.sqlite"), onSystemLibrary: true)
        do {
            let store = try EventStore(directory: folder)
            while !store.upkeep!.isWorkingInBackground { usleep(1_000) }
            try other.run("BEGIN IMMEDIATE")
            XCTAssertTrue(store.upkeep!.isWorkingInBackground && EventStore.clearingForget(in: folder), "it was too fast; nothing to test")
            let done = expectation(description: "finished")
            DispatchQueue.global().async {
                do { try store.finishForget(waiting: false) } catch { XCTFail("\(error)") }
                XCTAssertFalse(EventStore.clearingForget(in: folder), "it returned with the work undone")
                done.fulfill()
            }
            usleep(300_000)
            try other.run("COMMIT")
            wait(for: [done], timeout: 200)
        }
        XCTAssertEqual(EventStore.noticeSize(in: folder), 1)
        XCTAssertEqual(try ForgetLab.count(ForgetLab.needle, under: folder), [:])
    }

    /// Another process that is at it is left alone.
    func testFinishingIsLeftToAnotherProcessThatIsAtIt() throws {
        try makeTemplate()
        let folder = try fresh()
        XCTAssertTrue(try Helper(["forget", folder.path, "dev.ghxqvgone", "step", "merge", "1"]).finish().wasKilled)
        let held = open(folder.path + "/snapshot.lock", O_RDWR)
        XCTAssertEqual(fileLock(held, LOCK_EX), 0)
        let store = try EventStore(directory: folder)
        try store.finishForget(waiting: false)
        XCTAssertTrue(EventStore.clearingForget(in: folder))
        Darwin.close(held)
        try waitUntilFinished(store)
    }

    /// Before the request is recorded there is nothing to hide: the Forget did not start, and says so.
    func testAForgetThatCannotEvenBeRecordedChangesNothing() throws {
        try makeTemplate()
        let folder = try fresh(), store = try EventStore(directory: folder), other = try OtherProcess(database: folder.appendingPathComponent("minni.sqlite"))
        store.writePatience = 0.3
        try other.run("BEGIN IMMEDIATE")
        XCTAssertThrowsError(try store.forgetApp("dev.ghxqvgone")) { XCTAssertTrue("\($0)".contains("locked"), "\($0)") }
        XCTAssertFalse(try store.hasPendingForget())
        XCTAssertEqual(try store.capturedCount(app: "dev.ghxqvgone", start: 0, end: .max), 800)
        try other.run("COMMIT")
        store.writePatience = 10
        XCTAssertEqual(try store.forgetApp("dev.ghxqvgone"), 800)
    }

    /// Deleted text must not go through temporary files, whose blocks stay on the disk.
    func testForgetAndExpiryUseNoTemporaryFile() throws {
        try makeTemplate()
        let forget = try Helper(["forget", fresh().path, "dev.ghxqvgone"]).finish().numbers
        XCTAssertEqual(forget, [forget.first ?? 0, 0, 800])
        XCTAssertGreaterThan(forget[0], 100)
        let expire = try Helper(["expire", fresh().path, "\(ForgetLab.now + 31 * 86_400_000)"]).finish().numbers
        XCTAssertEqual(expire, [expire.first ?? 0, 0, 0])
        XCTAssertGreaterThan(expire[0], 100)
    }
}
