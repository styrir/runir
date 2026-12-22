import Foundation
@testable import MinniCore
@testable import RunirCaptureSource
import RunirSources
import Testing
import TestSupport

/// Reading must leave the capture folder exactly as it was: every file's bytes
/// and modification time, and no file added or removed.
@Suite(.limited) struct ReadOnlyTests {
    let sandbox: CaptureSandbox
    init() throws {
        sandbox = try CaptureSandbox()
        for index in 0..<50 { try sandbox.capture("e\(index)", title: "Window \(index)") }
        try sandbox.log(CaptureSandbox.line(100, [.insertedKeyframe: 2]), CaptureSandbox.line(101, [.stopped: 2]))
    }

    private func expectUntouched(_ folder: URL, inserted: Int = 52) throws {
        let changed = try CaptureSandbox.changes(in: folder) {
            let adapter = CaptureSourceAdapter(directory: folder)
            let first = try sandbox.activity.ingest(from: adapter)
            #expect(first.inserted == inserted && first.failedInputs.isEmpty && !first.deletionCheckFailed)
            #expect(try sandbox.activity.ingest(from: adapter) == IngestReport())
        }
        #expect(changed.isEmpty)
    }

    @Test func whileTheAgentIsRunning() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        // This event is only in the write-ahead log.
        try agent.insert("in-the-log", text: "walrus")
        try expectUntouched(sandbox.folder, inserted: 53)
        #expect(try sandbox.activity.search("walrus").count == 1)
        // It can still write, and what it writes is seen.
        try agent.run("DELETE FROM events WHERE id='in-the-log'")
        #expect(try sandbox.ingest().removed == 1)
        #expect(try sandbox.activity.search("walrus").isEmpty)
    }

    @Test func afterTheAgentHasQuit() throws {
        sandbox.quit()
        try expectUntouched(sandbox.folder)
    }

    /// A copy taken while the agent is running is what a crash leaves behind.
    @Test func afterTheAgentHasCrashed() throws {
        let crashed = sandbox.root.appendingPathComponent("crashed")
        try FileManager.default.copyItem(at: sandbox.folder, to: crashed)
        let log = try FileManager.default.attributesOfItem(atPath: crashed.path + "/minni.sqlite-wal")
        #expect((log[.size] as? Int ?? 0) > 0)
        sandbox.quit()
        try expectUntouched(crashed)
    }

    /// As after restoring a snapshot: the database has no files beside it, and
    /// reading must not create them.
    @Test func withNoSideFiles() throws {
        sandbox.quit()
        for suffix in ["-wal", "-shm"] { try FileManager.default.removeItem(atPath: sandbox.database.path + suffix) }
        try expectUntouched(sandbox.folder)
    }

    @Test func whatIsNotSavedYetIsNotRead() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.run("BEGIN")
        try agent.insert("unsaved")
        #expect(try sandbox.ingest().inserted == 52)
        try agent.run("COMMIT")
        #expect(try sandbox.ingest().inserted == 1)
    }

    @Test func theAgentCanWriteAndCheckpointAroundARead() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("first")
        let folder = try #require(try CaptureFolder(sandbox.folder))
        try CaptureDatabase.reading(folder, generation: folder.generation()) { database in
            try agent.insert("second")
            // A read only holds up emptying the log, and only until it ends.
            #expect(try agent.run("PRAGMA wal_checkpoint(TRUNCATE)").hasPrefix("1|"))
            var seen = 0
            try database.query("SELECT count(*) FROM events WHERE id IN ('first','second')") { seen = Int($0.integer(0)); return true }
            #expect(seen == 1)
        }
        #expect(try agent.run("PRAGMA wal_checkpoint(TRUNCATE)").hasPrefix("0|"))
        #expect(try sandbox.ingest().inserted == 54)
    }

    @Test(arguments: [false, true])
    func anIdleWriterLeavesEveryFileUntouched(afterForget: Bool) throws {
        let store = try sandbox.store()
        if afterForget { try store.forgetApp("example.editor") }
        try sandbox.capture("last")
        let changed = try CaptureSandbox.changes(in: sandbox.folder) {
            // Leave the last commit unread across several recovery checks.
            Thread.sleep(forTimeInterval: 3.25)
        }
        #expect(changed.isEmpty)
    }

    /// The reading waits a few seconds for the store to close, then says so.
    @Test func aProcessThatWritesTheStoreCannotIngestIt() throws {
        try sandbox.capture("more")
        let changed = try CaptureSandbox.changes(in: sandbox.folder) {
            #expect(throws: SourceRefusal(reason: CaptureReadError.openForWriting.description, reach: .source)) {
                try sandbox.activity.ingest(from: sandbox.adapter)
            }
        }
        #expect(changed.isEmpty)
        #expect(try sandbox.store().count("events") == 51)
        #expect(try sandbox.activity.count() == 0)

        // The same if it opens the store during the ingest: that batch is lost.
        sandbox.quit()
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: { _ = try sandbox.store() }))
        #expect(report.inserted == 2 && report.failedInputs.count == 1)
    }
}

