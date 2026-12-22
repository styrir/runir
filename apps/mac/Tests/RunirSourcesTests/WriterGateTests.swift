import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited, .serialized) struct WriterGateTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    static func held(_ path: String) throws -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw CocoaError(.fileReadUnknown) }
        return true
    }

    private static func race(_ store: ActivityStore, _ peer: Peer) throws -> Int32 {
        let inside = store.file.deletingLastPathComponent().appendingPathComponent("inside").path
        var overlaps: Int32 = 0
        for _ in 0..<500 {
            try peer.send()
            try peer.receive()
            try store.locked {
                if mkdir(inside, 0o700) != 0 {
                    guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
                    overlaps += 1
                } else {
                    _ = try store.database.integer("SELECT count(*) FROM records")
                    guard rmdir(inside) == 0 else { throw CocoaError(.fileWriteUnknown) }
                }
            }
        }
        return overlaps
    }

    private static func run(_ folder: URL, _ job: String) async {
        setenv("RUNIR_GATE_FOLDER", folder.path, 1)
        setenv("RUNIR_GATE_JOB", job, 1)
        defer { unsetenv("RUNIR_GATE_FOLDER"); unsetenv("RUNIR_GATE_JOB") }
        let condition: ExitTest.Condition = job == "hold" || job == "clearing" ? .signal(SIGKILL) : .success
        await #expect(processExitsWith: condition) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_GATE_FOLDER"]!)
            let job = ProcessInfo.processInfo.environment["RUNIR_GATE_JOB"]!
            let peer = try Peer(folder, child: true)
            switch job {
            case "race":
                try peer.send(WriterGateTests.race(ActivityStore(directory: folder), peer))
            case "hold", "clearing":
                let store = try ActivityStore(directory: folder)
                try store.locked {
                    if job == "clearing" { try store.database.execute("INSERT INTO erasures DEFAULT VALUES") }
                    try peer.send(getpid())
                    try peer.receive()
                }
            case "steps":
                let initial = try StoreFolder(directory: folder, supported: StoreSchema.migrations.count)
                initial.opening.release()
                while try peer.receive() != 0 {
                    try initial.writer.locked {
                        try peer.send()
                        try peer.receive()
                    }
                }
            case "probe":
                try peer.receive()
                try peer.send((try? WriterGateTests.held(folder.appendingPathComponent("activity.writer").path)) == true ? 1 : 0)
            default:
                try peer.receive()
                let steps = StoreSchema.migrations + ["CREATE TABLE example(n)"]
                let store = try ActivityStore(directory: folder, migrations: steps)
                try peer.send(Int32(store.schemaVersion))
            }
        }
    }

    @Test func twoProcessesRaceFiveHundredSteps() async throws {
        let store = try sandbox.store(), peer = try Peer(sandbox.storeFolder)
        let folder = sandbox.storeFolder
        async let child: Void = Self.run(folder, "race")
        let overlaps = try Self.race(store, peer)
        #expect(try peer.receive() + overlaps == 0)
        await child
    }

    @Test func anInnerExitAcrossTwoOpeningsKeepsTheOuterLock() async throws {
        let first = try sandbox.store(), second = try sandbox.store(), peer = try Peer(sandbox.storeFolder)
        let path = sandbox.path("store/activity.writer")
        let folder = sandbox.storeFolder
        async let child: Void = Self.run(folder, "probe")
        try first.locked {
            try second.save(Project(id: "a", name: "Garden"))
            try peer.send()
            #expect(try peer.receive() == 1)
            #expect(openFiles().count { $0.path == path } == 1)
        }
        await child
        #expect(try !Self.held(path))
    }

    static func arrives(_ event: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { done in
            Thread.detachNewThread { done.resume(returning: event.wait(timeout: .now() + 30) == .success) }
        }
    }

    // The other process has the writer. Release it only after the call has
    // either hit contention or finished (a bypass), and after checking the log.
    private func expectWait(_ name: String, peer: Peer, write: @escaping @Sendable () async throws -> Void,
                            check: () throws -> Void) async throws {
        let event = AsyncStream<Void>.makeStream()
        let task = Task.detached {
            defer { event.continuation.finish() }
            try await StoreLock.$onContention.withValue({ event.continuation.yield(()) }) { try await write() }
        }
        var events = event.stream.makeAsyncIterator()
        let waited = await events.next() != nil
        #expect(waited, "\(name) finished without waiting for the writer")
        do {
            defer { try? peer.send() }
            try check()
        }
        try await task.value
    }

    @Test func realWritingPathsWaitWithoutChangingTheLog() async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        let cache = TimelineCache(store: store), project = Project(id: "garden", name: "Garden")
        let work = sandbox.path("orchard")
        try git("init", "-q", "-b", "main", work)
        let first = try record("first", kind: .ownerTurn, folder: work)
        try store.ingest([first])
        let day = try await cache.day(containing: first.start)
        let stretch = try #require(day.stretches.first)
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [ClaudeFixture.user("garden", uuid: "new")])
        let adapter = ClaudeCodeAdapter(root: sandbox.claudeRoot)
        let assignment = ProjectAttribution(projectID: project.id, confidence: 1)
        let capture = try ActivityRecord(source: "capture", sourceReference: "event", kind: .screenText,
                                         startMs: 2000, original: .row(database: sandbox.path("example"), id: "one"))
        let paths: [(String, @Sendable () async throws -> Void)] = [
            ("save", { try store.save(project) }),
            ("attribute folder", { _ = try store.attribute(assignment, toWorkingFolder: work) }),
            ("attribute ids", { _ = try store.attribute(nil, toRecordIDs: [first.id]) }),
            ("correction", { try store.correct(stretch, folder: work, projectID: project.id) }),
            ("assignment", { try store.assignProject(nil, toWorkingFolder: work) }),
            ("resolver", { _ = try ProjectResolver.attribute(in: store) }),
            ("records", { _ = try store.ingest([capture, record("project", at: 3000)]) }),
            ("assign project", { try store.assignProject(project, toWorkingFolder: "/work/one") }),
            ("adapter", { _ = try store.ingest(from: VersionAdapter(position: 1, text: "one")) }),
            ("cursor reset", { try store.resetCursors(of: "versions") }),
            ("sessions", { _ = try await store.ingestSessions([adapter]) }),
            ("source deletion", { _ = try store.ingest(from: DeletionAdapter(source: "versions") { Set($0) }) }),
            ("capture removal", { try #expect(store.forgetStoredCaptures().removed == 1) }),
            ("forget project", { try #expect(store.forget(.project(project.id)).removed == 1) }),
            ("forget time", { try #expect(store.forget(.timeMs(1000..<1001)).removed == 1) }),
            ("forget source", { try #expect(store.forget(.source("claude-code")).removed == 1) }),
            ("erasure retry", { _ = try store.finishErasing() }),
            ("merge", { #expect(store.mergeLog(patience: 60)) })
        ]
        // Observe commits and log metadata without opening SQLite's files.
        func snapshot() throws -> [Int64] {
            var info = stat()
            try #require(stat(store.file.path + "-wal", &info) == 0)
            return [try store.dataVersion, info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
        }
        async let _: Void = Self.run(folder, "steps")
        defer { try? peer.send(0) }
        for (name, write) in paths {
            if name == "erasure retry" { try store.locked { try store.database.execute("INSERT INTO erasures DEFAULT VALUES") } }
            try peer.send()
            try peer.receive()
            let before = try snapshot()
            try await expectWait(name, peer: peer, write: write) {
                let after = try snapshot()
                #expect(before == after, "\(name) changed the log while another process held the writer")
            }
        }
    }

    @Test(arguments: [false, true]) func currentOpenAndColoursFinishBeforeTheHolderLetsGo(clearing: Bool) async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        let cache = TimelineCache(store: store)
        async let child: Void = Self.run(folder, clearing ? "clearing" : "hold")
        let pid = try peer.receive()
        let done = DispatchSemaphore(value: 0)
        let work = Task.detached {
            defer { done.signal() }
            let opening = try ActivityStore(directory: folder)
            let display = try #require(try ActivityStore(forReading: folder))
            #expect(opening.erasureAtOpen == (clearing ? .waiting : .complete))
            #expect(display.erasureAtOpen == opening.erasureAtOpen)
            _ = try await cache.colorSlots(for: [])
        }
        #expect(await Self.arrives(done))
        kill(pid, SIGKILL)
        await child
        try await work.value
    }

    @Test func mergingGivesUpWhileTheHolderIsStillStopped() async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        try store.ingest([record("saved")])
        async let child: Void = Self.run(folder, "hold")
        let pid = try peer.receive()
        do {
            defer { kill(pid, SIGKILL) }
            try Self.stop(pid)
            let finished = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                defer { finished.signal() }
                #expect(!store.mergeLog(patience: 1.5))
            }
            #expect(await Self.arrives(finished))
            #expect(try Self.held(folder.path + "/activity.writer"))
        }
        await child
        #expect(store.mergeLog())
        #expect(try store.count() == 1)
    }

    static func stop(_ pid: pid_t) throws {
        try #require(kill(pid, SIGSTOP) == 0)
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        repeat {
            try #require(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
        } while info.pbi_status != SSTOP
    }

    private static func expectBusy(_ work: () throws -> Void) {
        let error = #expect(throws: ActivityStoreError.self, performing: work)
        #expect(error?.description == "The activity store is busy. Try again in a moment.")
    }

    @Test func stoppedHolderExcludesAndKillReleases() async throws {
        let store = try sandbox.store(), peer = try Peer(sandbox.storeFolder)
        let finished = DispatchGroup()
        let folder = sandbox.storeFolder
        async let child: Void = Self.run(folder, "hold")
        let pid = try peer.receive()
        do {
            defer { kill(pid, SIGKILL) }
            try Self.stop(pid)
            #expect(try Self.held(sandbox.path("store/activity.writer")))
            // One waits in the kernel, one queues behind it. Neither may give up.
            for id in ["one", "two"] {
                finished.enter()
                Thread.detachNewThread {
                    defer { finished.leave() }
                    do { try store.ingest([record(id)]) } catch { Issue.record(error) }
                }
            }
            while !store.isAwaited && finished.wait(timeout: .now()) != .success { sched_yield() }
            #expect(store.isAwaited)
            // No elapsed-time guess: the main actor must return before we release the holder.
            await MainActor.run {
                Self.expectBusy { try store.locked {} }
            }
        }
        await child
        await withCheckedContinuation { done in finished.notify(queue: .global()) { done.resume() } }
        #expect(try !Self.held(sandbox.path("store/activity.writer")))
        #expect(try store.count() == 2)
    }

    @Test func creationAndUpgradeBothNeedTheWriter() async throws {
        let folder = sandbox.storeFolder, peer = try Peer(folder)
        async let _: Void = Self.run(folder, "steps")
        defer { try? peer.send(0) }
        for step in [[], ["CREATE TABLE example(n)"]] {
            try peer.send()
            try peer.receive()
            // A main-thread request must fail before publishing or migrating anything.
            let migrations = StoreSchema.migrations + step
            await MainActor.run {
                Self.expectBusy { _ = try ActivityStore(directory: folder, migrations: migrations) }
            }
            try await expectWait(step.isEmpty ? "create" : "upgrade", peer: peer, write: {
                let opened = try ActivityStore(directory: folder, migrations: migrations)
                #expect(try opened.schemaVersion == migrations.count)
            }) {
                if step.isEmpty { #expect(access(folder.path + "/activity.sqlite", F_OK) != 0) }
            }
        }
    }

    @Test func slowChildDoesNotInherit() throws {
        let store = try sandbox.store(), path = sandbox.path("store/activity.writer")
        let process = childProcess(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        let fd = try store.locked {
            let fd = try #require(openFiles().first { $0.path == path }?.descriptor)
            #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
            try process.run()
            return fd
        }
        defer { input.fileHandleForWriting.closeFile(); process.waitUntilExit() }
        var info = vnode_fdinfo(), file = stat()
        try #require(fstat(fd, &file) == 0)
        let size = Int32(MemoryLayout.size(ofValue: info))
        let found = proc_pidfdinfo(process.processIdentifier, fd, PROC_PIDFDVNODEINFO, &info, size)
        #expect(found != size || info.pvi.vi_stat.vst_ino != file.st_ino)
        #expect(process.isRunning)
        #expect(try !Self.held(path))
    }

    @Test func upgradeWaitsUnderOpeningAndOldWriterStandsBy() async throws {
        let store = try sandbox.store(), peer = try Peer(sandbox.storeFolder)
        let folder = sandbox.storeFolder
        async let child: Void = Self.run(folder, "upgrade")
        try store.locked {
            try peer.send()
            // The upgrader must be inside the opening, still waiting for this step.
            while try !Self.held(sandbox.storeFolder.path) && !peer.ready() { sched_yield() }
            #expect(!peer.ready())
            try store.ingest([record("before")])
        }
        #expect(try peer.receive() == StoreSchema.migrations.count + 1)
        await child
        let version = StoreSchema.migrations.count
        #expect(throws: ActivityStoreError.newerSchema(found: version + 1, supported: version)) { try store.ingest([record("late")]) }
        #expect(try store.count() == 1)
    }

    @Test func noOpeningUnderWriter() async throws {
        let folder = sandbox.storeFolder
        _ = try sandbox.store()
        setenv("RUNIR_GATE_FOLDER", folder.path, 1)
        defer { unsetenv("RUNIR_GATE_FOLDER") }
        await #expect(processExitsWith: .failure) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_GATE_FOLDER"]!)
            let store = try ActivityStore(directory: folder)
            try store.locked { try OpeningLock(folder: folder.path).release() }
        }
    }

    @Test func aCurrentStoreMissingAllLocksKeepsItsFolderSettings() throws {
        var folder = sandbox.storeFolder
        try sandbox.store().ingest([record("kept")])
        for name in ["activity.reader", "activity.writer", "activity.window"] {
            try #require(unlink(folder.appendingPathComponent(name).path) == 0)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try folder.setResourceValues(values)
        try #require(chmod(folder.path, 0o750) == 0)
        let error = #expect(throws: ActivityStoreError.self) { try sandbox.store() }
        #expect(error == .missingLock)
        var info = stat()
        try #require(lstat(folder.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o750)
        folder.removeAllCachedResourceValues()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false)
    }

    #if DEBUG
    @Test func ungatedWriterStatementsFailInDebug() async throws {
        _ = try sandbox.store()
        setenv("RUNIR_GATE_FOLDER", sandbox.storeFolder.path, 1)
        defer { unsetenv("RUNIR_GATE_FOLDER") }
        await #expect(processExitsWith: .failure) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_GATE_FOLDER"]!)
            let store = try ActivityStore(directory: folder)
            _ = try store.database.integer("SELECT 1")
        }
        await #expect(processExitsWith: .failure) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_GATE_FOLDER"]!)
            let store = try ActivityStore(directory: folder)
            try store.database.execute("DELETE FROM records")
        }
    }
    #endif

    @Test func missingOrLinkedLocksAreRefused() throws {
        for name in ["activity.reader", "activity.window", "activity.writer"] {
            let folder = sandbox.root.appendingPathComponent(name)
            _ = try ActivityStore(directory: folder)
            let path = folder.appendingPathComponent(name).path
            try #require(unlink(path) == 0)
            #expect(throws: ActivityStoreError.self) { try ActivityStore(directory: folder) }
            #expect(access(path, F_OK) != 0)
            try #require(symlink("activity.sqlite", path) == 0)
            #expect(throws: ActivityStoreError.self) { try ActivityStore(directory: folder) }
            try #require(unlink(path) == 0)
            let other = sandbox.path("empty-" + name)
            try #require(FileManager.default.createFile(atPath: other, contents: nil, attributes: [.posixPermissions: 0o600]))
            try #require(link(other, path) == 0)
            #expect(throws: ActivityStoreError.self) { try ActivityStore(directory: folder) }
            try #require(unlink(other) == 0)
            try Data([1]).write(to: URL(fileURLWithPath: path))
            #expect(throws: ActivityStoreError.self) { try ActivityStore(directory: folder) }
        }
    }

    @Test func theLockBelongsToTheFolderEvenIfItsPathIsReused() throws {
        let first = try StoreFolder(directory: sandbox.storeFolder, supported: StoreSchema.migrations.count)
        first.opening.release()
        let moved = sandbox.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: sandbox.storeFolder, to: moved)
        let second = try sandbox.store()
        try second.locked { () throws -> Void in
            #expect(try Self.held(sandbox.path("store/activity.writer")))
            #expect(try !Self.held(sandbox.path("moved/activity.writer")))
        }
        withExtendedLifetime(first) {}
    }

    @Test func onlyOpeningAndColoursAskForOpeningAndOnlyTheDraftMoves() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        var sites: [String] = []
        for target in ["RunirSources", "RunirSessionSearch", "runir-session-searchd", "RunirTestRun", "RunirCompanion", "RunirReader", "runir-reader", "runir-reader-testrun"] {
            let urls = FileManager.default.enumerator(at: root.appendingPathComponent(target), includingPropertiesForKeys: nil)!
            for case let url as URL in urls where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                for match in source.matches(of: /\b(OpeningLock|StoreFolder|rename\w*|moveItem|replaceItemAt)\s*\(/) {
                    sites.append("\(url.lastPathComponent) \(match.1)")
                    if match.1 == "renamex_np" {
                        #expect(source[match.range.upperBound...].hasPrefix("draft, path, UInt32(RENAME_EXCL))"))
                    }
                    if match.1 == "renameat" {
                        #expect(source[match.range.upperBound...].hasPrefix("folder, Self.draft, folder, Self.name)"))
                    }
                }
            }
        }
        // Twice in two files: an opening that only reads takes the opening lock as well, and never the writer's.
        #expect(sites.sorted() == ["ActivityStore.swift StoreFolder", "ActivityStore.swift StoreFolder", "StoreFile.swift renamex_np",
                                  // It prepares the lock files before it takes one, and renames only the mark.
                                  "StoreWindow.swift StoreFolder", "StoreWindow.swift renameat",
                                  "TimelineCache.swift OpeningLock", "WriterGate.swift OpeningLock", "WriterGate.swift OpeningLock"])
    }
}
