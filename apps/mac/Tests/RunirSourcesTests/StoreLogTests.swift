import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// What quitting leaves in the store's folder, and what the development snapshot does with a log.
@Suite(.limited) struct StoreLogTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    private func size(_ suffix: String, in folder: URL? = nil) -> Int {
        var info = stat()
        let path = (folder ?? sandbox.storeFolder).appendingPathComponent("activity.sqlite").path + suffix
        return lstat(path, &info) == 0 ? Int(info.st_size) : -1
    }

    /// Names, sizes and times of the files in a folder, nothing else.
    private func listing(_ folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            var info = stat()
            lstat(folder.appendingPathComponent(name).path, &info)
            result[name] = "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }
        return result
    }

    private let day = Date(timeIntervalSince1970: 0)..<Date(timeIntervalSince1970: 86_400)

    @Test func mergingTheLogEmptiesItAndLosesNothing() throws {
        let store = try sandbox.store()
        for index in 0..<20 { try store.ingest([record("r\(index)", at: Int64(1_000 + index), text: "word\(index)")]) }
        #expect(size("-wal") > 0, "records written since the store opened are in the log")
        #expect(store.mergeLog() == true)
        #expect(size("-wal") == 0)
        #expect(try store.count() == 20)
        // Still usable: a later write goes to a new log, and a merge empties that too.
        try store.ingest([record("later", at: 2_000)])
        #expect(size("-wal") > 0)
        #expect(store.mergeLog() && size("-wal") == 0)
        #expect(try store.count() == 21)
    }

    @Test func aReaderThatNeverLetsGoIsWaitedForNoLongerThanAsked() throws {
        let store = try sandbox.store()
        try store.ingest([record("a")])
        let started = Date()
        // A transaction another connection holds open keeps the log from being emptied.
        let reader = try SQLiteConnection(path: sandbox.storeFolder.appendingPathComponent("activity.sqlite").path, access: .readOnly, busyTimeoutMs: 0)
        try reader.execute("BEGIN")
        _ = try reader.integer("SELECT count(*) FROM records")
        #expect(store.mergeLog(patience: 0.3) == false)
        #expect(Date().timeIntervalSince(started) < 60, "it gave up by itself: the reader still holds on")
        try reader.execute("COMMIT")
        #expect(store.mergeLog(patience: 1) == true && size("-wal") == 0)
    }

    /// An app that is running: the log is not empty, and the snapshot reads what is only in it, leaving the
    /// store's file and its log as they were. The index may be touched by SQLite; here it is not even that.
    @Test func theSnapshotReadsAStoreWhoseLogIsNotEmpty() throws {
        let store = try sandbox.store()
        try store.ingest([record("only-in-the-log", at: 5_000, text: "invented")])
        #expect(size("-wal") > 0)
        let before = try listing(sandbox.storeFolder)
        let snapshot = try ActivityStore.timelineSnapshot(directory: sandbox.storeFolder, time: day)
        #expect(snapshot.records.map(\.sourceReference) == ["only-in-the-log"])
        let after = try listing(sandbox.storeFolder)
        #expect(after.filter { $0.key != "activity.sqlite-shm" } == before.filter { $0.key != "activity.sqlite-shm" })
        withExtendedLifetime(store) {}
    }

    /// What an abrupt end leaves: a log and no index. Nothing may be created, so the folder is the same afterwards.
    @Test func theSnapshotReadsALogWhoseIndexIsGoneAndCreatesNothing() throws {
        let store = try sandbox.store()
        try store.ingest([record("one", at: 1_000), record("two", at: 2_000)])
        let image = sandbox.root.appendingPathComponent("image", isDirectory: true)
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in ["activity.sqlite", "activity.sqlite-wal"] {
            try FileManager.default.copyItem(at: sandbox.storeFolder.appendingPathComponent(name), to: image.appendingPathComponent(name))
        }
        #expect(size("-wal", in: image) > 0)
        let before = try listing(image)
        let snapshot = try ActivityStore.timelineSnapshot(directory: image, time: day)
        #expect(Set(snapshot.records.map(\.sourceReference)) == ["one", "two"])
        let after = try listing(image)
        #expect(after == before, "\(after) vs \(before)")
        withExtendedLifetime(store) {}
    }

    @Test func aRestingStoreIsStillReadAsBefore() throws {
        do {
            let store = try sandbox.store()
            try store.ingest([record("a", at: 1_000)])
            #expect(store.mergeLog())
        }
        let before = try listing(sandbox.storeFolder)
        let snapshot = try ActivityStore.timelineSnapshot(directory: sandbox.storeFolder, time: day)
        #expect(snapshot.records.count == 1)
        #expect(try listing(sandbox.storeFolder) == before)
    }
}