/// The same for a capture folder in any state a crash, a cut-off copy or a
/// clean-up can leave. SQLite's own read-only open deletes the log beside an
/// empty database, and creates the index and the log if they are missing.
@Suite(.limited) struct DamagedFolderTests {
    enum Damage: String, CaseIterable, Sendable {
        case emptyDatabase, emptyDatabaseNoIndex, shortDatabase, shortDatabaseNoIndex, lessThanAPage
        case noIndex, noLog, emptyLog, cutLog, damagedLog, unusableIndex
        case noDatabase, noSettings, noLock, none

        func apply(to folder: URL) throws {
            func cut(_ name: String, to length: UInt64) throws {
                let file = try FileHandle(forWritingTo: folder.appendingPathComponent(name))
                try file.truncate(atOffset: length)
                try file.close()
            }
            func flip(_ name: String, _ offset: UInt64) throws {
                let file = try FileHandle(forUpdating: folder.appendingPathComponent(name))
                try file.seek(toOffset: offset)
                let byte = try file.read(upToCount: 1)!.first!
                try file.seek(toOffset: offset)
                try file.write(contentsOf: Data([~byte]))
                try file.close()
            }
            func remove(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            switch self {
            case .emptyDatabase: try cut("minni.sqlite", to: 0)
            case .emptyDatabaseNoIndex: try cut("minni.sqlite", to: 0); try remove("minni.sqlite-shm")
            case .shortDatabase: try cut("minni.sqlite", to: 100)
            case .shortDatabaseNoIndex: try cut("minni.sqlite", to: 100); try remove("minni.sqlite-shm")
            case .lessThanAPage: try cut("minni.sqlite", to: 4095)
            case .noIndex: try remove("minni.sqlite-shm")
            case .noLog: try remove("minni.sqlite-wal")
            case .emptyLog: try cut("minni.sqlite-wal", to: 0)
            case .cutLog: try cut("minni.sqlite-wal", to: 32 + 4120 * 2)
            case .damagedLog: try flip("minni.sqlite-wal", 32 + 24 + 100)
            case .unusableIndex: try flip("minni.sqlite-shm", 12)
            case .noDatabase: try remove("minni.sqlite")
            case .noSettings: try remove("config.json")
            case .noLock: try remove("store.lock")
            case .none: break
            }
        }
        /// In these nothing is lost, so the store is read.
        var isReadable: Bool { self == .none || self == .noLock }
    }

    /// `held`: whether the activity store has the events already, so that the
    /// ingest also looks for deleted ones.
    @Test(arguments: Damage.allCases, [false, true])
    func anIngestLeavesEveryFileAsItWas(_ damage: Damage, held: Bool) throws {
        let sandbox = try CaptureSandbox()
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 1]))
        sandbox.quit()
        // As a crash leaves it: the events are only in the log.
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("one", title: "One", text: "heron")
        try agent.insert("two", title: "Two", text: "walrus")
        let folder = sandbox.root.appendingPathComponent("damaged")
        try FileManager.default.copyItem(at: sandbox.folder, to: folder)
        let adapter = CaptureSourceAdapter(directory: folder)
        if held { #expect(try sandbox.activity.ingest(from: adapter).inserted == 3) }
        try damage.apply(to: folder)
        let log = folder.appendingPathComponent("minni.sqlite-wal"), bytes = try? Data(contentsOf: log)

        var reports: [IngestReport] = []
        let changed = try CaptureSandbox.changes(in: folder) {
            for _ in 0..<2 { reports.append(try sandbox.activity.ingest(from: adapter)) }
        }
        #expect(changed.isEmpty)
        #expect((try? Data(contentsOf: log)) == bytes)

        #expect(reports.allSatisfy { $0.removed == 0 })
        let events = try sandbox.events()
        #expect(events == (held || damage.isReadable ? ["one", "two"] : []))
        if !damage.isReadable && damage != .noDatabase { #expect(reports.allSatisfy { $0.failedInputs.count == 1 }) }
    }

    /// Only `ReadOnlyStore` opens the store. What else the adapter opens it opens
    /// for reading, and it has no call that makes, changes or removes a file.
    @Test func theAdapterHasNoOtherWayToTheFiles() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/RunirCaptureSource")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(files.count >= 8)
        let forbidden = [
            "sqlite3_open", "sqlite3_exec", "checkpoint", "EventStore(", "StoreLease(", "loadConfig", "updateConfig", "prepare(dir",
            "O_WRONLY", "O_RDWR", "O_CREAT", "O_TRUNC", "O_APPEND", "FileHandle", ".write(", "createFile", "createDirectory", "removeItem",
            "moveItem", "copyItem", "replaceItem", "setAttributes", "unlink(", "rename(", "truncate(", "chmod(", "mkdir(", "utimes("
        ]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for call in forbidden where text.contains(call) { Issue.record("\(file.lastPathComponent) has \(call)") }
        }
    }
}
