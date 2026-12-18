import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct StoreFileTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    func permissions(_ path: String) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int ?? -1
    }

    @Test func theStoreAndItsCompanionsArePrivate() throws {
        let store = try sandbox.store()
        try store.ingest([record("a")])
        #expect(try permissions(sandbox.storeFolder.path) == 0o700)
        let files = try FileManager.default.contentsOfDirectory(atPath: sandbox.storeFolder.path).sorted()
        #expect(files == ["activity.reader", "activity.sqlite", "activity.sqlite-shm", "activity.sqlite-wal",
                          "activity.window", "activity.writer"])
        for file in files { #expect(try permissions(sandbox.storeFolder.appendingPathComponent(file).path) == 0o600) }
        #expect(ActivityStore.defaultDirectory.path.hasSuffix("/Library/Application Support/Runir/Activity"))
    }

    /// A stand-in capture database and session file sit beside the store.
    @Test func onlyTheStoresOwnFileIsEverOpenForWriting() throws {
        let capture = sandbox.path("capture.sqlite"), session = sandbox.path("session")
        do {
            let database = try RawDatabase(capture)
            try database.run("CREATE TABLE events(id TEXT, text TEXT); INSERT INTO events VALUES('a', 'invented');")
        }
        try sandbox.append("a 10 first\nb 20 second\n", to: "session")
        let originals = try [capture, session].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
        let modified = try [capture, session].map { try FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date }

        final class Seen: @unchecked Sendable { var files: Set<String> = [] }
        let seen = Seen(), root = sandbox.root
        let store = try sandbox.store()
        let adapter = LineAdapter(paths: [capture, session], whileReading: { seen.files.formUnion(filesOpenForWriting(under: root)) })
        #expect(try store.ingest(from: adapter).inserted == 2)
        try store.forget(.source("lines"))
        seen.files.formUnion(filesOpenForWriting(under: root))

        #expect(seen.files.contains(store.file.path))
        #expect(seen.files.allSatisfy { $0.hasPrefix(store.file.path) })
        #expect(try [capture, session].map { try Data(contentsOf: URL(fileURLWithPath: $0)) } == originals)
        #expect(try [capture, session].map { try FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date } == modified)
    }

    @Test func anotherProgramsFileAtTheStoresPathIsRefusedUntouched() throws {
        try FileManager.default.createDirectory(at: sandbox.storeFolder, withIntermediateDirectories: true)
        let path = sandbox.storeFolder.appendingPathComponent("activity.sqlite")
        do { try RawDatabase(path.path).run("PRAGMA journal_mode=WAL; CREATE TABLE events(id TEXT);") }
        let foreign = try Data(contentsOf: path)
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: path) == foreign)

        // The same with nothing else to give it away: private, alone, a likely version.
        for suffix in ["", "-wal", "-shm"] { unlink(storePath(suffix)) }
        do { try RawDatabase(path.path).run("CREATE TABLE events(id TEXT); PRAGMA user_version=1;") }
        chmod(path.path, 0o600)
        let alone = try Data(contentsOf: path)
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: path) == alone)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.storeFolder.path) == ["activity.sqlite"])

        let notes = Data("not a database, just some invented notes that are long enough to look at".utf8)
        try notes.write(to: path)
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: path) == notes)
    }

    @Test func aLinkAtTheStoresPathIsNotFollowed() throws {
        try FileManager.default.createDirectory(at: sandbox.storeFolder, withIntermediateDirectories: true)
        let elsewhere = sandbox.path("elsewhere.sqlite")
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.storeFolder.appendingPathComponent("activity.sqlite").path, withDestinationPath: elsewhere)
        #expect(throws: ActivityStoreError.self) { try sandbox.store() }
        FileManager.default.createFile(atPath: elsewhere, contents: nil)
        #expect(throws: ActivityStoreError.self) { try sandbox.store() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: elsewhere)).isEmpty)
    }

    /// SQLite's own rule, beneath the checks the store makes first.
    @Test func theWritingConnectionFollowsNoLinkInItsPath() throws {
        let store = try sandbox.store()
        let link = sandbox.path("link")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: sandbox.storeFolder.path)
        #expect(throws: ActivityStoreError.self) {
            try store.locked {
                try SQLiteConnection(path: link + "/activity.sqlite", access: .readWrite, busyTimeoutMs: 0).integer("SELECT count(*) FROM records")
            }
        }
        #expect(throws: Never.self) {
            try store.locked {
                try SQLiteConnection(path: storePath(), access: .readWrite, busyTimeoutMs: 0).integer("SELECT count(*) FROM records")
            }
        }
    }

    func storePath(_ suffix: String = "") -> String { sandbox.storeFolder.appendingPathComponent("activity.sqlite").path + suffix }

    @Test func aFileWithAnotherNameOrNoContentIsNotTakenOver() throws {
        try FileManager.default.createDirectory(at: sandbox.storeFolder, withIntermediateDirectories: true)
        chmod(sandbox.storeFolder.path, 0o755)
        // An empty file, and one that is also somebody's session file.
        FileManager.default.createFile(atPath: storePath(), contents: nil, attributes: [.posixPermissions: 0o644])
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(link(storePath(), sandbox.path("session")) == 0)
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: sandbox.path("session"))).isEmpty)
        #expect(try permissions(sandbox.path("session")) == 0o644)
        #expect(try permissions(sandbox.storeFolder.path) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sandbox.storeFolder.path) == ["activity.sqlite"])
    }

    @Test func aRealStoreWithASecondNameIsRefused() throws {
        do { _ = try sandbox.store() }
        #expect(link(storePath(), sandbox.path("copy")) == 0)
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        unlink(sandbox.path("copy"))
        _ = try sandbox.store()
    }

    @Test(arguments: ["-wal", "-shm", "-journal"], [false, true])
    func anotherProgramsFileBesideTheStoreIsLeftAlone(_ suffix: String, storeExists: Bool) throws {
        try FileManager.default.createDirectory(at: sandbox.storeFolder, withIntermediateDirectories: true)
        if storeExists { _ = try sandbox.store() }
        let notes = Data("somebody else's invented notes".utf8)
        try notes.write(to: URL(fileURLWithPath: storePath(suffix)))
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: storePath(suffix))) == notes)
        #expect(FileManager.default.fileExists(atPath: storePath()) == storeExists)
    }

    /// Companions that have the right size or start, and are still not SQLite's.
    @Test(arguments: ["-shm", "-wal"], [0o600, 0o644]) func aLookalikeCompanionIsLeftAlone(_ suffix: String, mode: Int) throws {
        do { _ = try sandbox.store() }
        var foreign = Data(repeating: 0x58, count: 32_768)
        if suffix == "-wal" { foreign.replaceSubrange(0..<8, with: [0x37, 0x7F, 0x06, 0x82, 0x00, 0x2D, 0xE2, 0x18]) }
        unlink(storePath(suffix))
        FileManager.default.createFile(atPath: storePath(suffix), contents: foreign, attributes: [.posixPermissions: mode])
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: storePath(suffix))) == foreign)
    }

    @Test(arguments: ["-shm", "-wal"]) func anEmptyCompanionOthersCanReadIsLeftAlone(_ suffix: String) throws {
        do { _ = try sandbox.store() }
        unlink(storePath(suffix))
        FileManager.default.createFile(atPath: storePath(suffix), contents: nil, attributes: [.posixPermissions: 0o644])
        #expect(throws: ActivityStoreError.notAnActivityStore) { try sandbox.store() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: storePath(suffix))).isEmpty)
        #expect(try permissions(storePath(suffix)) == 0o644)
    }

    @Test func aStoreTakenOffItsLogIsPutBackOnIt() throws {
        do { try sandbox.store().ingest([record("a", text: "kept")]) }
        do { try RawDatabase(storePath()).run("PRAGMA journal_mode=DELETE") }
        let store = try sandbox.store()
        #expect(try store.locked { try store.database.query("PRAGMA journal_mode") { $0.text(0) } } == ["wal"])
        #expect(try store.search("kept").count == 1)
    }

    /// In processes of their own, where they share no lock.
    @Test func separateProcessesAgreeOnOneStore() async throws {
        let folder = sandbox.storeFolder.path
        setenv("RUNIR_TEST_STORE", folder, 1)
        defer { unsetenv("RUNIR_TEST_STORE") }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await #expect(processExitsWith: .success) {
                        let folder = ProcessInfo.processInfo.environment["RUNIR_TEST_STORE"]!
                        do {
                            for _ in 0..<10 {
                                let store = try ActivityStore(directory: URL(fileURLWithPath: folder, isDirectory: true))
                                try store.ingest([record(UUID().uuidString)])
                            }
                        } catch {
                            // What a child prints is not shown, so leave a note beside the store.
                            try "\(error)".write(toFile: "\(folder)-error-\(UUID().uuidString)", atomically: false, encoding: .utf8)
                        }
                    }
                }
            }
        }
        let beside = try FileManager.default.contentsOfDirectory(atPath: sandbox.root.path).filter { $0.hasPrefix("store-error") }
        let errors = try beside.map { try String(contentsOfFile: sandbox.path($0), encoding: .utf8) }
        #expect(errors.isEmpty, "\(errors)")
        #expect(try sandbox.store().count() == 80)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).allSatisfy { !$0.contains(".new-") })
    }

    @Test func aStoreLeftOpenByACrashIsOpenedAgain() throws {
        // A copy taken while the store is open has the log a crash would leave.
        let crashed = sandbox.root.appendingPathComponent("crashed", isDirectory: true)
        let store = try sandbox.store()
        try store.ingest([record("a", text: "kept")])
        try FileManager.default.copyItem(at: sandbox.storeFolder, to: crashed)
        #expect(try ActivityStore(directory: crashed).search("kept").count == 1)
    }

    /// The same with what a kill left: the log with everything in it, and a used index cut off before the end of a page.
    @Test func aCrashWhileTheIndexWasGrowingIsRecovered() throws {
        let crashed = sandbox.root.appendingPathComponent("crashed", isDirectory: true)
        let store = try sandbox.store()
        try store.ingest([record("a", text: "kept")])
        try FileManager.default.copyItem(at: sandbox.storeFolder, to: crashed)
        #expect(truncate(crashed.appendingPathComponent("activity.sqlite-shm").path, 20_479) == 0)
        #expect(try ActivityStore(directory: crashed).search("kept").count == 1)
    }

    @Test func aCrashWhileTheLogWasBeingCopiedBackIsRecovered() throws {
        // The log holds everything; of the main file only the first page, with
        // its new size, was copied back before the crash.
        let crashed = sandbox.root.appendingPathComponent("crashed", isDirectory: true)
        let whole: Data
        do {
            let store = try sandbox.store()
            try store.locked { try store.database.execute("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA wal_autocheckpoint=0") }
            let before = try Data(contentsOf: store.file)
            try store.ingest((0..<200).map { try record("\($0)", text: String(repeating: "kept ", count: 200)) })
            try FileManager.default.copyItem(at: sandbox.storeFolder, to: crashed)
            _ = try store.locked { try store.database.integer("PRAGMA wal_checkpoint(PASSIVE)") }
            whole = try Data(contentsOf: store.file)
            #expect(whole.count > before.count)
            var torn = before
            torn.replaceSubrange(0..<4096, with: whole.prefix(4096))
            try torn.write(to: crashed.appendingPathComponent("activity.sqlite"))
            chmod(crashed.appendingPathComponent("activity.sqlite").path, 0o600)
        }
        let recovered = try ActivityStore(directory: crashed)
        #expect(try recovered.count() == 200)
        #expect(try recovered.search("kept", limit: 500).count == 200)
        #expect(try recovered.locked { try recovered.database.query("PRAGMA integrity_check") { $0.text(0) } } == ["ok"])
    }

    /// States SQLite leaves its index in, by itself or after a crash. It adds a page by writing the page's
    /// last byte, and a process killed on the way leaves a file that ends just before it.
    @Test(arguments: [0, 3, 4095, 4096, 20_479, 32_768]) func anUnfinishedIndexIsAccepted(_ size: Int) throws {
        do { try sandbox.store().ingest([record("a", text: "kept")]) }
        unlink(storePath("-shm"))
        FileManager.default.createFile(atPath: storePath("-shm"), contents: Data(count: size), attributes: [.posixPermissions: 0o600])
        #expect(try sandbox.store().search("kept").count == 1)
    }

    @Test func manyOpenersAgreeOnOneStore() async throws {
        let folder = sandbox.storeFolder
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask { _ = try ActivityStore(directory: folder).ingest([record("\(index)")]) }
            }
            try await group.waitForAll()
        }
        #expect(try sandbox.store().count() == 8)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.contains(".new-") })
    }

    @Test(arguments: [-1, 0, Int(Int32.min)]) func anImpossibleSchemaVersionIsAnErrorNotACrash(_ version: Int) throws {
        do { _ = try sandbox.store() }
        do { try RawDatabase(storePath()).run("PRAGMA user_version=\(version)") }
        #expect(throws: ActivityStoreError.invalidSchema(found: version)) { try sandbox.store() }
    }

    /// Everything about the store's folder that opening could change.
    func everything() throws -> [String: String] {
        var found: [String: String] = [:]
        for name in try ["."] + FileManager.default.contentsOfDirectory(atPath: sandbox.storeFolder.path) {
            let path = sandbox.storeFolder.appendingPathComponent(name).path
            let content = name == "." ? "" : try Data(contentsOf: URL(fileURLWithPath: path)).base64EncodedString()
            let marks = listxattr(path, nil, 0, 0)
            found[name] = "\(String(try permissions(path), radix: 8)) \(marks) \(content)"
        }
        return found
    }

    func makeStore(applicationID: Int64, version: Int, mode: Int, journal: String) throws {
        try FileManager.default.createDirectory(
            at: sandbox.storeFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let database = try RawDatabase(storePath())
        try database.run("""
            PRAGMA journal_mode=\(journal); PRAGMA application_id=\(applicationID); PRAGMA user_version=\(version);
            CREATE TABLE records(id TEXT, text TEXT); INSERT INTO records VALUES('a', 'invented');
            """)
        for suffix in ["", "-wal", "-shm"] { chmod(storePath(suffix), mode_t(mode)) }
    }

    /// The layouts of development: the first mark with versions 1 to 4, and a
    /// baseline that has changed since.
    @Test(arguments: [(0x5255_4E52, 1), (0x5255_4E52, 2), (0x5255_4E52, 3), (0x5255_4E52, 4), (StoreSchema.applicationID ^ 1, 1)] as [(Int64, Int)],
          [(0o600, "WAL"), (0o644, "DELETE")])
    func aDevelopmentStoreIsRefusedUntouched(_ header: (Int64, Int), file: (Int, String)) throws {
        try makeStore(applicationID: header.0, version: header.1, mode: file.0, journal: file.1)
        let before = try everything()
        for _ in 0..<2 {
            #expect(throws: ActivityStoreError.developmentStore) { try sandbox.store() }
            #expect(try everything() == before)
        }
        #expect(throws: (any Error).self) { try ActivityStore.timelineSnapshot(directory: sandbox.storeFolder, time: Date.distantPast..<Date.now) }
        #expect(try everything() == before)
        // Following the advice is enough.
        for suffix in ["", "-wal", "-shm"] { unlink(storePath(suffix)) }
        #expect(try sandbox.store().ingest([record("a")]).inserted == 1)
        #expect("\(ActivityStoreError.developmentStore)".contains("development build"))
    }

    @Test(arguments: [(0o600, "WAL"), (0o644, "DELETE")]) func aNewerStoreIsRefusedUntouched(_ mode: Int, journal: String) throws {
        try makeStore(applicationID: StoreSchema.applicationID, version: 99, mode: mode, journal: journal)
        let before = try everything()
        #expect(throws: ActivityStoreError.newerSchema(found: 99, supported: StoreSchema.migrations.count)) { try sandbox.store() }
        #expect(try everything() == before)
    }

    /// A later migration must still be all or nothing.
    @Test func aFutureStepUpgradesCompletelyOrNotAtAll() throws {
        do { try sandbox.store().ingest([record("a", text: "kept")]) }
        let next = StoreSchema.migrations + ["ALTER TABLE records ADD COLUMN extra TEXT"]

        // A step that fails half-way leaves the old version usable.
        #expect(throws: ActivityStoreError.self) {
            try ActivityStore(directory: sandbox.storeFolder, migrations: next + ["DROP TABLE cursors; nonsense"])
        }
        do {
            let store = try sandbox.store()
            #expect(try store.schemaVersion == StoreSchema.migrations.count)
            #expect(try store.cursor(of: "alpha", inputID: "x") == nil)
        }

        let migrated = try ActivityStore(directory: sandbox.storeFolder, migrations: next)
        #expect(try migrated.schemaVersion == next.count)
        #expect(try migrated.search("kept").count == 1)
        #expect(try migrated.ingest([record("b")]).inserted == 1)
    }

    @Test func linesAreReadWholeWhateverTheChunkSize() throws {
        try sandbox.append("one\n\na much longer second line\npartial", to: "log")
        let file = try ReadOnlyFile(path: sandbox.path("log"))
        for limit in [1, 3, 4, 5, 32, 4096] {
            var texts: [String] = [], offset: Int64 = 0, more = true
            while more {
                let chunk = try file.lines(from: offset, byteLimit: limit)
                for line in chunk.lines {
                    texts.append(String(decoding: line.bytes, as: UTF8.self))
                    #expect(try file.bytes(at: line.offset, count: line.bytes.count) == line.bytes)
                }
                (offset, more) = (chunk.next, chunk.hasMore)
            }
            #expect(texts == ["one", "", "a much longer second line"])
            #expect(offset == 31)
        }
    }

    @Test func aLineOverTheLimitIsCutShortAndTheNextOneIsKept() throws {
        try sandbox.append("one\n\(String(repeating: "x", count: 5000))\ntwo\n\(String(repeating: "y", count: 5000))", to: "log")
        let file = try ReadOnlyFile(path: sandbox.path("log"))
        for byteLimit in [7, 512, 1 << 20] {
            var lines: [ReadOnlyFile.Line] = [], offset: Int64 = 0, more = true
            while more {
                let chunk = try file.lines(from: offset, byteLimit: byteLimit, lineLimit: 2000)
                lines += chunk.lines
                (offset, more) = (chunk.next, chunk.hasMore)
            }
            #expect(lines.map(\.isTruncated) == [false, true, false])
            // A whole object at the start of a cut-off line must not pass for the line.
            #expect(lines.map(\.bytes) == [Data("one".utf8), Data([0xFF]), Data("two".utf8)])
            #expect(lines.map(\.offset) == [0, 4, 5005])
            // The unfinished one is left for later, however long it is already.
            #expect(offset == 5009)
        }
        #expect(try file.lines(from: 4, lineLimit: 5000).lines.first?.isTruncated == false)
    }
}
