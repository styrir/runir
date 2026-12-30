import CSQLite
import Foundation
import MinniCore
import os
import RunirReaderLink
import RunirTestRun
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// The window displays what its reader stores, and stores nothing itself. Its models are tried here without a window on
/// the screen, on a test run's folder, and where it matters with the reader of a test run as a process of its own. All
/// activity is invented.
@Suite(.limited, .serialized) @MainActor struct WindowReadsTests {
    private let run: TestRunFolder
    private var folder: URL { run.activity }

    init() throws {
        let root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("reads-\(UUID().uuidString)"))
        run = try TestRunFolder.create(path: root.path, realLocations: [])
        // With a capture store as every test run has, and nothing in it.
        try FileManager.default.removeItem(at: run.capture)
        try FileManager.default.moveItem(at: makeLargeStore(count: 0, appEvents: 0), to: run.capture)
        try run.finish([:])
    }

    private final class Weak<Value: AnyObject>: @unchecked Sendable { weak var value: Value? }

    private nonisolated static func record(_ name: String, _ source: SourceID = "pi", at ms: Int64 = 1_000_000) throws -> ActivityRecord {
        try ActivityRecord(source: source, sourceReference: name, kind: .ownerTurn, startMs: ms, text: "heron " + name)
    }

    private func texts(_ model: RecollectionModel) -> [String]? {
        guard case .found(let results) = model.outcome else { return nil }
        return results.matches.map(\.item.text.plain).sorted()
    }

    // MARK: What others store

    /// The change counter says that there is something new and not what. So everything is asked again, and what is on the
    /// screen stays until the answer is there. Not so after a removal: it may be what was removed.
    @Test func whatTheReaderStoresIsAskedForAgainAndOnlyARemovalTakesAwayWhatIsShown() async throws {
        let reader = try ActivityStore(directory: folder)
        try reader.ingest([Self.record("one")])
        let ingest = IngestCoordinator(store: try #require(try ActivityStore(forReading: folder)), adapters: [])
        await ingest.prepare()
        await ingest.timeline.publish()
        let search = RecollectionModel(ingest: ingest)
        search.words = "heron"
        await search.run()
        try #require(texts(search) == ["heron one"])

        let before = search.request
        await ingest.timeline.publish()
        #expect(search.request == before, "nothing has changed")
        try reader.ingest([Self.record("two")])
        await ingest.timeline.publish()
        #expect(search.request != before && texts(search) == ["heron one"])
        await search.run()
        #expect(texts(search) == ["heron one", "heron two"])

        try reader.forget(.source("pi"))
        await ingest.timeline.publish()
        #expect(search.outcome == .outdated)
    }

    /// However a deletion falls between what a look reads, the screens hear of it as one.
    @Test func aDeletionInTheMiddleOfALookIsStillToldAsOne() async throws {
        let reader = try ActivityStore(directory: folder), isArmed = LockedCounter()
        try reader.ingest([Self.record("one")])
        let timeline = StoreTimeline(store: try #require(try ActivityStore(forReading: folder))) { store in
            try ActivityStore.$onCounted.withValue({
                guard isArmed.value == 1 else { return }
                isArmed.increment()
                do { _ = try reader.locked { try reader.database.transaction { try reader.delete(where: "source='pi'", [], remember: false) } } }
                catch { Issue.record(error) }
            }) { try store.state() }
        }
        await timeline.publish()
        let before = timeline.lastRemoval
        isArmed.increment()
        await timeline.publish()
        try #require(try isArmed.value == 2 && reader.count() == 0)
        await timeline.publish()
        #expect(timeline.lastRemoval > before, "the screens keep what may be gone")
    }

    // MARK: What is not read yet

    private func day(_ offset: Int) -> Range<Date> {
        let calendar = Calendar.current, start = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: .now))!
        return start..<calendar.date(byAdding: .day, value: 1, to: start)!
    }

    /// An invented session of Claude Code, with one prompt, whose file was made and last changed at noon of two days.
    @discardableResult
    private func session(_ name: String, made: Int, changed: Int) throws -> URL {
        let file = run.claudeSessions.appendingPathComponent("-work-alpha/\(name).jsonl"), noon = day(changed).lowerBound.addingTimeInterval(43_200)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.line(name, at: noon).write(to: file)
        try FileManager.default.setAttributes([.creationDate: day(made).lowerBound.addingTimeInterval(43_200), .modificationDate: noon], ofItemAtPath: file.path)
        return file
    }

    private static func line(_ text: String, at date: Date) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": text, "sessionId": "invented", "timestamp": Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date), "cwd": "/work/alpha",
            "gitBranch": "main", "entrypoint": "cli", "isSidechain": false, "userType": "external", "version": "9.9.9",
            "parentUuid": "parent", "message": ["role": "user", "content": "heron " + text]
        ] as [String: Any]) + Data("\n".utf8)
    }

    private var adapters: [any SessionAdapter] {
        [ClaudeCodeAdapter(root: run.claudeSessions), CodexSessionAdapter(root: run.codexSessions), PiSessionAdapter(sessionsFolder: run.piSessions),
         GrokBuildAdapter(root: run.grokSessions)]
    }

    @Test func theMarksSayWhatTheReaderHasNotRead() async throws {
        let reader = try ActivityStore(directory: folder), timeline = StoreTimeline(store: try #require(try ActivityStore(forReading: folder)))
        await timeline.publish()
        #expect(timeline.isUnread(day(0)) && timeline.isUnread(day(-400)), "nobody has looked yet, which is not the same as read")
        #expect(timeline.sessions?.note == "Your sessions have not been read yet. Results are incomplete.")

        try session("today", made: 0, changed: 0)
        try session("old", made: -12, changed: -10)
        var during: [[Bool]] = [], said: [String?] = []
        _ = try await reader.ingestSessions(adapters, readers: 1) { @MainActor _, _, _ in
            await timeline.publish()
            during.append([0, -9, -10, -30].map { timeline.isUnread(day($0)) })
            said.append(timeline.sessions?.note)
        }
        #expect(during.first == [false, false, true, true], "today is there, and older ones are not")
        #expect(said.first == "Still reading sessions from \(day(-10).lowerBound.formatted(date: .abbreviated, time: .omitted)) and earlier.")
        await timeline.publish()
        #expect(!timeline.isUnread(day(-400)) && timeline.sessions?.note == nil && timeline.sessions?.unreadableFiles == 0)

        // One that cannot be read marks the days that it can hold, and is counted wherever the owner looks.
        let shut = try session("shut", made: -6, changed: -5)
        try #require(chmod(shut.path, 0) == 0)
        _ = try await reader.ingestSessions(adapters)
        await timeline.publish()
        #expect([-7, -6, -5, -4].map { timeline.mayBeIncomplete(day($0)) } == [false, true, true, false])
        #expect(!timeline.isUnread(day(-6)) && timeline.sessions?.unreadableFiles == 1)
        #expect(timeline.sessions?.note == "1 session file couldn’t be read. Results may be incomplete.")

        // It does not take the totals of every other day away.
        let page = Stage(TimelineView(provider: timeline, landing: .constant(nil)))
        try await page.until { says(page, "1 session file couldn’t be read.") && says(page, "min with recorded events   ·") }
        for _ in 0..<5 { try page.press("Previous") }
        try await page.until { says(page, "1 session file couldn’t be read. Totals may be incomplete.") }
        #expect(!says(page, "min with recorded events   ·"))
    }

    private func says(_ page: Stage, _ text: String) -> Bool { page.elements.contains { $0.label.contains(text) || $0.value.contains(text) } }

    // MARK: The store is open for reading

    /// How many ways this process has to write to the store's file, as the kernel sees it.
    private func writers() throws -> Int {
        let path = try #require(realpath(folder.path, nil))
        defer { free(path) }
        let file = String(cString: path) + "/activity.sqlite", open = openFiles().filter { $0.path == file }
        try #require(!open.isEmpty, "the store is not open at all")
        return open.count { fcntl($0.descriptor, F_GETFL) & O_ACCMODE != O_RDONLY }
    }

    private func bytes() throws -> [Data?] {
        // Closing another descriptor of the file itself would drop SQLite's locks, so a clone of it is read.
        try ["activity.sqlite", "activity.sqlite-wal"].map { name in
            let copy = run.root.appendingPathComponent("copy-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: copy) }
            guard clonefile(folder.appendingPathComponent(name).path, copy.path, 0) == 0 else { return nil }
            return try Data(contentsOf: copy)
        }
    }

    /// Goes through everything the window's models do with the store, and then makes the one change that is allowed.
    @Test func outsideATurnNothingHereCanWriteTheStore() async throws {
        try await offMain { [folder] in
            let store = try ActivityStore(directory: folder)
            try store.ingest([Self.record("one", at: Date.now.milliseconds - 3_600_000)])
            try store.save(Project(id: "garden", name: "Garden"))
        }
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch)
        let turns = try await Launch.window(launch, capture: capture), before = try bytes()
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads())
        capture.coordinator = ingest
        #expect(try writers() == 0)
        let shown = ingest.store
        await #expect(throws: ActivityStoreError.readOnly) { try await offMain { try shown.ingest([Self.record("two")]) } }

        let search = RecollectionModel(ingest: ingest)
        search.words = "heron"
        await search.run()
        await search.open(try #require(try ingest.store.search("heron").first?.id))
        #expect(search.moment != nil)
        let today = try await ingest.timeline.timeline(in: day(-1).lowerBound..<day(0).upperBound)
        _ = try await ingest.timeline.correctionChoices(for: try #require(today.days.flatMap(\.stretches).first))
        await capture.reload()
        await ingest.timeline.publish()
        #expect(try bytes() == before && writers() == 0)

        let used = Weak<ActivityStore>()
        try await turns.change { store in
            #expect(try await self.writers() == 1, "a turn can, so this would have been noticed")
            used.value = store
            _ = try store.ingest([Self.record("two")])
        }
        // SQLite keeps the descriptor for the next turn, because closing it would drop the locks of the connections that
        // read. No connection is left that could use it.
        #expect(used.value == nil)
        let after = try bytes()
        await search.run()
        await ingest.timeline.publish()
        #expect(try bytes() == after && ingest.store.count() == 2)
        #expect(await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true) == .quit)
    }

    // MARK: The reader of this window

    private final class Here {}
    private static let reader = Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent("runir-reader-testrun")

    /// With the reader of a test run, and no other, whatever is beside the program that runs the tests.
    private func reads(program: URL = WindowReadsTests.reader, _ options: String...) -> WindowReads {
        WindowReads(directory: folder, program: .init(file: program, arguments: ["--window"] + options + ["--test-run", run.root.path]))
    }

    /// For what surely comes. The limit only ends a test that is failing anyway.
    private func wait(line: Int = #line, until isSo: () throws -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(40)
        while try !isSo() {
            try #require(.now < limit, "it never came, line \(line)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// There is nothing to show yet, or it is a store of an older Rúnir. Only a reader makes or upgrades one, so it is
    /// started before there is anything on the screen.
    @Test(arguments: ["no store", "an older store"]) func theReaderMakesTheStoreThatTheWindowWaitsFor(_ what: String) async throws {
        try session("today", made: 0, changed: 0)
        if what == "an older store" { try await offMain { [folder] in _ = try ActivityStore(directory: folder, migrations: [StoreSchema.migrations[0]]) } }
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch), reads = reads()
        let turns = try await Launch.window(launch, capture: capture)
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads)
        #expect(try ingest.store.schemaVersion == StoreSchema.migrations.count)
        try await wait { try ingest.store.count() == 1 }
        await reads.stop()
    }

    private nonisolated static func holdOpening() async {
        await #expect(processExitsWith: .success) {
            let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_OLD_WINDOW"]!)
            let run = try TestRunFolder.open(path: root.path, realLocations: [])
            func pause() throws {
                let gate = try FileHandle(forReadingFrom: run.marker)
                try Data().write(to: root.appendingPathComponent("ready"))
                try StoreLock.wait(gate.fileDescriptor)
            }
            if ProcessInfo.processInfo.environment["RUNIR_HOLD_UPGRADE"] != nil {
                _ = try ActivityStore(directory: run.activity, migrations: StoreSchema.migrations, stillWanted: pause)
            } else {
                let old = try ActivityStore(directory: run.activity, migrations: [StoreSchema.migrations[0]])
                try withExtendedLifetime(old, pause)
            }
        }
    }

    @Test func retryOpensAfterTheOlderProcessCloses() async throws {
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch)
        let gate = try FileHandle(forReadingFrom: run.marker)
        try #require(flock(gate.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        setenv("RUNIR_OLD_WINDOW", run.root.path, 1)
        defer { unsetenv("RUNIR_OLD_WINDOW") }
        async let child: Void = Self.holdOpening()
        do {
            defer { try? gate.close() }
            try await wait { FileManager.default.fileExists(atPath: run.root.appendingPathComponent("ready").path) }
            let opening = await Launch.take(launch, capture: capture, raiseOther: { false })
            guard case .retryUpgrade(let words) = opening else { Issue.record("No Retry for: \(opening)"); return }
            #expect(words.contains("Close the other Rúnir window"))
        }
        await child
        guard case .window(let turns) = await Launch.take(launch, capture: capture, raiseOther: { false }) else {
            Issue.record("Retry did not open the window"); return
        }
        await turns.settle()
        try await offMain { [folder] in
            _ = try ActivityStore(forReader: folder)
            #expect(try ActivityStore(forReading: folder)?.schemaVersion == 2)
        }
    }

    @Test func openingSaysWhenAnotherProcessIsUpgrading() async throws {
        try await offMain { [folder] in _ = try ActivityStore(directory: folder, migrations: [StoreSchema.migrations[0]]) }
        let gate = try FileHandle(forReadingFrom: run.marker)
        try #require(flock(gate.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
        setenv("RUNIR_OLD_WINDOW", run.root.path, 1)
        setenv("RUNIR_HOLD_UPGRADE", "1", 1)
        defer { unsetenv("RUNIR_OLD_WINDOW"); unsetenv("RUNIR_HOLD_UPGRADE") }
        async let child: Void = Self.holdOpening()
        let reads = reads(program: URL(fileURLWithPath: "/usr/bin/true"))
        let collision = AsyncStream<Void>.makeStream()
        let opening: Task<ActivityStore, Error>
        do {
            defer { try? gate.close() }
            try await wait { FileManager.default.fileExists(atPath: run.root.appendingPathComponent("ready").path) }
            opening = Task {
                try await reads.open { folder in
                    let report = StoreLock.onContention
                    return try StoreLock.$onContention.withValue({
                        report?()
                        DispatchQueue.main.async { collision.continuation.yield(()) }
                    }) { try ActivityStore(forReading: folder) }
                }
            }
            var events = collision.stream.makeAsyncIterator()
            _ = await events.next()
            #expect(reads.openingWait == "Waiting for Rúnir to finish opening the activity store…")
        }
        await child
        #expect(try await opening.value.schemaVersion == 2)
        #expect(reads.openingWait == nil)
    }

    /// An older window can get in after this window has its seat but before its reader opens the store.
    private nonisolated static func upgradeOnPing() async {
        await #expect(processExitsWith: .success) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_UPGRADE_STORE"]!)
            let link = try ReaderLink(directory: folder), role = try link.waitForRole(startedBy: .login)
            let ping = DispatchSemaphore(value: 0)
            let heard = try link.onPing(queue: .global()) { ping.signal() }
            defer { withExtendedLifetime((role, heard)) {} }
            while true {
                do { _ = try ActivityStore(forReader: folder); return }
                catch ActivityStoreError.oldStoreInUse { try role.publish(.standingBy, flags: .olderWindow) }
                guard await offMain({ ping.wait(timeout: .now() + 40) == .success }) else { throw CocoaError(.fileReadUnknown) }
            }
        }
    }

    @Test func retryAsksTheWaitingReaderToUpgrade() async throws {
        let reads = reads(program: URL(fileURLWithPath: "/usr/bin/true"))
        let old = try await offMain { [folder] in
            try OSAllocatedUnfairLock<ActivityStore?>(initialState: ActivityStore(directory: folder, migrations: [StoreSchema.migrations[0]]))
        }
        setenv("RUNIR_UPGRADE_STORE", folder.path, 1)
        defer { unsetenv("RUNIR_UPGRADE_STORE") }
        async let child: Void = Self.upgradeOnPing()
        let monitor = ReaderMonitor(directory: folder)
        while try await monitor.sample(ping: false).status?.flags != .olderWindow { try await Task.sleep(for: .milliseconds(5)) }
        let opening = Task { try await reads.open { try ActivityStore(forReading: $0) } }
        defer { opening.cancel() }
        try await wait { reads.health == .notUpdating(.flags(.olderWindow)) }
        #expect(reads.canRetryUpgrade, "The waiting window offers no Retry")
        await offMain { old.withLock { $0 = nil } }
        reads.retry()
        await child
        #expect(try await opening.value.schemaVersion == 2)
        await reads.stop()
    }

    /// Neither goes away by itself, and no reader can do anything about them. Each is said in its own words, at the first
    /// look and if it turns up only when the store is opened.
    @Test(arguments: ["newer", "no lock"]) func aStoreThatCannotBeOpenedIsRefusedInWordsAndNoReaderIsStarted(_ what: String) async throws {
        let steps = StoreSchema.migrations, lock = folder.appendingPathComponent("activity.writer")
        if what == "no lock" {
            setenv("RUNIR_UPGRADE_STORE", folder.path, 1)
            defer { unsetenv("RUNIR_UPGRADE_STORE") }
            await #expect(processExitsWith: .success) {
                let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_UPGRADE_STORE"]!)
                _ = try ActivityStore(directory: directory, migrations: [StoreSchema.migrations[0]])
                _ = try ActivityStore(forReader: directory)
            }
            try FileManager.default.removeItem(at: lock)
        } else {
            try await offMain { [folder] in _ = try ActivityStore(directory: folder, migrations: steps + ["CREATE TABLE later(x INTEGER) STRICT"]) }
        }
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch), before = try bytes()
        let words = what == "newer" ? "This Rúnir is older than its store. Nothing was changed. Open the newer Rúnir instead."
            : "The activity store is missing a lock file. Quit Rúnir and ask for help repairing the store. Don’t delete it. Items you asked Rúnir to forget could come back."
        guard case .refused(let why) = await Launch.take(launch, capture: capture, raiseOther: { false }) else { Issue.record("not refused"); return }
        #expect(why == words)

        let started = run.root.appendingPathComponent("started")
        let reads = WindowReads(directory: folder, program: .init(file: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [started.path]))
        let thrown = await #expect(throws: ActivityStoreError.self) { try await reads.open { try ActivityStore(forReading: $0) } }
        #expect(IngestCoordinator.reason(try #require(thrown)) == words)
        await reads.stop()
        #expect(try !FileManager.default.fileExists(atPath: started.path) && bytes() == before)
    }

    /// A program in the reader's place that only writes down that it ran, and ends.
    private func noting(_ file: URL) -> WindowReads.Program {
        .init(file: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo started >> \"$0\"", file.path])
    }
    private func starts(_ file: URL) -> Int {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    /// Somebody else may read, such as the reader that macOS starts. Then the window starts none, until that one has gone.
    @Test func theWindowStartsAReaderOnlyWhileNobodyReads() async throws {
        let file = run.root.appendingPathComponent("starts"), reads = WindowReads(directory: folder, program: noting(file))
        var role: ReaderRole? = try await offMain { [folder] in
            _ = try ActivityStore(directory: folder)
            return try ReaderLink(directory: folder).waitForRole(startedBy: .login)
        }
        reads.start()
        // Two looks.
        try await Task.sleep(for: .seconds(2.5))
        #expect(starts(file) == 0)
        withExtendedLifetime(role) {}
        role = nil
        try await wait { starts(file) > 0 }
        await reads.stop()
    }

    /// Three in five minutes, and then no more until the owner says so.
    @Test func aReaderThatKeepsEndingIsGivenUpUntilTheOwnerTriesAgain() async throws {
        let file = run.root.appendingPathComponent("starts"), reads = WindowReads(directory: folder, program: noting(file))
        try await offMain { [folder] in _ = try ActivityStore(directory: folder) }
        reads.start()
        try await wait { if case .notUpdating(.stopped, _) = reads.health { true } else { false } }
        #expect(starts(file) == 3)
        try await Task.sleep(for: .seconds(5))
        #expect(starts(file) == 3)
        reads.retry()
        #expect(reads.health == .checking)
        // As late as if the owner had waited for half a minute: the new one has been there for less.
        reads.judge(at: .now + .seconds(27))
        #expect(reads.health == .checking)
        try await wait { starts(file) == 6 }
        await reads.stop()
    }

    private func append(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Self.line(text, at: .now))
        try handle.close()
    }

    /// A window as the app opens it, following its reader.
    private func opened(_ reads: WindowReads, _ launch: TestRunLaunch? = nil) async throws -> (turns: WindowTurn, ingest: IngestCoordinator, capture: CaptureModel) {
        let launch = launch ?? .testRun(run), capture = Launch.captureModel(launch)
        let turns = try await Launch.window(launch, capture: capture)
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads)
        capture.coordinator = ingest
        ingest.start()
        // It reads the capture folder first, and there is one change at a time.
        try await wait { ingest.progress == nil }
        return (turns, ingest, capture)
    }

    /// The whole way, with a reader that is another process and a window that has no pass of its own.
    @Test func whatIsWrittenToASessionComesToTheScreenByItself() async throws {
        let file = try session("first", made: 0, changed: 0), reads = reads("--minute", "8000")
        let (_, ingest, _) = try await opened(reads), search = RecollectionModel(ingest: ingest)
        search.words = "heron"
        try await wait { reads.health == .upToDate }
        await search.run()
        #expect(texts(search) == ["heron first"])
        let before = search.request
        try append("second", to: file)
        try await wait { search.request != before }
        await search.run()
        #expect(texts(search) == ["heron first", "heron second"])

        try #require(chmod(try session("shut", made: -3, changed: -3).path, 0) == 0)
        try await wait { reads.health == .upToDateExcept(unreadable: 1) }
        await reads.stop()
    }

    // MARK: The invented capture folder of a test run

    /// Filled as a test run is, and opened as the app does it. The reader reads the sessions and knows nothing of the capture
    /// folder. The window reads that one, in a turn, because nothing else here can write the store.
    @Test func aTestRunShowsWhatWasCapturedWhichTheWindowReadsWhenItOpens() async throws {
        var plan = TestRunFiller.Plan()
        (plan.events, plan.sessionRecords, plan.days) = (300, 90, 7)
        let made = try TestRunFolder.create(path: run.root.appendingPathComponent("filled").path, realLocations: [])
        let filled = try await offMain { [plan] in try TestRunFiller.fill(made, plan: plan) }
        let launch = TestRunLaunch.testRun(made), capture = Launch.captureModel(launch)
        let reads = WindowReads(directory: made.activity, program: .init(file: Self.reader, arguments: ["--window", "--test-run", made.root.path]))
        let turns = try await Launch.window(launch, capture: capture)
        reads.start()
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads)
        capture.coordinator = ingest
        try await wait { reads.health == .upToDate }
        #expect(try ingest.store.recordedSources() == ["claude-code", "codex", "grok-build", "pi"], "the reader has read all there is for it")

        ingest.start()
        try await wait { try ingest.store.recordedSources().contains("capture") && ingest.progress == nil }
        let id = try #require(try ingest.store.records(matching: ActivityFilter(sources: ["capture"])).first { $0.appID != nil }?.id)
        let search = RecollectionModel(ingest: ingest)
        await search.open(id)
        #expect(search.moment?.item.id == id && ingest.cleanupProblem == nil && !ingest.finishingCapture)

        // Some of the same sessions name T3 Code, or are linked to it in the invented T3 store that the reader reads. The window
        // offers it as a source, shows all four harnesses under it, each item once, and each source has as much as before.
        search.words = "invented"
        search.filters.source = "t3-code"
        await search.run()
        #expect(search.sources == ["capture", "claude-code", "codex", "grok-build", "pi", "t3-code"])
        let marked = if case .found(let results) = search.outcome { results.matches.map(\.item) } else { [RecollectionItem]() }
        #expect(Set(marked.map(\.source)) == ["claude-code", "codex", "grok-build", "pi"])
        #expect(Set(marked.map(\.id)).count == marked.count, "an item is shown once")
        #expect(marked.allSatisfy { $0.origin.hasPrefix("T3 Code · \($0.source.title) · ") })
        let claude = try ingest.store.records(matching: ActivityFilter(sources: ["claude-code"]))
        #expect(claude.count == 90 && Set(claude.map(\.startedFrom)) == ["cli", "t3-code"])
        let others: [(String, SourceID)] = [("Codex", "codex"), ("Pi", "pi"), ("Grok Build", "grok-build")]
        for (name, source) in others {
            let expected = try #require(filled.otherSources.first { $0.name == name })
            #expect(try ingest.store.count(matching: ActivityFilter(sources: [source])) == expected.records, "\(name) has all its records")
        }
        #expect(!FileManager.default.fileExists(atPath: made.activity.appendingPathComponent("owner-change").path))
        await ingest.stop()
    }

    /// In the reader's place, in this process: holds the role, says what it is told to and stores nothing.
    private final class Stand: @unchecked Sendable {
        private let lock = NSLock()
        private var says: (phase: ReaderPhase, flags: ReaderFlags)? = (.current, [])
        private var unanswered = 0
        private var role: ReaderRole?
        private var pings: ReaderSubscription?

        /// Not on the main thread.
        init(_ folder: URL) throws {
            let link = try ReaderLink(directory: folder), role = try link.waitForRole(startedBy: .login)
            self.role = role
            pings = try link.onPing(queue: DispatchQueue(label: "stand")) { [weak self] in self?.answer() }
        }
        private func answer() {
            let (word, role) = lock.withLock {
                if says == nil { unanswered += 1 }
                return (says, self.role)
            }
            if let word { try? role?.publish(word.phase, flags: word.flags) }
        }
        /// Nil: nothing more, as one that hangs.
        func say(_ phase: ReaderPhase?, _ flags: ReaderFlags = []) { lock.withLock { says = phase.map { ($0, flags) } } }
        var pingsWithoutAnAnswer: Int { lock.withLock { unanswered } }
    }

    private func standing() async throws -> Stand {
        let reader = try await offMain { [folder] in try ActivityStore(directory: folder) }
        _ = try await reader.ingestSessions(adapters)
        return try await offMain { [folder] in try Stand(folder) }
    }

    /// It is never said longer than five seconds after the last sign, and not while the store is being changed.
    @Test func upToDateIsSaidOnlyWhileItIsCertain() async throws {
        let stand = try await standing(), reads = reads(), (turns, _, _) = try await opened(reads)
        try await wait { reads.health == .upToDate }
        try await turns.change { @MainActor _ in try await wait { reads.health == .checking } }
        try await wait { reads.health == .upToDate }

        stand.say(nil)
        try await wait { reads.health == .checking }
        #expect(stand.pingsWithoutAnAnswer == 2, "a third one is asked for six seconds after the last sign")
        stand.say(.current, .diskFull)
        try await wait { reads.health == .notUpdating(.flags(.diskFull)) }
        await reads.stop()
    }

    /// Without the file that names the reader's words there is nothing to judge.
    @Test func aReaderThatCannotBeLookedForIsNotCheckedForEver() async throws {
        let reads = reads(program: URL(fileURLWithPath: "/usr/bin/true"))
        try await offMain { [folder] in _ = try ActivityStore(directory: folder) }
        try FileManager.default.removeItem(at: folder.appendingPathComponent("activity.reader"))
        reads.start()
        reads.judge(at: .now + .seconds(29))
        #expect(reads.health == .checking)
        reads.judge(at: .now + .seconds(31))
        #expect(reads.health == .notUpdating(.noAnswer))
        await reads.stop()
    }

    // MARK: In words

    @Test func theTopBarSaysHowTheReaderStands() {
        func words(_ health: ReaderHealth, unreadable: Int = 0, folders: Int? = nil, hidesTimes: Bool = false) -> String {
            ReaderWords(health, unreadableFiles: unreadable, foldersWithoutProject: folders, hidesTimes: hidesTimes).all
        }
        #expect(words(.upToDate) == "Up to date")
        #expect(words(.upToDateExcept(unreadable: 1), unreadable: 1) == "Up to date · 1 session file couldn’t be read")
        #expect(words(.checking, unreadable: 12) == "Checking… · 12 session files couldn’t be read")
        // A pass that has just begun and has nothing to read.
        #expect(words(.reading(filesLeft: 0)) == "Reading…")
        #expect(words(.reading(filesLeft: 1)) == "Reading · 1 file left")
        #expect(words(.reading(filesLeft: 1_200)) == "Reading · \(1_200.formatted()) files left")
        let newest = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(words(.notUpdating(.stopped, newestRecord: newest)) == "Not updating · the reader stopped · newest item \(newest.formatted(date: .abbreviated, time: .shortened))")
        #expect(words(.notUpdating(.stopped, newestRecord: newest), hidesTimes: true) == "Not updating · the reader stopped")
        #expect(words(.notUpdating(.noAnswer)) == "Not updating · the reader doesn’t answer")
        let reasons: [(ReaderFlags, String)] = [
            (.diskFull, "the disk is full"), (.cannotWrite, "the store can’t be written"), (.newerStore, "this Rúnir is older than its store"),
            (.olderWindow, "close the other Rúnir window"), (.sourceStalled, "a session folder can’t be read"),
            (.programReplaced, "the reader was replaced and starts again"), (ReaderFlags(rawValue: 1 << 9), "the reader has a problem")
        ]
        for (flag, reason) in reasons { #expect(words(.notUpdating(.flags(flag))) == "Not updating · " + reason) }
        #expect(words(.notUpdating(.flags([.sourceStalled, .diskFull]))) == "Not updating · the disk is full", "what the owner can do something about first")
        // The owner has not allowed it, which is no fault.
        #expect(words(.upToDate, folders: 3) == "Up to date · 3 folders without a project")
        #expect(words(.upToDate, folders: 0) == "Up to date")
    }

    /// Beside the capture agent's state, and where a search that finds nothing says what may be missing.
    @Test func theReaderIsPartOfWhatTheWindowSays() async throws {
        try session("today", made: 0, changed: 0)
        let stand = try await standing(), reads = reads(), (_, ingest, _) = try await opened(reads)
        func says(_ text: String) -> Bool { ingest.status(agent: "Paused").contains(text) }
        try await wait { says("Paused · Up to date") }
        #expect(ingest.readingNote == nil && ingest.problem == nil && !ingest.pendingErasure)

        stand.say(.current, .checksNotAllowed)
        try await wait { says("1 folder without a project") }
        stand.say(.reading)
        try await wait { ingest.readingNote == "Reading…" }
        stand.say(.current, .diskFull)
        try await wait { ingest.problem == "Not updating · the disk is full" }
        #expect(says("Not updating · the disk is full"))

        // What a Forget could not clear at once is for the reader to clear.
        let writer = try await offMain { [folder] in try ActivityStore(directory: folder) }
        try await offMain { try writer.locked { try writer.database.execute("INSERT INTO erasures DEFAULT VALUES") } }
        try await wait { ingest.pendingErasure && says("Clearing removed items from Rúnir’s store") }
        try await offMain { _ = try writer.finishErasing() }
        try await wait { !ingest.pendingErasure }
        await reads.stop()
    }

    // MARK: Changes of this window

    private var mark: URL { folder.appendingPathComponent("owner-change") }
    private var hasMark: Bool { FileManager.default.fileExists(atPath: mark.path) }

    /// The window opened with an invented capture folder, from which three apps were read before.
    private func openedWithCapture(_ reads: WindowReads, openStore: @escaping CaptureSettings.StoreOpener = { try EventStore(directory: $0) },
                                   captureRetry: Duration = .seconds(60)) async throws -> (turns: WindowTurn, ingest: IngestCoordinator, capture: CaptureModel) {
        let captured = try removedAfterTest(makeLargeStore(count: 4, appEvents: 2)), settings = CaptureSettings(directory: captured, openStore: openStore, unsavedStore: MemoryUnsavedStore())
        for (id, name) in [("target", "Target App"), ("other2", "Other 2"), ("other3", "Other 3")] {
            try settings.setDecision(bundleID: "dev.example." + id, name: name, .allow)
        }
        let before = try await offMain { [folder] in try ActivityStore(directory: folder) }
        await IngestCoordinator(store: before, adapters: [], capture: settings).run()
        let capture = CaptureModel(settings: settings), turns = WindowTurn(window: try await offMain { [folder] in try StoreWindow(directory: folder) }, adapters: adapters, capture: settings)
        await turns.settle()
        let ingest = IngestCoordinator(store: try await reads.open { try ActivityStore(forReading: $0) }, adapters: adapters, capture: settings,
                                       captureRetry: captureRetry, turns: turns)
        await ingest.prepare()
        await reads.follow(ingest.timeline)
        ingest.reads = reads
        capture.coordinator = ingest
        await capture.prepare()
        ingest.start()
        // It reads the capture folder first, and there is one change at a time.
        try await wait { ingest.progress == nil }
        return (turns, ingest, capture)
    }

    /// The reader goes on reading before and after, and stands aside for it. What was captured and not forgotten comes back
    /// though the window reads nothing.
    @Test func aForgetBesideTheReaderLeavesTheRestToBeSeen() async throws {
        let file = try session("first", made: 0, changed: 0), reads = reads("--minute", "8000"), (_, ingest, capture) = try await openedWithCapture(reads)
        try await wait { reads.health == .upToDate }
        await capture.reload()
        try #require(capture.snapshot.seenApps.count == 3 && !ingest.finishingCapture)
        let result = try await ingest.forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max))
        #expect(result.removed == 2 && !ingest.isHidden && !hasMark)
        #expect(!ingest.finishingCapture && ingest.cleanupProblem == nil)
        await capture.reload()
        #expect(capture.snapshot.seenApps.count == 2)
        #expect(try ingest.store.recordedSources().contains("capture"))
        try append("second", to: file)
        try await wait { try ingest.store.search("second").count == 1 }
        await ingest.stop()
    }

    /// The Forget itself makes the capture store look as if there were something to do. Its own turn sees to that.
    @Test func whileTheOwnersForgetIsUnderWayNothingElseAsksForATurn() async throws {
        let stand = try await standing(), gate = IngestGate()
        defer { withExtendedLifetime(stand) {} }
        let (_, ingest, _) = try await openedWithCapture(reads(), openStore: { folder in
            let store = try EventStore(directory: folder)
            nonisolated(unsafe) var isFirst = true
            store.watching { if $0 == "merge", isFirst { isFirst = false; gate.pause() } }
            return store
        })
        let forget = Task { try await ingest.forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)) }
        await gate.wait()
        // Two looks.
        try await Task.sleep(for: .seconds(2.5))
        #expect(ingest.progress == "Removing activity…" && ingest.updateProblem == nil)
        gate.release.signal()
        #expect(try await forget.value.removed == 2)
        #expect(ingest.updateProblem == nil && !ingest.isHidden)
        await ingest.stop()
    }

    /// Each try stops the reader and has every screen ask again. So it is tried again when there is news, or after a while.
    @Test func aRecoveryThatKeepsFailingDoesNotCauseWorkEverySecond() async throws {
        let stand = try await standing(), tries = LockedCounter(), works = LockedCounter()
        defer { withExtendedLifetime(stand) {} }
        let (_, ingest, capture) = try await openedWithCapture(reads(), openStore: {
            tries.increment()
            guard works.value > 0 else { throw MinniError.database("unavailable") }
            return try EventStore(directory: $0)
        })
        let settings = capture.settings, marker = ingest.store.captureCleanup.marker
        try await offMain { try settings.markCleanup(at: marker) }
        try await wait { tries.value > 0 && ingest.progress == nil }
        try await Task.sleep(for: .seconds(3.5))
        #expect(tries.value == 1 && ingest.finishingCapture)
        let said = try #require(capture.snapshot.storeProblem)
        #expect(said.contains("couldn’t finish") && said.contains("try again"))

        works.increment()
        try await offMain { _ = try EventStore(directory: settings.directory).forgetApp("dev.example.target") }
        try await wait { !ingest.finishingCapture && ingest.progress == nil }
        #expect(try tries.value == 2 && capturedApps(in: ingest.store) == ["dev.example.other2", "dev.example.other3"])
        #expect(ingest.updateProblem == nil)
        await ingest.stop()
    }

    /// Nothing has to happen for a full disk to have room again.
    @Test func aRecoveryThatFailedIsTriedAgainByItself() async throws {
        let stand = try await standing(), works = LockedCounter()
        defer { withExtendedLifetime(stand) {} }
        let (_, ingest, capture) = try await openedWithCapture(reads(), openStore: {
            guard works.value > 0 else { throw MinniError.database("unavailable") }
            return try EventStore(directory: $0)
        }, captureRetry: .seconds(2))
        let settings = capture.settings, marker = ingest.store.captureCleanup.marker
        try await offMain { try settings.markCleanup(at: marker) }
        try await wait { ingest.cleanupProblem?.contains("try again") == true && ingest.progress == nil }
        works.increment()
        try await wait { !ingest.finishingCapture }
        #expect(try capturedApps(in: ingest.store).count == 4)
        await ingest.stop()
    }

    /// Nothing is hidden then, so nothing else would say that there is still something to do.
    @Test func aReadThatGotNoTurnAtOpeningIsTriedAgain() async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 2, appEvents: 2)), settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let stand = try await standing(), turns = WindowTurn(window: try await offMain { [folder] in try StoreWindow(directory: folder) }, adapters: [], capture: settings)
        defer { withExtendedLifetime(stand) {} }
        await turns.settle()
        let ingest = IngestCoordinator(store: try #require(try ActivityStore(forReading: folder)), adapters: [], capture: settings,
                                       captureRetry: .seconds(2), turns: turns)
        await ingest.prepare()
        let hasRoom = LockedCounter()
        StoreWindow.$onStep.withValue({ if $0 == .create, hasRoom.value == 0 { throw POSIXError(.ENOSPC) } }) { ingest.start() }
        try await wait { ingest.progress == nil }
        #expect(ingest.updateProblem == "Capture · The disk is full. Nothing was changed.")
        hasRoom.increment()
        try await wait { try capturedApps(in: ingest.store).count == 2 && ingest.updateProblem == nil }
        await ingest.stop()
    }

    /// The window opened on a capture folder of which nothing has been read, with one app that may be.
    private func openedUnread(captureRetry: Duration, before start: (URL) throws -> Void) async throws -> (ingest: IngestCoordinator, captured: URL) {
        let captured = try removedAfterTest(makeLargeStore(count: 2, appEvents: 2)), settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        _ = try await offMain { [folder] in try ActivityStore(directory: folder) }
        let turns = WindowTurn(window: try await offMain { [folder] in try StoreWindow(directory: folder) }, adapters: [], capture: settings)
        await turns.settle()
        let ingest = IngestCoordinator(store: try #require(try ActivityStore(forReading: folder)), adapters: [], capture: settings,
                                       captureRetry: captureRetry, turns: turns)
        await ingest.prepare()
        try start(captured)
        return (ingest, captured)
    }

    /// It had its turn, and what was in the way then is over. No Forget is pending that would ask for another one.
    @Test func aFirstReadThatFailedInItsTurnIsTriedAgain() async throws {
        var whole = Data()
        let (ingest, captured) = try await openedUnread(captureRetry: .seconds(2)) {
            let config = $0.appendingPathComponent("config.json")
            whole = try Data(contentsOf: config)
            try Data("not settings".utf8).write(to: config)
        }
        ingest.start()
        try await wait { ingest.progress == nil }
        #expect(ingest.updateProblem == "Capture · The capture settings cannot be read")
        try whole.write(to: captured.appendingPathComponent("config.json"))
        try await wait { try capturedApps(in: ingest.store).count == 2 && ingest.updateProblem == nil }
        await ingest.stop()
    }

    /// It stays as it is however often it is read, so nothing is to be had from another turn.
    @Test func anItemThatCannotBeUnderstoodIsSaidAndAsksForNoOtherTurn() async throws {
        let (ingest, _) = try await openedUnread(captureRetry: .milliseconds(500)) {
            var db: OpaquePointer?
            try #require(sqlite3_open($0.appendingPathComponent("minni.sqlite").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(db, "UPDATE events SET flags='not a list' WHERE id='e0'", nil, nil, nil) == SQLITE_OK)
        }
        let taken = LockedCounter()
        StoreWindow.$onStep.withValue({ if $0 == .work { taken.increment() } }) { ingest.start() }
        try await wait { ingest.progress == nil }
        // Three looks.
        try await Task.sleep(for: .seconds(3.5))
        #expect(taken.value == 1 && ingest.updateProblem == "Capture · 1 malformed items")
        #expect(try capturedApps(in: ingest.store).count == 1)
        await ingest.stop()
    }

    /// The look before the turn still found the right folder. Compared with the other one, every copy would be gone from its source.
    @Test func aFolderSwappedOnceTheTurnHasBegunIsNotTakenForTheOneThatWasThere() async throws {
        let (ingest, captured) = try await openedUnread(captureRetry: .seconds(60)) { _ in }
        let writer = try await offMain { [folder] in try ActivityStore(directory: folder) }
        await IngestCoordinator(store: writer, adapters: [], capture: CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())).run()
        let before = try everyRecord(in: ingest.store), away = removedAfterTest(run.root.appendingPathComponent("away")), swaps = LockedCounter()
        try #require(before.count == 2)
        let other = try makeLargeStore(count: 5, appEvents: 0)
        StoreWindow.$onStep.withValue({ step in
            guard step == .work, swaps.value == 0 else { return }
            swaps.increment()
            try FileManager.default.moveItem(at: captured, to: away)
            try FileManager.default.moveItem(at: other, to: captured)
        }) { ingest.start() }
        try await wait { ingest.progress == nil }
        try #require(FileManager.default.fileExists(atPath: away.path))
        try await wait { ingest.updateProblem == IngestCoordinator.otherFolder }
        #expect(try everyRecord(in: ingest.store) == before)
        #expect(CaptureSettings(directory: captured).matchCount(.init(target: .everything, start: 0, end: .max)) == 5)
        await ingest.stop()
    }

    /// The owner confirms a Forget in the moment in which the window opens. That goes first, and the capture folder is read after it.
    @Test func aForgetConfirmedAsTheWindowOpensGoesBeforeTheRead() async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 4, appEvents: 2)), settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.other2", name: "Other 2", .allow)
        let stand = try await standing(), turns = WindowTurn(window: try await offMain { [folder] in try StoreWindow(directory: folder) }, adapters: [], capture: settings)
        defer { withExtendedLifetime(stand) {} }
        await turns.settle()
        let ingest = IngestCoordinator(store: try #require(try ActivityStore(forReading: folder)), adapters: [], capture: settings, turns: turns)
        await ingest.prepare()
        ingest.start()
        let request = ForgetRequest(target: .site("none.example"), start: 0, end: .max), confirmedMs = try #require(try ingest.confirm(request))
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(ingest.updateProblem == nil, "it only has to wait")
        _ = try await ingest.forget(request, confirmedMs: confirmedMs)
        // Only a read after the Forget can find this one.
        try settings.setDecision(bundleID: "dev.example.other3", name: "Other 3", .allow)
        try await wait { try capturedApps(in: ingest.store) == ["dev.example.other2", "dev.example.other3"] }
        await ingest.stop()
    }

    /// The capture folder goes after its Forget was seen and before the window had its turn. Nothing there says any more that
    /// something was forgotten, and the copies of it are still stored.
    @Test(arguments: ["gone", "replaced"]) func whatWasForgottenOutsideStaysHiddenWhenTheFolderGoesBeforeTheTurn(_ how: String) async throws {
        let stand = try await standing(), (_, ingest, capture) = try await openedWithCapture(reads())
        defer { withExtendedLifetime(stand) {} }
        let captured = capture.settings.directory, away = removedAfterTest(run.root.appendingPathComponent("away")), before = try everyRecord(in: ingest.store)
        let path = try #require(realpath(folder.path, nil))
        defer { free(path) }
        let gate = try StoreLock(.writer, in: String(cString: path))
        try gate.acquire(blocking: false)
        try await offMain { _ = try EventStore(directory: captured).forgetApp("dev.example.target") }
        try await wait { ingest.finishingCapture }
        try await offMain {
            try FileManager.default.moveItem(at: captured, to: away)
            if how == "replaced" { try FileManager.default.moveItem(at: makeLargeStore(count: 6, appEvents: 3), to: captured) }
        }
        // Two looks before the turn, and two after it.
        for _ in 0..<2 {
            try await Task.sleep(for: .seconds(2.5))
            #expect(try capturedApps(in: ingest.store) == [])
            gate.release()
        }
        #expect(ingest.updateProblem == IngestCoordinator.needsOriginalFolder)
        #expect(try everyRecord(in: ingest.store) == before, "hidden, and not removed")

        try await offMain {
            if how == "replaced" { try FileManager.default.removeItem(at: captured) }
            try FileManager.default.moveItem(at: away, to: captured)
        }
        try await wait { !ingest.finishingCapture && ingest.progress == nil }
        #expect(try capturedApps(in: ingest.store) == ["dev.example.other2", "dev.example.other3"])
        #expect(ingest.updateProblem == nil && !ingest.store.captureCleanup.marked)
        await ingest.stop()
    }

    /// The owner's own Forget of sessions waits for its turn meanwhile, and no marker may be put down. The window has seen the
    /// other one all the same.
    @Test func whatWasForgottenOutsideDuringTheOwnersForgetStaysHiddenWhenTheFolderGoes() async throws {
        let stand = try await standing(), (turns, ingest, capture) = try await openedWithCapture(reads())
        defer { withExtendedLifetime(stand) {} }
        let captured = capture.settings.directory, away = removedAfterTest(run.root.appendingPathComponent("away")), before = try everyRecord(in: ingest.store)
        let path = try #require(realpath(folder.path, nil))
        defer { free(path) }
        let gate = try StoreLock(.writer, in: String(cString: path))
        try gate.acquire(blocking: false)
        let forgetting = Task { try await ingest.forget(.source("codex")) }
        try await wait { turns.forget != nil }
        try await offMain { _ = try EventStore(directory: captured).forgetApp("dev.example.target") }
        // Two looks.
        try await Task.sleep(for: .seconds(2.5))
        try await offMain { try FileManager.default.moveItem(at: captured, to: away) }
        gate.release()
        _ = try await forgetting.value
        try await wait { turns.isFree && !ingest.isHidden }
        #expect(try capturedApps(in: ingest.store) == [])
        try await wait { ingest.updateProblem == IngestCoordinator.needsOriginalFolder }
        #expect(try capturedApps(in: ingest.store) == [])
        #expect(try everyRecord(in: ingest.store) == before, "hidden, and not removed")

        try await offMain { try FileManager.default.moveItem(at: away, to: captured) }
        try await wait { !ingest.finishingCapture && ingest.progress == nil }
        #expect(try capturedApps(in: ingest.store) == ["dev.example.other2", "dev.example.other3"])
        #expect(ingest.updateProblem == nil && !ingest.store.captureCleanup.marked)
        await ingest.stop()
    }

    /// The activity folder takes no new file, as on a full disk. Once it does, the marker is there for the next window, though
    /// the capture folder has gone.
    @Test func whatWasForgottenOutsideStaysHiddenWhenTheMarkerCannotBeWrittenAndTheFolderGoes() async throws {
        let stand = try await standing(), (_, ingest, capture) = try await openedWithCapture(reads())
        defer { withExtendedLifetime(stand) {} }
        let captured = capture.settings.directory, away = removedAfterTest(run.root.appendingPathComponent("away")), before = try everyRecord(in: ingest.store)
        try #require(chmod(folder.path, 0o500) == 0)
        defer { chmod(folder.path, 0o700) }
        try await offMain { _ = try EventStore(directory: captured).forgetApp("dev.example.target") }
        // Two looks.
        try await Task.sleep(for: .seconds(2.5))
        let cleanup = ingest.store.captureCleanup
        try #require(!cleanup.hasMarker)
        try await offMain { try FileManager.default.moveItem(at: captured, to: away) }
        try await wait { ingest.cleanupProblem == IngestCoordinator.needsOriginalFolder }
        #expect(try capturedApps(in: ingest.store) == [])
        #expect(try everyRecord(in: ingest.store) == before, "hidden, and not removed")
        try #require(chmod(folder.path, 0o700) == 0)
        try await wait { cleanup.hasMarker }
        await ingest.stop()
    }

    /// Another folder takes the place of the one this window has read, and a Forget in it makes it look as if there were something
    /// to do. Compared with that one, all that is stored would be gone from its source.
    @Test func aFolderInThePlaceOfTheCaptureFolderIsNotReadAndCostsNothing() async throws {
        let stand = try await standing(), (_, ingest, capture) = try await openedWithCapture(reads())
        defer { withExtendedLifetime(stand) {} }
        let captured = capture.settings.directory, original = removedAfterTest(run.root.appendingPathComponent("original"))
        let before = try everyRecord(in: ingest.store)
        try #require(before.count == 4)
        try await offMain {
            let other = try makeLargeStore(count: 6, appEvents: 3)
            _ = try EventStore(directory: other).forgetApp("dev.example.target")
            try FileManager.default.moveItem(at: captured, to: original)
            try FileManager.default.moveItem(at: other, to: captured)
        }
        try await wait { ingest.finishingCapture }
        // Two looks.
        try await Task.sleep(for: .seconds(2.5))
        #expect(try everyRecord(in: ingest.store) == before)
        #expect(ingest.updateProblem == IngestCoordinator.otherFolder)
        #expect(capture.settings.matchCount(.init(target: .everything, start: 0, end: .max)) == 3)

        try await offMain {
            try FileManager.default.removeItem(at: captured)
            try FileManager.default.moveItem(at: original, to: captured)
        }
        try await wait { !ingest.finishingCapture && ingest.updateProblem == nil }
        #expect(try everyRecord(in: ingest.store) == before && capturedApps(in: ingest.store).count == 4)
        await ingest.stop()
    }

    /// It keeps the reader from writing, so nothing would ever be read again.
    @Test func aMarkThatWouldNotGoIsTriedAgainByItself() async throws {
        try session("first", made: 0, changed: 0)
        let stand = try await standing()
        let reads = WindowReads(directory: folder, program: .init(file: URL(fileURLWithPath: "/usr/bin/true"), arguments: []), changePatience: .seconds(4))
        let (turns, ingest, _) = try await openedWithCapture(reads), path = mark.path
        defer { chflags(path, 0) }
        try await wait { reads.health == .upToDate }
        try await turns.change { _ in chflags(path, UInt32(UF_IMMUTABLE)) }
        stand.say(.standingAside)
        #expect(turns.leftover == .mark && hasMark)
        // A moment is nothing to speak of. After longer the window says why nothing is read.
        try await wait { reads.health == .checking }
        try await wait { reads.health == .notUpdating(.unfinishedChange) }
        #expect(ingest.status(agent: "Paused").contains("Not updating · waiting for an unfinished change · Rúnir keeps trying"))
        chflags(path, 0)
        try await wait { !hasMark && turns.leftover == nil }
        stand.say(.current)
        try await wait { reads.health == .upToDate }
        await ingest.stop()
    }

    private func capturedApps(in store: ActivityStore) throws -> [String] {
        try store.records(matching: ActivityFilter(sources: ["capture"])).compactMap(\.appID).sorted()
    }

    /// What the capture agent forgets by itself is hidden at once, also while a reader in a long step keeps the window from
    /// its turn. After that turn the rest is there again.
    @Test func aForgetFromOutsideIsHiddenAtOnceAndWhatItLeftComesBack() async throws {
        let stand = try await standing(), reads = reads(), (_, ingest, capture) = try await openedWithCapture(reads)
        defer { withExtendedLifetime(stand) {} }
        let target = "dev.example.target", rest = ["dev.example.other2", "dev.example.other3"]
        try #require(try !ingest.finishingCapture && capturedApps(in: ingest.store) == rest + [target, target])
        let path = try #require(realpath(folder.path, nil)), captured = capture.settings.directory
        defer { free(path) }
        let gate = try StoreLock(.writer, in: String(cString: path))
        try gate.acquire(blocking: false)
        try await offMain { _ = try EventStore(directory: captured).forgetApp(target) }
        try await wait { ingest.finishingCapture }
        #expect(try !ingest.store.recordedSources().contains("capture"))

        let before = ingest.timeline.lastRemoval
        gate.release()
        try await wait { !ingest.finishingCapture }
        #expect(try capturedApps(in: ingest.store) == rest)
        #expect(ingest.timeline.lastRemoval > before, "what the screens keep from before may be gone")
        try await wait { ingest.progress == nil }
        #expect(ingest.cleanupProblem == nil && ingest.updateProblem == nil)
        await ingest.stop()
    }

    // MARK: Quitting

    private func logSize() -> Int {
        (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("activity.sqlite-wal").path)[.size] as? Int) ?? 0
    }

    @Test func quittingWhileWaitingForTheFirstStoreEndsTheReader() async throws {
        try session("first", made: 0, changed: 0)
        let launch = TestRunLaunch.testRun(run), reads = reads(), capture = Launch.captureModel(launch)
        let turns = try await Launch.window(launch, capture: capture)
        // Keep the window waiting even after its reader has begun writing.
        let opening = Task { try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads) { _ in nil } }
        defer { opening.cancel() }
        try await wait { reads.isWaitingForStore && logSize() > 32 }
        let answer = await QuitPolicy.finish {
            await QuitPolicy.stopForQuit(ingest: nil, capture: capture, settle: true, forced: true, openingReads: reads)
        }
        #expect(answer == .quit && logSize() == 0)
        #expect(try await ReaderMonitor(directory: folder).sample(ping: false).held == false)
        try await wait { !reads.isWaitingForStore }
        await #expect(throws: CancellationError.self) { try await opening.value }
    }

    /// A first read of the capture folder can take longer than quitting may. It ends after the items in hand, and only then
    /// the reader, which merges the log. The rest is read the next time.
    @Test func quittingDuringTheReadOfTheCaptureFolderEndsItInOrder() async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 30_000, appEvents: 30_000)), settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let reads = reads(), turns = WindowTurn(window: try await offMain { [folder] in try StoreWindow(directory: folder) }, adapters: [], capture: settings)
        await turns.settle()
        let ingest = IngestCoordinator(store: try await reads.open { try ActivityStore(forReading: $0) }, adapters: [], capture: settings, turns: turns)
        await ingest.prepare()
        await reads.follow(ingest.timeline)
        ingest.reads = reads
        ingest.start()
        try await wait { try ingest.store.count() > 0 }
        try #require(hasMark)
        let answer = await QuitPolicy.finish { await QuitPolicy.stopForQuit(ingest: ingest, capture: nil, settle: false) }
        #expect(answer == .quit && !hasMark && logSize() == 0)
        #expect(try ingest.store.count() < 30_000, "it was not over anyway")
    }

    /// The window cannot merge the store's log, because it only reads. Its reader does that when it is told to end, so the
    /// file is whole when the app has gone, and nobody reads any more.
    @Test func quittingEndsTheReaderOfThisWindowWithTheLogMerged() async throws {
        let file = try session("first", made: 0, changed: 0), reads = reads("--minute", "8000"), (_, ingest, capture) = try await opened(reads)
        try await wait { reads.health == .upToDate }
        try append("second", to: file)
        try await wait { try ingest.store.search("second").count == 1 }
        try #require(logSize() > 0)
        let answer = await QuitPolicy.finish { await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: false) }
        #expect(answer == .quit && logSize() == 0)
        #expect(try await ReaderMonitor(directory: folder).sample(ping: false).held == false)
        // It was told to, so none takes its place.
        try await Task.sleep(for: .seconds(2.5))
        #expect(try await ReaderMonitor(directory: folder).sample(ping: false).held == false)
    }

    // MARK: What the app starts

    /// Beside its own program, and in a test run never the one for the owner's store.
    @Test func eachLaunchKnowsItsOwnReader() {
        let here = Bundle.main.executableURL?.deletingLastPathComponent()
        let test = Launch.reads(.testRun(run)).program, own = Launch.reads(.normal).program
        #expect(test.file == here?.appendingPathComponent("runir-reader-testrun") && test.arguments == ["--window", "--test-run", run.root.path])
        #expect(own.file == here?.appendingPathComponent("runir-reader") && own.arguments == ["--window"])
    }

    @MainActor private final class Seen { var isSeen = false }

    /// The reader works harder while somebody looks, so a window that nobody sees does not ask for that. It still keeps
    /// a reader, and hears of what is stored.
    @Test func aWindowNobodySeesAsksForNothing() async throws {
        let stand = try await standing()
        stand.say(nil)
        let seen = Seen(), reads = WindowReads(directory: folder, program: .init(file: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])) { seen.isSeen }
        let timeline = StoreTimeline(store: try #require(try ActivityStore(forReading: folder)))
        await reads.follow(timeline)
        reads.start()
        try await offMain { [folder] in _ = try ActivityStore(directory: folder).ingest([Self.record("one")]) }
        let before = timeline.revision
        try await wait { timeline.revision > before }
        try await Task.sleep(for: .seconds(2.5))
        #expect(stand.pingsWithoutAnAnswer == 0)
        seen.isSeen = true
        try await wait { stand.pingsWithoutAnAnswer > 0 }
        await reads.stop()
    }

    /// The page that is there until there is a store. A reader that keeps ending would otherwise leave it there for good.
    @Test func withoutAStoreThePageSaysSoAndTheOwnerCanTryAgain() async throws {
        let file = run.root.appendingPathComponent("starts"), reads = WindowReads(directory: folder, program: noting(file))
        let window = try await offMain { [folder] in try StoreWindow(directory: folder) }
        defer { withExtendedLifetime(window) {} }
        #expect(!reads.isWaitingForStore)
        let opening = Task { try await reads.open { try ActivityStore(forReading: $0) } }
        try await wait { reads.isWaitingForStore && reads.hasGivenUp }
        let page = Stage(NothingReadView(reads: reads))
        #expect(says(page, "Not read yet") && says(page, "Not updating · the reader stopped"))
        try page.press("Try again")
        try await wait { starts(file) == 6 }
        _ = try await offMain { [folder] in _ = try ActivityStore(directory: folder) }
        _ = try await opening.value
        #expect(!reads.isWaitingForStore)
        await reads.stop()
    }

    // MARK: The main thread

    /// Opening, starting the reader, asking it again and again, what it stores, a correction, a Forget and quitting: no
    /// turn of the main thread is as long as a tenth of a second, and none uses a file or a lock. In a process of its own,
    /// where nothing else uses that thread, timed by the app's own watchdog.
    @Test func nothingOfThisHoldsTheMainThread() async throws {
        var plan = TestRunFiller.Plan()
        (plan.events, plan.sessionRecords, plan.days) = (300, 9_000, 30)
        let made = try TestRunFolder.create(path: run.root.appendingPathComponent("holds").path)
        try await offMain { [plan] in _ = try TestRunFiller.fill(made, plan: plan) }
        setenv("RUNIR_WINDOW_HOLDS", made.root.path, 1)
        defer { unsetenv("RUNIR_WINDOW_HOLDS") }
        await #expect(processExitsWith: .success) { @MainActor in try await WindowReadsTests.openReadChangeForgetAndQuit() }
        let lines = try String(contentsOf: made.holds, encoding: .utf8).split(separator: "\n").map(String.init)
        print(lines.joined(separator: "\n"))
        #expect(lines.contains { $0.contains(HoldWatch.planted) }, "the watchdog was not at work")
        // As scripts/check-interface-holds.sh judges them. The process itself is starting for the first two seconds.
        let over = lines.filter { line in
            let parts = line.components(separatedBy: "\t")
            return parts[1].hasPrefix("file or lock") || parts[2] != HoldWatch.planted && parts[2] != "launch" && (Int(parts[0].prefix { $0.isNumber }) ?? 0) > 100
        }
        #expect(over.isEmpty)
    }

    private static func openReadChangeForgetAndQuit() async throws {
        let made = try TestRunFolder.open(path: ProcessInfo.processInfo.environment["RUNIR_WINDOW_HOLDS"]!), launch = TestRunLaunch.testRun(made)
        let watch = try #require(Launch.watch(launch))
        try await Task.sleep(for: .seconds(2.1))
        watch.note("opening")
        let capture = Launch.captureModel(launch)
        await capture.prepare()
        let reads = WindowReads(directory: made.activity, program: .init(file: reader, arguments: ["--window", "--test-run", made.root.path]))
        guard case .window(let turns) = await Launch.take(launch, capture: capture, raiseOther: { false }) else { fatalError("no window") }
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: reads)
        capture.coordinator = ingest
        ingest.start()
        watch.note("the first read")
        let search = RecollectionModel(ingest: ingest)
        search.words = "invented"
        let today = Calendar.current.startOfDay(for: .now), week = Calendar.current.date(byAdding: .day, value: -6, to: today)!..<today.addingTimeInterval(86_400)
        func ask() async throws {
            await search.run()
            try await ingest.timeline.show(week) { giveBackOffMain(($0, $1)) }
        }
        while reads.health != .upToDate || ingest.progress != nil {
            try await ask()
            try await Task.sleep(for: .milliseconds(100))
        }
        watch.note("at rest")
        for _ in 0..<3 { try await Task.sleep(for: .seconds(1)); try await ask() }
        watch.note("a correction")
        try await turns.change { _ in }
        watch.note("a Forget")
        let removed = try await ingest.forget(.source("claude-code")).removed
        guard removed > 8_000, !ingest.isHidden else { fatalError("\(removed)") }
        try await ask()
        watch.note("quitting")
        guard await QuitPolicy.finish({ await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true) }) == .quit else { fatalError("stayed") }
        watch.note("the end")
        watch.plant()
        try await Task.sleep(for: .seconds(1))
    }

    /// Nobody was asked while the window was out of sight or the Mac slept, so when it is back it does not say for a
    /// moment that the reader has stopped.
    @Test func comingBackIsNoReasonToSayThatNothingIsUpdated() async throws {
        let stand = try await standing(), seen = Seen()
        defer { withExtendedLifetime(stand) {} }
        seen.isSeen = true
        let reads = WindowReads(directory: folder, program: .init(file: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])) { seen.isSeen }
        let timeline = StoreTimeline(store: try #require(try ActivityStore(forReading: folder)))
        await reads.follow(timeline)
        reads.start()
        try await wait { reads.health == .upToDate }
        reads.judgeAgain(at: .now + .seconds(3_600))
        #expect(reads.health == .checking, "it slept")
        try await wait { reads.health == .upToDate }
        seen.isSeen = false
        reads.judge(at: .now + .seconds(31))
        #expect(reads.health == .checking, "nobody sees it")

        // Back after half a minute. The last answer is older than that, and nobody has been asked for as long.
        try await Task.sleep(for: .seconds(6.5))
        seen.isSeen = true
        reads.judge(at: .now + .seconds(25.5))
        #expect(reads.health == .checking, "it is back")
        try await wait { reads.health == .upToDate }
        reads.judge(at: .now + .seconds(31))
        #expect(reads.health == .notUpdating(.noAnswer), "one that was asked and is silent is still said to be")
        await reads.stop()
    }
}
