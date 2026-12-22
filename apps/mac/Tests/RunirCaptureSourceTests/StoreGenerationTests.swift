import Foundation
@testable import MinniCore
@testable import RunirCaptureSource
import RunirSources
import Testing
import TestSupport

/// When it is not certain that the files show what was last saved, nothing is
/// read and, above all, nothing is taken for deleted.
@Suite(.limited) struct StoreGenerationTests {
    let sandbox: CaptureSandbox
    init() throws { sandbox = try CaptureSandbox() }

    /// A copy of the folder as a crash would leave it, with events that are only
    /// in the write-ahead log, already ingested.
    private func crashed() throws -> (folder: URL, adapter: CaptureSourceAdapter) {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("old", title: "One", text: "heron")
        try agent.insert("new", title: "Two", text: "walrus")
        let copy = sandbox.root.appendingPathComponent("crashed")
        try FileManager.default.copyItem(at: sandbox.folder, to: copy)
        let adapter = CaptureSourceAdapter(directory: copy)
        #expect(try sandbox.activity.ingest(from: adapter).inserted == 2)
        return (copy, adapter)
    }
    private static let damagedLog = CaptureReadError.uncertain("its log is damaged or incomplete")
    private func expectRefused(_ adapter: CaptureSourceAdapter, _ error: some Error & Equatable) throws {
        let before = try sandbox.activity.records()
        let report = try sandbox.activity.ingest(from: adapter)
        #expect(report.removed == 0 && report.inserted == 0 && report.failedInputs.count == 1)
        #expect(report.deletionCheckFailed == !before.isEmpty)
        #expect(try sandbox.activity.records() == before)
        let folder = try #require(try CaptureFolder(URL(fileURLWithPath: adapter.inputs()[0].id).deletingLastPathComponent()))
        #expect(throws: error) {
            try CaptureDatabase.reading(folder, generation: folder.generation()) { _ in }
        }
    }

    @Test(arguments: [0, 64, 32 + 4120, 32 + 4120 * 3])
    func aLogThatLostItsEndIsNotBelieved(_ length: UInt64) throws {
        let (folder, adapter) = try crashed()
        let log = try FileHandle(forWritingTo: folder.appendingPathComponent("minni.sqlite-wal"))
        #expect(try log.seekToEnd() > length)
        try log.truncate(atOffset: length)
        try log.close()
        try expectRefused(adapter, Self.damagedLog)

        // Once the agent has opened the store and written to it, what it found
        // there is what counts.
        let agent = try OtherProcess(database: folder.appendingPathComponent("minni.sqlite"))
        try agent.run("PRAGMA user_version=1")
        let report = try sandbox.activity.ingest(from: adapter)
        #expect(!report.deletionCheckFailed && report.failedInputs.isEmpty)
        let kept = try agent.run("SELECT count(*) FROM events")
        #expect(String(try sandbox.activity.count()) == kept)
    }

    private func flipByte(ofLogIn folder: URL, at position: (UInt64) -> UInt64) throws {
        let log = try FileHandle(forUpdating: folder.appendingPathComponent("minni.sqlite-wal"))
        let offset = position(try log.seekToEnd())
        try log.seek(toOffset: offset)
        let byte = try #require(try log.read(upToCount: 1)?.first)
        try log.seek(toOffset: offset)
        try log.write(contentsOf: Data([byte ^ 1]))
        try log.close()
    }

    /// The length and every header are right; only a page in the log is not.
    /// SQLite would stop before it and bring the deleted event back.
    @Test(arguments: [true, false]) func aDamagedLogDoesNotBringAForgottenEventBack(atTheEnd: Bool) throws {
        sandbox.quit()
        do {
            let agent = try OtherProcess(database: sandbox.database)
            try agent.insert("kept", title: "One", text: "heron")
            try agent.insert("gone", title: "Two", text: "walrus")
        }
        let agent = try OtherProcess(database: sandbox.database)
        try agent.run("DELETE FROM events WHERE id='gone'")
        let copy = sandbox.root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: sandbox.folder, to: copy)
        try flipByte(ofLogIn: copy) { atTheEnd ? $0 - 1 : 32 + 24 + 100 }

        let changed = try CaptureSandbox.changes(in: copy) {
            try expectRefused(CaptureSourceAdapter(directory: copy), Self.damagedLog)
        }
        #expect(changed.isEmpty)
        #expect(try sandbox.activity.search("walrus").isEmpty)
        // The undamaged one is read as it should be.
        #expect(try sandbox.ingest().inserted == 1)
        #expect(try sandbox.activity.search("walrus").isEmpty)
    }

    @Test func aDamagedLogDoesNotRemoveWhatIsStored() throws {
        let (folder, adapter) = try crashed()
        try flipByte(ofLogIn: folder) { $0 - 1 }
        try expectRefused(adapter, Self.damagedLog)
    }

    /// All of the log is in the database, and its index says it was started over.
    /// A reader of a copy would still go by the old log, if that is there.
    @Test(arguments: [false, true]) func anOldLogIsBelievedOnlyIfWhole(isDamaged: Bool) throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        for index in 0..<5 { try agent.insert("e\(index)", title: "\(index)") }
        try agent.run("DELETE FROM events WHERE id='e0'")
        let oldLog = try Data(contentsOf: URL(fileURLWithPath: sandbox.database.path + "-wal"))
        try agent.run("PRAGMA wal_checkpoint(TRUNCATE)")
        let copy = sandbox.root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: sandbox.folder, to: copy)
        try oldLog.write(to: copy.appendingPathComponent("minni.sqlite-wal"))
        #expect(try savedPages(copy) == 0)
        if isDamaged { try flipByte(ofLogIn: copy) { $0 / 2 } }

        let adapter = CaptureSourceAdapter(directory: copy)
        if isDamaged {
            try expectRefused(adapter, Self.damagedLog)
        } else {
            #expect(try sandbox.activity.ingest(from: adapter).inserted == 4)
        }
    }

    /// The log was started over for something that was then given up. What that
    /// left behind was never saved and need not be whole.
    @Test func whatWasGivenUpInANewLogDoesNotMatter() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        for index in 0..<5 { try agent.insert("e\(index)", title: "\(index)") }
        try agent.run("PRAGMA wal_checkpoint(PASSIVE)")
        try agent.run("PRAGMA cache_size=10; PRAGMA cache_spill=1; BEGIN")
        for index in 0..<50 { try agent.insert("unsaved-\(index)", title: "\(index)", text: String(repeating: "word\(index) ", count: 5_000)) }
        let copy = sandbox.root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: sandbox.folder, to: copy)
        #expect(try savedPages(copy) == 0)
        try flipByte(ofLogIn: copy) { _ in 32 + 24 + 100 }
        #expect(try sandbox.activity.ingest(from: CaptureSourceAdapter(directory: copy)).inserted == 5)
    }
    private func savedPages(_ folder: URL) throws -> Int {
        try Data(contentsOf: folder.appendingPathComponent("minni.sqlite-shm"))[16..<20].reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    /// Frames after the last commit are normal while something is being saved.
    @Test func anUnfinishedSaveInTheLogIsNotDamage() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("saved")
        let log = sandbox.database.path + "-wal"
        let before = try FileManager.default.attributesOfItem(atPath: log)[.size] as? Int ?? 0
        // More than fits in memory, so SQLite writes it out before the commit.
        try agent.run("PRAGMA cache_size=10; PRAGMA cache_spill=1; BEGIN")
        for index in 0..<50 { try agent.insert("unsaved-\(index)", title: "\(index)", text: String(repeating: "word\(index) ", count: 5_000)) }
        #expect(try FileManager.default.attributesOfItem(atPath: log)[.size] as? Int ?? 0 > before)
        #expect(try sandbox.ingest().inserted == 1)
        let copy = sandbox.root.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: sandbox.folder, to: copy)
        let fresh = try ActivityStore(directory: sandbox.root.appendingPathComponent("fresh"))
        #expect(try fresh.ingest(from: CaptureSourceAdapter(directory: copy)).inserted == 1)
    }

    /// After a power cut the index can be anything. The log alone cannot show
    /// that whole saves are missing from its end.
    @Test(arguments: [0..<96, 12..<13, 40..<41]) func aLogWhoseIndexIsUnusableIsNotBelieved(_ damage: Range<Int>) throws {
        let (folder, adapter) = try crashed()
        let index = folder.appendingPathComponent("minni.sqlite-shm"), log = folder.appendingPathComponent("minni.sqlite-wal")
        // Where the last save but one ends.
        let pages = try Data(contentsOf: log), page = 24 + 4096
        let saves = stride(from: 32, to: pages.count, by: page).filter { pages[$0 + 4..<$0 + 8].contains { $0 != 0 } }
        #expect(saves.count > 1)
        let file = try FileHandle(forWritingTo: log)
        try file.truncate(atOffset: UInt64(saves[saves.count - 2] + page))
        try file.close()
        var bytes = try Data(contentsOf: index)
        for offset in damage { bytes[offset] = ~bytes[offset]; if offset < 48, damage.count == 1 { bytes[offset + 48] = bytes[offset] } }
        try bytes.write(to: index)
        try expectRefused(adapter, CaptureSourceError.needsCaptureAgent)
    }

    @Test func aLogWithoutItsIndexIsNotBelieved() throws {
        let (folder, adapter) = try crashed()
        try FileManager.default.removeItem(at: folder.appendingPathComponent("minni.sqlite-shm"))
        let changed = try CaptureSandbox.changes(in: folder) { try expectRefused(adapter, CaptureSourceError.needsCaptureAgent) }
        #expect(changed.isEmpty)
    }

    @Test func aMissingLogIsNotTakenForAnEmptyOne() throws {
        let (folder, adapter) = try crashed()
        try FileManager.default.removeItem(at: folder.appendingPathComponent("minni.sqlite-wal"))
        try expectRefused(adapter, CaptureReadError.uncertain("its log is gone but the log's index is not"))
    }

    /// The link's target has a log the link does not, so the database file alone
    /// would show an event that was already forgotten.
    @Test(arguments: [true, false]) func aLinkToTheDatabaseIsRefused(symbolic: Bool) throws {
        try sandbox.capture("gone", text: "walrus")
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.run("DELETE FROM events WHERE id='gone'")
        let alias = sandbox.root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: true)
        for name in ["config.json", "store.lock"] {
            try FileManager.default.copyItem(at: sandbox.folder.appendingPathComponent(name), to: alias.appendingPathComponent(name))
        }
        let link = alias.appendingPathComponent("minni.sqlite")
        if symbolic {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sandbox.database)
        } else {
            try FileManager.default.linkItem(at: sandbox.database, to: link)
        }
        try expectRefused(CaptureSourceAdapter(directory: alias), CaptureReadError.uncertain("one of its files is a link or has another name"))
        #expect(try sandbox.activity.search("walrus").isEmpty)
    }

    /// A link to the whole folder is not ambiguous: the files are all there.
    @Test func aLinkToTheFolderIsTheSameStore() throws {
        try sandbox.capture("note")
        try sandbox.ingest()
        let alias = sandbox.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sandbox.folder)
        #expect(try sandbox.activity.ingest(from: CaptureSourceAdapter(directory: alias)) == IngestReport())
    }

    @Test func notBeingAllowedToLookIsNotAbsence() throws {
        try sandbox.capture("note")
        try sandbox.ingest()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sandbox.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sandbox.folder.path) }
        let report = try sandbox.ingest()
        #expect(report.deletionCheckFailed && report.failedInputs.count == 1 && report.removed == 0)
    }

    /// Each restore brings new files. For each store one `-shm` is kept open here
    /// and one by `ReadOnlyStore`.
    @Test func restoringAgainAndAgainKeepsNoMoreFilesOpen() throws {
        try sandbox.ingest()
        func open() -> Int { openFiles().filter { $0.path.hasPrefix(sandbox.folder.path) }.count }
        for _ in 0..<5 {
            for suffix in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: sandbox.database.path + suffix) }
            _ = try sandbox.store()
            try sandbox.ingest()
            #expect(open() == 2)
        }
    }
    // MARK: Files that are no files

    /// Opening a named pipe for reading waits until someone writes to it.
    @Test(arguments: ["store.lock", "config.json", "minni.sqlite", "minni.sqlite-wal", "minni.sqlite-shm", "perf.log"])
    func aNamedPipeHoldsUpNothing(_ name: String) throws {
        try sandbox.capture("note", text: "heron")
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 1]))
        #expect(try sandbox.ingest().inserted == 2)
        let path = sandbox.folder.path + "/" + name
        try FileManager.default.removeItem(atPath: path)
        #expect(mkfifo(path, 0o600) == 0)

        final class Outcome: @unchecked Sendable { var report: Result<IngestReport, any Error>? }
        let outcome = Outcome(), done = DispatchSemaphore(value: 0), activity = sandbox.activity, adapter = sandbox.adapter
        Thread.detachNewThread {
            outcome.report = Result { try activity.ingest(from: adapter) }
            done.signal()
        }
        if done.wait(timeout: .now() + 30) == .timedOut {
            Issue.record("the ingest is waiting for the pipe")
            // Opening the other end lets it go on, so the test can end.
            while done.wait(timeout: .now() + 0.1) == .timedOut { let end = open(path, O_WRONLY | O_NONBLOCK); if end >= 0 { close(end) } }
            return
        }
        let report = try #require(try outcome.report?.get())
        #expect(report.removed == 0 && report.failedInputs.count == 1)
        #expect(try sandbox.activity.search("heron").count == 1)
    }

    // MARK: Restoring a snapshot

    /// A restore has to wait until the store has removed what the pass named.
    @Test func noSnapshotIsRestoredDuringTheDeletionCheck() throws {
        try sandbox.capture("note")
        try sandbox.ingest()
        var refused = false
        try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, afterPage: {
            refused = (try? StoreLease(directory: sandbox.folder, exclusive: true)) == nil
        }))
        #expect(refused)
        _ = try StoreLease(directory: sandbox.folder, exclusive: true)
    }

    @Test func nothingIsReadDuringARestore() throws {
        try sandbox.capture("note")
        try sandbox.ingest()
        do {
            let restore = try StoreLease(directory: sandbox.folder, exclusive: true)
            defer { withExtendedLifetime(restore) {} }
            try expectRefused(sandbox.adapter, CaptureReadError.restoring)
        }
        #expect(try sandbox.ingest() == IngestReport())
        // And reading does not stay in the way of the next one.
        _ = try StoreLease(directory: sandbox.folder, exclusive: true)
    }

    @Test func aMissingLockFileIsNotMade() throws {
        sandbox.quit()
        let lock = sandbox.folder.appendingPathComponent("store.lock")
        try FileManager.default.removeItem(at: lock)
        #expect(try sandbox.ingest().failedInputs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: lock.path))
    }

    @Test func aRestoredStoreIsReadFromTheBeginning() throws {
        try sandbox.capture("kept", title: "One", text: "heron")
        sandbox.quit()
        let snapshot = sandbox.root.appendingPathComponent("snapshot.sqlite")
        try FileManager.default.copyItem(at: sandbox.database, to: snapshot)
        try sandbox.capture("later", title: "Two", text: "walrus")
        try sandbox.ingest()

        for suffix in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: sandbox.database.path + suffix) }
        try FileManager.default.moveItem(at: snapshot, to: sandbox.database)
        let report = try sandbox.ingest()
        #expect(report.removed == 1 && report.unchanged == 1 && report.failedInputs.isEmpty)
        #expect(try sandbox.events() == ["kept"])
    }

    /// Each page alone is answered, but by different stores: neither says that
    /// both the first and the last event are gone.
    @Test func aStoreRestoredBetweenTwoPagesRemovesNothing() throws {
        try sandbox.store().importBatch { for index in 10_000..<15_001 { try sandbox.importEvent("id-\(index)") } }
        #expect(try sandbox.ingest().inserted == 5_001)
        // One store has only the last event, the other only the first.
        let other = sandbox.root.appendingPathComponent("other.sqlite")
        try FileManager.default.copyItem(at: sandbox.database, to: other)
        do { try OtherProcess(database: other).run("DELETE FROM events WHERE id<>'id-10000'") }
        do { try OtherProcess(database: sandbox.database).run("DELETE FROM events WHERE id<>'id-15000'") }
        try sandbox.allow { $0.setDecision(bundleID: "example.old", name: "Old", .deny, source: .settings, now: 2) }

        var pages = 0
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, afterPage: {
            pages += 1
            guard pages == 1 else { return }
            for suffix in ["", "-wal", "-shm"] { try FileManager.default.removeItem(atPath: sandbox.database.path + suffix) }
            try FileManager.default.moveItem(at: other, to: sandbox.database)
        }))
        // That pass is given up. The next one sees a single store.
        #expect(report.refusals == [CaptureSourceError.changed.description])
        #expect(report.removed == 5_000 && !report.deletionCheckFailed)
        #expect(try sandbox.events() == ["id-10000"])
    }

    /// The read is done again on the new file, which is not the one listed.
    @Test func aStoreReplacedDuringAReadIsNotUsed() throws {
        sandbox.quit()
        let folder = try #require(try CaptureFolder(sandbox.folder))
        var runs = 0
        #expect(throws: CaptureSourceError.changed) {
            try CaptureDatabase.reading(folder, generation: folder.generation()) { _ in
                runs += 1
                let other = sandbox.root.appendingPathComponent("other.sqlite")
                try FileManager.default.copyItem(at: sandbox.database, to: other)
                #expect(rename(other.path, sandbox.database.path) == 0)
            }
        }
        #expect(runs == 1)
    }
}

/// What holds for the whole store is said once, and not found out app by app.
@Suite(.limited) struct RefusalTests {
    @Test func aRefusalOfTheStoreIsNotRepeatedForEachApp() throws {
        let sandbox = try CaptureSandbox()
        for index in 0..<20 { try sandbox.importEvent("e\(index)", bundle: "example.app\(index)") }
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 1]))
        sandbox.quit()
        var tries = 0
        let restore = Box<StoreLease>()
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: {
            tries += 1
            if tries == 1 { restore.value = try StoreLease(directory: sandbox.folder, exclusive: true) }
        }))
        // Once for all the apps, and once for the log, which is read.
        #expect(tries == 2 && report.failedInputs.count == 20 && report.inserted == 1)
        #expect(report.refusals == ["The capture store is being restored"])
    }
    private final class Box<Value> { var value: Value? }
}
