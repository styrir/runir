import CryptoKit
import Darwin
import FileLayerSupport
import Foundation
import os
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited, .serialized) struct SchemaStepTwoTests {
    let files: StoreFileTests
    private var folder: URL { files.sandbox.storeFolder }
    private let oldSteps = [StoreSchema.migrations[0]]

    init() throws { files = try StoreFileTests() }

    /// What a read by an older build leaves. Today's also keeps coverage, for which version 1 has no table.
    private func readOld(_ store: ActivityStore, to position: Int, text: String) throws {
        try store.ingest([record("x", source: "versions", text: text)])
        try store.locked {
            try store.database.execute("INSERT OR REPLACE INTO cursors(source, input_id, position, revision) VALUES('versions', 'only', \(position), 1)")
        }
    }

    func makeOld(keeping locks: Int = 0) throws {
        do {
            let store = try ActivityStore(directory: folder, migrations: oldSteps)
            try readOld(store, to: 42, text: "orchard")
            try store.assignProject(Project(id: "garden", name: "Garden"), toWorkingFolder: "/work/one")
            try store.ingest([record("gone", source: "draft", folder: nil)])
            try #require(store.forget(.source("draft")).erased)
        }
        for name in StoreLock.Name.allCases.dropFirst(locks) {
            try #require(unlink(folder.appendingPathComponent(name.rawValue).path) == 0)
        }
    }

    private func checkKept(_ store: ActivityStore) throws {
        #expect(try store.schemaVersion == 2)
        #expect(try store.cursor(of: "versions", inputID: "only")?.position == 42)
        #expect(try store.search("orchard").first?.project?.projectID == "garden")
        try store.ingest([record("added")])
        try ProjectResolver.attribute(in: store)
        #expect(try store.record(id: record("added").id)?.project?.rule == .owner)
        #expect(try store.ingest([record("gone", source: "draft", folder: nil)]).forgotten == 1)
    }

    @Test func frozenBaselineAndOnlyTheCoverageTable() throws {
        let hash = SHA256.hash(data: Data(oldSteps[0].utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(hash == "e7f758ebdc4469af9537b09b0530eea97d6c35b1a597e07bfa246e60662fd9bf")
        #expect(StoreSchema.applicationID == 0x526E_E7F7)
        try #require(StoreSchema.migrations.count == 2)
        func schema(_ store: ActivityStore) throws -> Set<String> {
            try store.reading { db in
                Set(try db.query("SELECT type, name, sql FROM sqlite_schema") {
                    "\($0.text(0)!) \($0.text(1)!) \($0.text(2) ?? "")"
                })
            }
        }
        let before = try schema(ActivityStore(directory: folder, migrations: oldSteps))
        let store = try files.sandbox.store()
        let after = try schema(store)
        let additions = after.subtracting(before)
        #expect(before.isSubset(of: after))
        #expect(additions.count == 1 && additions.first?.hasPrefix("table coverage ") == true)
        let columns = try store.reading { db in try db.query("PRAGMA table_info(coverage)") { $0.text(1)! } }
        #expect(columns == ["source", "newest_unread_change_ms", "files_left", "unreadable_files",
                            "first_unreadable_creation_ms", "last_unreadable_change_ms"])
        try store.ingest([record("one")])
        try store.locked { try store.database.execute("INSERT INTO coverage VALUES('alpha',100,1,2,20,90)") }
        try #require(store.forget(.source("alpha")).erased)
        let rows = try store.reading { db in try db.query("SELECT * FROM coverage") { row in
            (0..<6).map { row.text(Int32($0)) }
        } }
        #expect(rows.isEmpty || rows == [["alpha", "100", "1", "2", "20", "90"]])
    }

    @Test func aFailedLockFlushLeavesTheOldStoreUsable() async throws {
        try makeOld(keeping: 1)
        setenv("RUNIR_FLUSH_STORE", folder.path, 1)
        defer { unsetenv("RUNIR_FLUSH_STORE") }
        await #expect(processExitsWith: .success) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_FLUSH_STORE"]!)
            let flushed = OSAllocatedUnfairLock(initialState: Set<String>())
            try OpeningLock.$fullSync.withValue({ fd in
                guard let path = openFiles().first(where: { $0.descriptor == fd })?.path else { return -1 }
                if path == folder.path { return fcntl(-1, F_FULLFSYNC) }
                let result = fcntl(fd, F_FULLFSYNC)
                if result == 0 { _ = flushed.withLock { $0.insert((path as NSString).lastPathComponent) } }
                return result
            }) {
                do { _ = try ActivityStore(forReader: folder) }
                catch ActivityStoreError.lockSyncFailed where flushed.withLock({ $0 }) == ["activity.reader", "activity.writer", "activity.window"] {
                    return
                }
                throw CocoaError(.fileWriteUnknown)
            }
        }
        _ = try VersionOneOpening(folder)
        try checkKept(files.sandbox.store())
    }

    @Test(arguments: 0...3) func resumesFromEachLockCreation(keeping: Int) throws {
        try makeOld(keeping: keeping)
        var existing: [String: ino_t] = [:]
        for name in StoreLock.Name.allCases.prefix(keeping) {
            var info = stat()
            let path = folder.appendingPathComponent(name.rawValue).path
            try #require(lstat(path, &info) == 0)
            existing[path] = info.st_ino
        }
        let store = try files.sandbox.store()
        for name in StoreLock.Name.allCases {
            var info = stat()
            let path = folder.appendingPathComponent(name.rawValue).path
            try #require(lstat(path, &info) == 0)
            #expect(info.st_size == 0 && info.st_mode & 0o777 == 0o600)
            if let inode = existing[path] { #expect(info.st_ino == inode) }
        }
        // Look at a clone before the upgrader closes. Close itself would merge the log.
        let copy = files.sandbox.root.appendingPathComponent("merged")
        try #require(clonefile(folder.path, copy.path, 0) == 0)
        #expect(throws: VersionOneOpening.Refusal.header) { try VersionOneOpening(copy) }
        try checkKept(store)
    }

    @Test(arguments: [false, true])
    func readerUpgradesOnlyAfterTheWindowSettlesItsMark(markWhileWaiting: Bool) async throws {
        try makeOld()
        let directory = folder, window = try StoreWindow(directory: folder)
        let mark = directory.appendingPathComponent(OwnerMark.name)
        let bytes = try OwnerChange(.turn, confirmedMs: 1).bytes
        if !markWhileWaiting { try bytes.write(to: mark) }

        // An existing mark must stop the reader before it waits. A mark
        // arriving while it waits must stop it inside the gate.
        let held = try StoreLock(.writer, in: directory.path)
        try held.acquire()
        let waiting = AsyncStream<Void>.makeStream()
        let upgrade = Task.detached {
            defer { waiting.continuation.finish() }
            return try StoreLock.$onContention.withValue({ waiting.continuation.yield(()) }) {
                try ActivityStore(forReader: directory)
            }
        }
        var events = waiting.stream.makeAsyncIterator()
        let blocked = await events.next() != nil
        #expect(blocked == markWhileWaiting)
        do {
            defer { held.release() }
            if markWhileWaiting { try bytes.write(to: mark) }
        }
        await #expect(throws: ActivityStoreError.turnTaken) { try await upgrade.value }
        #expect(try Data(contentsOf: mark) == bytes)
        _ = try VersionOneOpening(directory)
        #expect(try window.settle() == .nothing)

        let reader = try ActivityStore(forReader: directory)
        #expect(try reader.schemaVersion == 2)
        #expect(throws: ActivityStoreError.turnTaken) { try reader.ingest([record("too early")]) }
        try reader.beginPass()
        #expect(try reader.locked { try reader.database.integer("PRAGMA synchronous") } == 1)
        try checkKept(reader)
    }

    @Test func fullSyncIsLimitedToTheUpgrade() throws {
        try makeOld()
        var steps = StoreSchema.migrations
        // Record the actual writer settings inside the migration transaction, before the connection is reused.
        steps[1] += """

            CREATE TEMP TABLE upgrade_sync AS
            SELECT synchronous, fullfsync FROM pragma_synchronous, pragma_fullfsync;
            """
        let store = try ActivityStore(directory: folder, migrations: steps)
        try store.locked {
            let during = try store.database.query("SELECT * FROM upgrade_sync") { [$0.integer(0), $0.integer(1)] }
            #expect(during == [[2, 1]])
            #expect(try store.database.integer("PRAGMA fullfsync") == 0)
        }
    }

    @Test func upgradingForATurnKeepsFullSynchronous() async throws {
        try makeOld()
        let window = try StoreWindow(directory: folder)
        try await window.turn(.turn, confirmedMs: 1) { store async throws -> Void in
            #expect(try store.schemaVersion == 2)
            #expect(try store.locked { try store.database.integer("PRAGMA synchronous") } == 2)
        }
    }

    @Test func upgradeWaitsOffMainUntilTheWriterIsFree() async throws {
        try makeOld(keeping: 3)
        let directory = folder
        let held = try StoreLock(.writer, in: directory.path)
        try held.acquire()
        let waiting = AsyncStream<Void>.makeStream()
        let upgrade = Task.detached {
            defer { waiting.continuation.finish() }
            return try StoreLock.$onContention.withValue({ waiting.continuation.yield(()) }) {
                try ActivityStore(directory: directory)
            }
        }
        var events = waiting.stream.makeAsyncIterator()
        let blocked = await events.next() != nil
        // The main actor answers before the writer is released.
        await MainActor.run { #expect(blocked) }
        held.release()
        try checkKept(await upgrade.value)
    }

    @Test func aLocalOldOpeningCannotLoseItsSQLiteLocks() throws {
        let first = try ActivityStore(directory: folder, migrations: oldSteps)
        defer { withExtendedLifetime(first) {} }
        let error = #expect(throws: ActivityStoreError.self) { try files.sandbox.store() }
        #expect(error?.description.contains("Close the other Rúnir") == true)
        #expect(try first.schemaVersion == 1)
    }

    private static func holdOldStore() async {
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_SCHEMA_OLD"]!)
            let peer = try Peer(folder, child: true)
            let old = try VersionOneOpening(folder)
            try withExtendedLifetime(old) {
                try peer.send(getpid())
                try peer.receive()
            }
        }
    }

    @Test(arguments: [0, 1, 3]) func idleAndStoppedOldOpenersRefuseWithoutChangesUntilKilled(locks: Int) async throws {
        try makeOld(keeping: locks)
        let peer = try Peer(folder)
        setenv("RUNIR_SCHEMA_OLD", folder.path, 1)
        defer { unsetenv("RUNIR_SCHEMA_OLD") }
        async let child: Void = Self.holdOldStore()
        let pid = try peer.receive()
        do {
            defer { kill(pid, SIGKILL) }
            try #require(chmod(folder.path, 0o750) == 0)
            let before = try files.everything()
            for stopped in [false, true] {
                if stopped { try WriterGateTests.stop(pid) }
                let error = #expect(throws: ActivityStoreError.self) { try files.sandbox.store() }
                #expect(error?.description.contains("Close the other Rúnir") == true)
                #expect(try files.everything() == before)
            }
        }
        await child
        try checkKept(files.sandbox.store())
    }

    @Test func oldChangesStillInTheLogSurviveWithOrWithoutItsIndex() throws {
        try makeOld(keeping: 3)
        let store = try ActivityStore(directory: folder, migrations: oldSteps)
        try readOld(store, to: 99, text: "late change")
        defer { withExtendedLifetime(store) {} }
        for index in [false, true] {
            let image = files.sandbox.root.appendingPathComponent("logged-\(index)")
            try #require(clonefile(folder.path, image.path, 0) == 0)
            let path = image.appendingPathComponent("activity.sqlite").path
            if !index { try #require(unlink(path + "-shm") == 0) }
            for name in StoreLock.Name.allCases { try #require(unlink(image.appendingPathComponent(name.rawValue).path) == 0) }
            let old = try SQLiteConnection(path: path, access: .mainFileOnly, busyTimeoutMs: 0)
            #expect(try old.integer("SELECT position FROM cursors WHERE source='versions'") == 42)
            old.close()
            let upgraded = try ActivityStore(directory: image)
            #expect(try upgraded.schemaVersion == 2)
            #expect(try upgraded.cursor(of: "versions", inputID: "only")?.position == 99)
            #expect(try upgraded.search("late").count == 1)
        }
    }

    @Test func snapshotsCannotReadAnUnupgradedStore() throws {
        try makeOld()
        let before = try files.everything()
        #expect(throws: ActivityStoreError.upgradeRequired) {
            try ActivityStore.timelineSnapshot(directory: folder, time: Date.distantPast..<Date.now)
        }
        #expect(try files.everything() == before)
    }

    private static func upgradeInChild() throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: env["RUNIR_SCHEMA_COPY"]!)
        KillingVFS.install(.init(change: Int(env["RUNIR_SCHEMA_KILL"]!)!, mainFileOnly: false))
        let store = try ActivityStore(directory: folder)
        try withExtendedLifetime(store) {
            try String(KillingVFS.changes).write(to: folder.appendingPathComponent("changes"), atomically: false, encoding: .utf8)
            _exit(0)
        }
    }

    private func interrupted(at change: Int) async throws -> URL {
        let copy = files.sandbox.root.appendingPathComponent("step-\(change)")
        try #require(clonefile(folder.path, copy.path, 0) == 0)
        setenv("RUNIR_SCHEMA_COPY", copy.path, 1)
        setenv("RUNIR_SCHEMA_KILL", String(change), 1)
        defer { unsetenv("RUNIR_SCHEMA_COPY"); unsetenv("RUNIR_SCHEMA_KILL") }
        let condition: ExitTest.Condition = change == 0 ? .success : .signal(SIGKILL)
        await #expect(processExitsWith: condition) { try SchemaStepTwoTests.upgradeInChild() }
        return copy
    }

    @Test func everyInterruptedWriteLeavesOneWholeSchemaAndTheOldOpenerChecksTheLog() async throws {
        try makeOld()
        let complete = try await interrupted(at: 0)
        let changes = try #require(Int(String(contentsOf: complete.appendingPathComponent("changes"), encoding: .utf8)))
        try #require(changes > 0)
        var versions = Set<Int64>(), checkedLog = false
        for change in 1...changes {
            let copy = try await interrupted(at: change)
            let path = copy.appendingPathComponent("activity.sqlite").path
            let header = try Data(contentsOf: URL(fileURLWithPath: path))[63]
            var info = stat()
            let logged = stat(path + "-wal", &info) == 0 && info.st_size > 0
            let db = try SQLiteConnection(path: path, access: logged ? .logOnly : .mainFileOnly, busyTimeoutMs: 0)
            let version = try db.integer("PRAGMA user_version")
            versions.insert(version)
            let tables = try db.integer("SELECT count(*) FROM sqlite_schema WHERE name='coverage' AND type='table'")
            #expect((version == 1 && tables == 0) || (version == 2 && tables == 1), "change \(change)")
            #expect(try db.query("PRAGMA integrity_check") { $0.text(0) } == ["ok"])
            db.close()
            if version == 2 && header == 1 && !checkedLog {
                let image = files.sandbox.root.appendingPathComponent("only-in-log")
                try #require(clonefile(copy.path, image.path, 0) == 0)
                #expect(throws: VersionOneOpening.Refusal.log) { try VersionOneOpening(image) }
                let missing = files.sandbox.root.appendingPathComponent("missing")
                try #require(clonefile(copy.path, missing.path, 0) == 0)
                let writer = missing.appendingPathComponent("activity.writer").path
                try #require(unlink(writer) == 0)
                #expect(throws: ActivityStoreError.missingLock) { try ActivityStore(directory: missing) }
                #expect(access(writer, F_OK) != 0)
                checkedLog = true
            }
            let recovered = try ActivityStore(directory: copy)
            let main = files.sandbox.root.appendingPathComponent("main-\(change)")
            try #require(clonefile(path, main.path, 0) == 0)
            #expect(try Data(contentsOf: main)[63] == 2, "change \(change)")
            try checkKept(recovered)
        }
        #expect(versions == [1, 2] && checkedLog)
        print("Step two survived all \(changes) SQLite file changes")
    }
}
