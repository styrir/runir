import Darwin
import Foundation
import Testing
import TestSupport
import CSQLite
@testable import RunirSources

/// Opening a store only to read it, while another opening or process may be writing it.
@Suite(.limited) struct ReadOnlyOpeningTests {
    private let files: StoreFileTests
    private var folder: URL { files.sandbox.storeFolder }

    init() throws { files = try StoreFileTests() }

    private func bytes(_ folder: URL, _ suffix: String = "") throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent("activity.sqlite" + suffix))
    }

    enum Left: CaseIterable { case logAndIndex, logOnly, mainFileOnly }

    @Test(arguments: Left.allCases) func readsWhatAWriterLeftAndChangesNeitherFileNorLog(_ left: Left) throws {
        let writer = try files.sandbox.store()
        try writer.ingest([record("a", text: "kept")])
        try writer.locked { try writer.database.execute("INSERT INTO erasures DEFAULT VALUES") }
        if left == .mainFileOnly { try #require(writer.mergeLog()) }
        // What a kill at this moment leaves.
        let image = files.sandbox.root.appendingPathComponent("image")
        try #require(clonefile(folder.path, image.path, 0) == 0)
        for suffix in left == .logAndIndex ? [] : left == .logOnly ? ["-shm"] : ["-shm", "-wal"] {
            try #require(unlink(image.appendingPathComponent("activity.sqlite" + suffix).path) == 0)
        }
        let file = try bytes(image), log = left == .mainFileOnly ? Data() : try bytes(image, "-wal")
        #expect(log.isEmpty == (left == .mainFileOnly))
        do {
            let store = try #require(try ActivityStore(forReading: image))
            #expect(try store.count() == 1)
            #expect(try store.search("kept").count == 1)
            #expect(store.erasureAtOpen == .waiting)
        }
        #expect(try bytes(image) == file)
        #expect(try bytes(image, "-wal") == log)
        // The files it made or used are still ones a writer accepts.
        #expect(try ActivityStore(directory: image).search("kept").count == 1)
    }

    @Test func aStoreIsOpenedOnceItAppears() throws {
        #expect(try ActivityStore(forReading: folder) == nil)
        #expect(access(folder.path, F_OK) != 0)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(try ActivityStore(forReading: folder) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        let writer = try files.sandbox.store()
        let store = try #require(try ActivityStore(forReading: folder))
        #expect(try store.count() == 0)
        try writer.ingest([record("a")])
        #expect(try store.count() == 1)
    }

    /// Every writing call goes through `locked` or at least through one of the store's connections. So this holds for
    /// calls that are added later too.
    @Test func noWritingCallSucceeds() throws {
        let writer = try files.sandbox.store(), read = VersionAdapter(position: 1, text: "kept")
        try writer.ingest(from: read)
        // A log that was copied into the file is one that even a read-only connection can empty.
        _ = try writer.locked { try writer.database.integer("PRAGMA wal_checkpoint(PASSIVE)") }
        let file = try bytes(folder), log = try bytes(folder, "-wal")
        try #require(!log.isEmpty)
        let store = try #require(try ActivityStore(forReading: folder))

        let connections = Mirror(reflecting: store).children.compactMap { $0.value as? SQLiteConnection }
        #expect(Set(connections.map(ObjectIdentifier.init)).count == 2)
        for connection in connections {
            let error = #expect(throws: ActivityStoreError.self) { try connection.execute("CREATE TABLE main.made(n)") }
            guard case .database(let code) = error else { Issue.record("SQLite did not refuse"); continue }
            #expect(code & 0xFF == SQLITE_READONLY)
        }
        #expect(throws: ActivityStoreError.readOnly) { try store.locked {} }
        // With nothing new to save, this would otherwise report success.
        #expect(throws: ActivityStoreError.readOnly) { try store.ingest(from: read) }

        #expect(throws: ActivityStoreError.readOnly) { try store.tryMergingLog() }
        // Quitting asks for this. It has nothing to merge, and nothing to wait for.
        let start = ContinuousClock.now
        #expect(!store.mergeLog(patience: 10))
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(try bytes(folder) == file)
        #expect(try bytes(folder, "-wal") == log)
        withExtendedLifetime(writer) {}
    }

    /// Refused without a connection: one would count as somebody having the old store open.
    @Test func aVersionOneStoreIsRefusedUntouched() throws {
        let old = try SchemaStepTwoTests()
        try old.makeOld()
        let before = try old.files.everything()
        #expect(throws: ActivityStoreError.upgradeRequired) { try ActivityStore(forReading: old.files.sandbox.storeFolder) }
        #expect(try old.files.everything() == before)
    }

    @Test func theVersionInTheLogDecides() throws {
        let next = StoreSchema.migrations + ["CREATE TABLE example(n)"], current = StoreSchema.migrations.count
        do { _ = try files.sandbox.store() }
        #expect(throws: ActivityStoreError.upgradeRequired) { try ActivityStore(reading: folder, migrations: next) }
        let newer = try ActivityStore(directory: folder, migrations: next)
        let image = files.sandbox.root.appendingPathComponent("image")
        try #require(clonefile(folder.path, image.path, 0) == 0)
        let file = try bytes(image)
        try #require(Int(file[63]) == current)
        #expect(throws: ActivityStoreError.newerSchema(found: current + 1, supported: current)) { try ActivityStore(forReading: image) }
        #expect(try ActivityStore(reading: image, migrations: next)?.schemaVersion == current + 1)
        #expect(try bytes(image) == file)
        withExtendedLifetime(newer) {}
    }
}
