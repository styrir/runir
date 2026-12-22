import Foundation
import Observation
import MinniCore
import CSQLite
import Testing
import TestSupport
@testable import RunirTestRun
@testable import RunirCompanion
@testable import RunirSources

struct CoordinatorFeed: SourceAdapter {
    let source: SourceID
    var list: @Sendable () throws -> Void = {}
    var readBatch: @Sendable (SourceCursor?) throws -> SourceBatch = { cursor in
        SourceBatch(records: [], next: cursor ?? SourceCursor(position: 1))
    }

    func inputs() throws -> [SourceInput] {
        #expect(!Thread.isMainThread)
        try list()
        return [SourceInput(id: "one")]
    }

    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        try readBatch(cursor)
    }
}

final class IngestGate: Sendable {
    let entered = AsyncStream.makeStream(of: Void.self)
    let release = DispatchSemaphore(value: 0)

    func pause() {
        entered.continuation.yield()
        #expect(release.wait(timeout: .now() + 120) == .success)
    }

    func wait() async {
        for await _ in entered.stream { return }
    }
}

/// An invented capture store that gets two items right after its first deletion, as from an app that is slow to hand them
/// over: one from a second before `confirmed` and one from a second after it.
private struct LateCaptures: CaptureStoreAccess {
    let events: EventStore
    let confirmed: Int64
    let deletions: LockedCounter

    func finishForget(waiting: Bool) throws { try events.finishForget(waiting: waiting) }
    /// Does not say when the items are gone, so that nothing is read before both have arrived.
    func tellingWhenRemoved<T>(_ whenRemoved: @escaping (Int) -> Void, _ work: () throws -> T) rethrows -> T { try work() }
    func forgetRange(start: Int64, end: Int64, allSources: Bool) throws -> Int {
        let removed = try events.forgetRange(start: start, end: end, allSources: allSources)
        deletions.increment()
        if deletions.value == 1 { try add("older", at: confirmed - 1_000); try add("newer", at: confirmed + 1_000) }
        return removed
    }
    func forgetApp(_ value: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int { throw CocoaError(.featureUnsupported) }
    func forgetDomain(_ domain: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int { throw CocoaError(.featureUnsupported) }

    private func add(_ text: String, at ms: Int64) throws {
        let app = AppIdentity(bundleID: "dev.example.target", name: "Target App"), page = "https://target.example/late"
        let content = try CaptureGate(config: MinniConfig()).capture(app: app, window: WindowMetadata(title: "Late", url: page)) { _ in text }
        try events.insertCapturedEvent(EventInput(ts: ms, app: app.name, bundleID: app.bundleID, windowTitle: "Late", url: page, kind: "clipboard", text: text),
                                       content: #require(content))
    }
}

@Suite(.limited) @MainActor
struct IngestCoordinatorTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: ActivityStore

    init() throws {
        store = try ActivityStore(directory: directory, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
        removedAfterTest(directory)
    }

    @Test func openingTheWindowLeavesInterruptedErasureToTheReader() async throws {
        let run = try TestRunFolder.create(path: directory.appendingPathComponent("run").path, realLocations: [])
        let initial = try ActivityStore(directory: run.activity)
        try initial.locked { try initial.database.execute("INSERT INTO erasures DEFAULT VALUES") }
        let launch = TestRunLaunch.testRun(run)
        let coordinator = try await Launch.coordinator(launch, capture: Launch.captureModel(launch), reads: Launch.reads(launch))
        #expect(try initial.pendingErasure() != nil)
        #expect(coordinator.pendingErasure)
        // As the reader's next pass does.
        #expect(try await offMain { try initial.finishErasing() })
        await coordinator.timeline.publish()
        #expect(!coordinator.pendingErasure)
    }

    /// The first look at the files has not answered, and no Forget was asked: nothing is being cleared, so nothing is said.
    @Test func noClearingNoteBeforeTheFirstLookWhenNoForgetIsOutstanding() async throws {
        let coordinator = IngestCoordinator(store: store, adapters: [])
        #expect(coordinator.pendingErasure, "nothing captured is shown before it has looked")
        #expect(!coordinator.showsErasureNote)
        #expect(!coordinator.status(agent: "Paused").contains("Clearing removed items from Rúnir’s store"))
    }

    private func linkedSessions(_ messages: [(String, Int64)]) throws -> TestRunFolder {
        let run = try TestRunFolder.create(path: directory.appendingPathComponent("run").path, realLocations: [])
        let lines = messages.map { text, ms in
            #"{"type":"message","id":"\#(text)","message":{"role":"user","content":"\#(text)","timestamp":\#(ms)}}"#
        }
        try InventedJSON.write(lines, to: run.piSessions.appendingPathComponent("garden/café.jsonl"))
        try InventedJSON.write([#"{"info":{"id":"sprout"},"session_kind":"fork"}"#],
                               to: run.grokSessions.appendingPathComponent("garden/sprout/summary.json"))
        try InventedT3Store.write(run)
        return run
    }

    @Test func unchangedPiActivityFollowsOnlyAnExactT3Path() async throws {
        let run = try linkedSessions([("heron", 1_800_000_000_000)])
        let pi = PiSessionAdapter(sessionsFolder: run.piSessions)
        let both = ActivityFilter(sources: ["pi", .t3Code]), t3 = ActivityFilter(sources: [.t3Code])
        func ids(_ filter: ActivityFilter) throws -> [String] {
            try store.recollect("heron", matching: filter).matches.map(\.item.id)
        }
        try await store.ingestSessions([pi])
        let id = try #require(try ids(both).first)
        #expect(try ids(t3).isEmpty)

        try await store.ingestSessions([pi], t3Home: run.root)
        #expect(try ids(t3) == [id])
        #expect(try ids(both) == [id] && store.count(matching: both) == 1)

        let log = run.t3Store.path + "-wal", away = run.root.appendingPathComponent("away").path
        try FileManager.default.moveItem(atPath: log, toPath: away)
        try await store.ingestSessions([pi], t3Home: run.root)
        #expect(try ids(t3) == [id])
        try FileManager.default.moveItem(atPath: away, toPath: log)

        // A different UTF-8 spelling of the same name is a different key, even on a volume that folds it.
        do {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try #require(sqlite3_open(run.t3Store.path, &db) == SQLITE_OK)
            try #require(bundled_sqlite_keep_log(db) == SQLITE_OK)
            let sql = """
                UPDATE orchestration_v2_projection_provider_threads SET payload_json =
                  CASE WHEN instr(payload_json,'café') THEN replace(payload_json,'café','cafe\u{301}')
                       ELSE replace(payload_json,'cafe\u{301}','café') END WHERE driver='pi'
                """
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try await store.ingestSessions([pi], t3Home: run.root)
        #expect(try ids(t3).isEmpty && ids(both) == [id])
    }

    @Test func aLinkedGrokForkLabelsOnlyItsOwnEvents() async throws {
        let run = try linkedSessions([("heron", 1_800_000_000_000)])
        let grok = GrokBuildAdapter(root: run.grokSessions)
        func line(_ session: String, event: String) -> String {
            InventedJSON.line(["method": "session/update", "params": [
                "sessionId": session, "_meta": ["eventId": event, "agentTimestampMs": 1_800_000_000_000] as [String: Any],
                "update": ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": event]] as [String: Any]
            ] as [String: Any]])
        }
        try InventedJSON.write([line("sprout", event: "parent-1"), line("sprout", event: "sprout-2")],
                               to: run.grokSessions.appendingPathComponent("garden/sprout/updates.jsonl"))
        let other = run.grokSessions.appendingPathComponent("garden/other")
        try InventedJSON.write([#"{"info":{"id":"other"}}"#], to: other.appendingPathComponent("summary.json"))
        try InventedJSON.write([line("other", event: "other-1")], to: other.appendingPathComponent("updates.jsonl"))

        try await store.ingestSessions([grok])
        #expect(try store.records().compactMap(\.sessionID).sorted() == ["other", "parent", "sprout"])
        try await store.ingestSessions([grok], t3Home: run.root)
        let marked = try store.records(matching: ActivityFilter(sources: [.t3Code]))
        #expect(marked.map(\.text) == ["sprout-2"])
    }

    @Test func todayIsPublishedWhileOlderSessionsAreStillBeingRead() async throws {
        struct SlowHistory: SessionAdapter {
            let source: SourceID = "archive"
            let file: String
            let gate: IngestGate
            func inputs() throws -> [SourceInput] { [try .file(path: file)] }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                #expect(!Thread.isMainThread)
                gate.pause()
                return SourceBatch(records: [], next: SourceCursor(position: 1))
            }
        }
        let gate = IngestGate()
        let old = directory.appendingPathComponent("older")
        try Data([10]).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: old.path)
        let root = directory.appendingPathComponent("sessions")
        let folder = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date.now
        let lines = (0..<500).map { index in
            #"{"type":"message","id":"m\#(index)","message":{"role":"user","content":"dandelion","timestamp":\#(now.milliseconds)}}"#
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appendingPathComponent("a.jsonl"))
        let coordinator = IngestCoordinator(store: store, adapters: [
            SlowHistory(file: old.path, gate: gate), PiSessionAdapter(sessionsFolder: root)
        ])
        let timeline = coordinator.timeline
        let today = try #require(Calendar.current.dateInterval(of: .day, for: now))
        let range = today.start..<today.end
        let search = RecollectionModel(ingest: coordinator)
        let before = search.request
        let run = Task { await coordinator.run() }
        defer { gate.release.signal(); run.cancel() }
        await gate.wait()
        let deadline = ContinuousClock.now + .seconds(5)
        // The first is for what there was before the pass.
        while timeline.revision < 2 && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(timeline.revision >= 2)
        #expect(search.request != before)
        #expect(coordinator.progress != nil)
        #expect(try await timeline.timeline(in: range).sessions > 0)
        #expect(try store.search("dandelion").count == 100)
    }

    @Test func stalledSessionDoesNotStopAnotherOrCommitWhenItReturns() async throws {
        struct Blocked: SessionAdapter {
            let source: SourceID = "blocked"
            let gate: IngestGate
            let calls: LockedCounter
            func inputs() -> [SourceInput] { [SourceInput(id: "copy")] }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                calls.increment()
                gate.pause()
                #expect(Task.isCancelled)
                return SourceBatch(records: [], next: SourceCursor(position: 1))
            }
        }
        let gate = IngestGate(), calls = LockedCounter()
        // Fire only the blocked source's deadline, once its read is in progress.
        let entered = Task { await gate.wait() }
        let limit = SessionReadLimit(.zero) { _ in await entered.value }
        let blocked = Blocked(gate: gate, calls: calls)
        let coordinator = IngestCoordinator(store: store, adapters: [blocked, moment()],
                                            stallLimit: .seconds(TestLimit.seconds), readLimits: [blocked.source: limit])
        await coordinator.run()
        #expect(coordinator.problem == "blocked · Reading stalled. Skipped this update.")
        let count = try store.count()
        #expect(count == 1)
        #expect(try store.cursor(of: "pi", inputID: "one")?.position == 1)
        await coordinator.run()
        #expect(calls.value == 1)
        gate.release.signal()
        while limit.busy { await Task.yield() }
        #expect(try store.cursor(of: "blocked", inputID: "copy") == nil)
    }

    /// Wall-clock bound for an isolated run. Other tests share the main actor.
    @Test func firstReadKeepsServingTheMainThread() async throws {
        guard ProcessInfo.processInfo.environment["RUNIR_FIRST_READ"] == "small" else { return }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        root.appendPathComponent(".styrir/runs/fast/small")
        let coordinator = IngestCoordinator(store: store, adapters: [
            ClaudeCodeAdapter(root: root.appendingPathComponent("claude")),
            CodexSessionAdapter(root: root.appendingPathComponent("codex")),
            PiSessionAdapter(sessionsFolder: root.appendingPathComponent("pi"))
        ])
        let probe = Task.detached(priority: .userInitiated) {
            var worst = Duration.zero
            while !Task.isCancelled {
                let sent = ContinuousClock.now
                let wait = await MainActor.run { ContinuousClock.now - sent }
                worst = max(worst, wait)
                try? await Task.sleep(for: .milliseconds(5))
            }
            return worst
        }
        await coordinator.run()
        probe.cancel()
        let worst = await probe.value
        print("Longest wait for the main thread during first read: \(worst)")
        #expect(worst < .milliseconds(100))
        #expect(try store.count() >= 180_000)
    }

    private func moment() -> CoordinatorFeed {
        CoordinatorFeed(source: "pi", readBatch: { cursor in
            let item = try ActivityRecord(source: "pi", sourceReference: "prompt", kind: .ownerTurn,
                                          startMs: 1_000, workingFolder: "example", text: "dandelion")
            return SourceBatch(records: cursor == nil ? [item] : [], next: SourceCursor(position: 1))
        })
    }

    @Test(.serialized, arguments: [false, true])
    func killingAtTheWriterOpenLeavesCleanupDueBeforeAnyDeletion(emptyNotice: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try makeLargeStore(count: 1, appEvents: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        let activity = directory.appendingPathComponent("child")
        setenv("RUNIR_TEST_CLEANUP_FOLDER", folder.path, 1)
        setenv("RUNIR_TEST_CLEANUP_ACTIVITY", activity.path, 1)
        defer { unsetenv("RUNIR_TEST_CLEANUP_FOLDER"); unsetenv("RUNIR_TEST_CLEANUP_ACTIVITY") }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let environment = ProcessInfo.processInfo.environment
            let capture = URL(fileURLWithPath: environment["RUNIR_TEST_CLEANUP_FOLDER"]!)
            let activity = URL(fileURLWithPath: environment["RUNIR_TEST_CLEANUP_ACTIVITY"]!)
            let settings = CaptureSettings(directory: capture, openStore: { _ in
                kill(getpid(), SIGKILL)
                throw CancellationError()
            })
            let child = await IngestCoordinator(store: try ActivityStore(directory: activity), adapters: [], capture: settings)
            _ = try await child.forget(ForgetRequest(target: .everything, start: 0, end: .max))
        }
        if emptyNotice { try Data().write(to: folder.appendingPathComponent("capture-forget"), options: .atomic) }
        let settings = CaptureSettings(directory: folder)
        let next = IngestCoordinator(store: try ActivityStore(directory: activity), adapters: [], capture: settings)
        #expect(next.pendingErasure)
        await next.run()
        #expect(!next.pendingErasure)
        #expect(settings.matchCount(.init(target: .everything, start: 0, end: .max)) == 1)
        #expect(next.cleanupProblem?.contains("didn’t start") == true)
    }

    /// A pass can take minutes, and what a Forget from outside removes must not stay on the screens for as long.
    @Test func aForgetFromOutsideHidesCapturedActivityWhileAPassGoesOn() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 3_000, appEvents: 3_000))
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let gate = IngestGate()
        let sessions = CoordinatorFeed(source: "pi", readBatch: { _ in
            gate.pause()
            return SourceBatch(records: [], next: SourceCursor(position: 1))
        })
        let coordinator = IngestCoordinator(store: store, adapters: [sessions], capture: settings, stallLimit: .seconds(200))
        let pass = Task { await coordinator.run() }
        defer { gate.release.signal() }
        // The captured activity has been read, and the pass is held up in the sessions.
        await gate.wait()
        let captureScreen = CaptureModel(settings: settings)
        captureScreen.coordinator = coordinator
        await captureScreen.reload()
        let screen = RecollectionModel(ingest: coordinator)
        screen.words = "Invented"
        await screen.run()
        await screen.open(try #require(store.search("Invented").first?.id))
        try #require(screen.moment != nil && !captureScreen.snapshot.seenApps.isEmpty && !captureScreen.forgetApps.isEmpty)

        let child = childProcess()
        child.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/store-helper")
        child.arguments = ["forget", folder.path, "dev.example.target", "step", "delete", "1"]
        try child.run()
        child.waitUntilExit()
        try #require(child.terminationReason == .uncaughtSignal)

        // Nobody asks. It takes about a second here, and more on a Mac with much else to do.
        let start = ContinuousClock.now
        while !coordinator.finishingCapture, .now - start < .seconds(20) { try await Task.sleep(for: .milliseconds(20)) }
        print("A Forget from outside was seen \(ContinuousClock.now - start) after it, during a pass")
        #expect(coordinator.finishingCapture && coordinator.progress != nil, "the pass goes on")
        #expect(screen.moment == nil && screen.outcome == .outdated)
        #expect(captureScreen.snapshot.seenApps.isEmpty && captureScreen.forgetApps.isEmpty)
        gate.release.signal()
        await pass.value
    }

    @Test func interruptedForgetHidesCopiesUntilReconciledEvenOnRelaunch() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 3_000, appEvents: 3_000))
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let session = try ActivityRecord(source: "pi", sourceReference: "prompt", kind: .ownerTurn,
                                         startMs: Date.now.milliseconds - 60_000, text: "dandelion")
        try store.ingest([session])
        let first = IngestCoordinator(store: store, adapters: [], capture: settings)
        await first.run()
        let captureScreen = CaptureModel(settings: settings)
        captureScreen.coordinator = first
        await captureScreen.reload()
        try #require(!captureScreen.snapshot.seenApps.isEmpty)
        let id = try #require(store.search("Invented").first?.id)
        let screen = RecollectionModel(ingest: first)
        screen.words = "Invented"
        await screen.run()
        await screen.open(id)
        try #require(screen.moment != nil)
        let range = Calendar.current.startOfDay(for: .now - 86_400)..<Date.now

        // A Forget from outside has no companion cleanup marker. This one dies after its first deletion.
        let child = childProcess()
        child.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/store-helper")
        child.arguments = ["forget", folder.path, "dev.example.target", "step", "delete", "1"]
        try child.run()
        child.waitUntilExit()
        try #require(child.terminationReason == .uncaughtSignal)
        do {
            var db: OpaquePointer?, query: OpaquePointer?
            try #require(sqlite3_open(folder.appendingPathComponent("minni.sqlite").path, &db) == SQLITE_OK)
            defer { sqlite3_finalize(query); sqlite3_close(db) }
            try #require(sqlite3_prepare_v2(db, "SELECT count(*) FROM events", -1, &query, nil) == SQLITE_OK && sqlite3_step(query) == SQLITE_ROW)
            try #require((1..<3_000).contains(sqlite3_column_int(query, 0)))
        }

        // The store hides the copies at once. The screens follow at the coordinator's next look, which it takes every second.
        await first.checkForget()
        #expect(screen.moment == nil && screen.outcome == .outdated)
        #expect(try store.search("Invented").isEmpty)
        #expect(try store.search("dandelion").map(\.id) == [session.id])
        #expect(try store.recordedSources() == ["pi"])
        #expect(try store.moment(session.id, words: "dandelion")?.nearby.map(\.id) == [session.id])
        screen.words = "dandelion"
        await screen.run()
        guard case .found(let results) = screen.outcome else { Issue.record("Session search was hidden"); return }
        #expect(results.matches.map(\.item.id) == [session.id])
        #expect(try ActivityStore.timelineSnapshot(directory: directory, time: range).records.map(\.id) == [session.id])
        let warning = "Rúnir is finishing a Forget. Capture continues."
        #expect(settings.load().storeProblem == warning)
        #expect(captureScreen.snapshot.storeProblem == warning)
        #expect(captureScreen.snapshot.seenApps.isEmpty && captureScreen.forgetApps.isEmpty)
        let connections = ConnectionsModel(source: ConnectionsSource(directory: folder))
        await connections.reload()
        guard case .failed(let reason) = connections.reads else {
            Issue.record("Access history must explain the interruption"); return
        }
        #expect(reason == warning)

        // Even a failed attempt to finish an outside writer's Forget must keep the copy hidden.
        let refused = CaptureSettings(directory: folder, openStore: { _ in throw CaptureSettingsError.notStarted })
        let retry = IngestCoordinator(store: store, adapters: [], capture: refused)
        await retry.run()
        #expect(!retry.isRemoving && retry.pendingErasure)
        #expect(try store.record(id: id) == nil)

        // The companion has also left its own marker. No database read is needed to hide it.
        try #require(store.captureCleanup.marked)
        let gate = IngestGate()
        let relaunched = CaptureSettings(directory: folder, openStore: { folder in
            gate.pause()
            return try EventStore(directory: folder)
        })
        let next = IngestCoordinator(store: store, adapters: [], capture: relaunched)
        #expect(!next.isRemoving && next.finishingCapture)
        #expect(try store.count() == 1)
        #expect(try store.moment(id, words: "Invented") == nil)
        let run = Task { await next.run() }
        await gate.wait()
        #expect(!next.isRemoving && next.finishingCapture)
        #expect(try store.recollect("Invented").matches.isEmpty)
        #expect(try store.searchCoverage().sources.map(\.source) == ["pi"])
        #expect(try store.timelineRecords(in: range).map(\.id) == [session.id])
        let masked = try await next.timeline.timeline(in: range)
        let activities = masked.days.flatMap(\.stretches).map(\.activity)
        #expect(activities.contains { $0.sourceCounts["pi"] == 1 })
        #expect(activities.allSatisfy { $0.sourceCounts["capture"] == nil })
        gate.release.signal()
        await run.value
        #expect(!next.isRemoving && !next.pendingErasure)
        #expect(screen.moment == nil && captureScreen.snapshot.seenApps.isEmpty)
        await first.run()
        #expect(!first.isRemoving && screen.moment == nil && captureScreen.snapshot.seenApps.isEmpty)
        #expect(try store.count() == 1)
        #expect(try store.search("Invented").isEmpty)
        #expect(try store.moment(id, words: "Invented") == nil)
    }

    @Test func aForgetThatFinishedWhileAwayStillHidesCopiesUntilReconciliation() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 3, appEvents: 2))
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        try settings.setDecision(bundleID: "dev.example.other2", name: "Other 2", .allow)
        await IngestCoordinator(store: store, adapters: [], capture: settings).run()
        try #require(store.count() == 3)
        try EventStore(directory: folder).forgetApp("dev.example.target")
        let next = IngestCoordinator(store: store, adapters: [], capture: settings)
        #expect(!next.isRemoving && next.finishingCapture)
        #expect(try store.records().isEmpty)
        await next.run()
        #expect(!next.isRemoving)
        #expect(try store.records().map(\.appID) == ["dev.example.other2"])
    }

    /// The window saw the Forget and put the marker down while the pass that deals with it was already at work. That pass
    /// takes it away: left there, it would ask for another one, which finds nothing that had begun and says so.
    @Test func aMarkerPutDownDuringThePassThatSettlesItGoesWithIt() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 10_000, appEvents: 9_999)), store = store
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        try await offMain { _ = try EventStore(directory: folder).forgetApp("dev.example.other\(9_999 % 40)") }
        let coordinator = IngestCoordinator(store: store, adapters: [], capture: settings)
        let pass = Task { await coordinator.run() }
        while try store.reading({ try $0.integer("SELECT count(*) FROM main.records") }) == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let cleanup = store.captureCleanup
        func look() async throws {
            try await offMain {
                cleanup.look(in: folder, of: try settings.captureIdentity())
                try cleanup.writeMarker()
            }
        }
        try await look()
        try #require(cleanup.marked, "the pass was over before")
        await pass.value
        #expect(!cleanup.marked && !coordinator.finishingCapture && coordinator.cleanupProblem == nil)
        #expect(try store.count() == 9_999)
        // What is settled is not noted again.
        try await look()
        #expect(!cleanup.marked)
    }

    @Test func aPersistentRecoveryFailureIsSaidAndTheSessionsAreReadAllTheSame() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 3, appEvents: 3))
        let settings = CaptureSettings(directory: folder, openStore: { _ in throw MinniError.database("unavailable") })
        try settings.markCleanup(at: store.captureCleanup.marker)
        let passes = LockedCounter()
        var feed = moment()
        feed.list = { passes.increment() }
        let coordinator = IngestCoordinator(store: store, adapters: [feed], capture: settings)
        await coordinator.run()
        #expect(passes.value == 1)
        #expect(try store.search("dandelion").count == 1)
        let model = CaptureModel(settings: settings)
        model.coordinator = coordinator
        await model.reload()
        #expect(model.snapshot.storeProblem?.contains("couldn’t finish") == true)
        #expect(model.snapshot.storeProblem?.contains("try again") == true)
    }

    /// The companion used to remove every stored capture here, which was far more than the owner had asked to forget.
    /// That wipe is superseded: nothing is removed, what was captured stays hidden until the original folder is back,
    /// and whatever is now in its place is neither read nor changed.
    @Test(arguments: [false, true])
    func missingOrReplacedCaptureFolderHidesItsCopiesAndRemovesNone(replace: Bool) async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 3, appEvents: 3))
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let first = IngestCoordinator(store: store, adapters: [moment()], capture: settings)
        await first.run()
        try #require(store.count() == 4)
        let before = try everyRecord(in: store)
        try settings.markCleanup(at: store.captureCleanup.marker)
        let moved = removedAfterTest(folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString))
        try FileManager.default.moveItem(at: folder, to: moved)
        if replace {
            // With other items, so that reading it would add some and take the old ones for deleted.
            try FileManager.default.moveItem(at: makeLargeStore(count: 5, appEvents: 5), to: folder)
            try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        }

        for _ in 1...2 {
            let next = IngestCoordinator(store: store, adapters: [moment()], capture: settings)
            #expect(try store.records().map(\.source) == ["pi"])
            await next.run()
            #expect(next.finishingCapture && next.cleanupProblem?.contains("original capture folder") == true)
            #expect(try everyRecord(in: store) == before)
            #expect(try store.reading { try $0.integer("SELECT count(*) FROM forgotten") } == 0)
            #expect(try store.records().map(\.source) == ["pi"] && store.search("Invented").isEmpty)
        }
        #expect(store.captureCleanup.marked, "it still says which folder is needed")
        if replace {
            #expect(settings.matchCount(.init(target: .everything, start: 0, end: .max)) == 5)
        } else {
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func pendingDiskCleanupSurvivesRestartAndLeavesUnrelatedEventsAlone() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try makeLargeStore(count: 2, appEvents: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let file = folder.appendingPathComponent("minni.sqlite")
        let reader = childProcess(), input = Pipe(), output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = ["-batch", file.path]
        reader.standardInput = input
        reader.standardOutput = output
        try reader.run()
        defer { try? input.fileHandleForWriting.close(); reader.waitUntilExit() }
        func execute(_ sql: String) throws {
            try input.fileHandleForWriting.write(contentsOf: Data((sql + "\n.print ready\n").utf8))
            var answer = Data()
            while answer.range(of: Data("ready".utf8)) == nil {
                let chunk = output.fileHandleForReading.availableData
                try #require(!chunk.isEmpty)
                answer.append(chunk)
            }
        }
        try execute("BEGIN; SELECT count(*) FROM events;")
        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)
        do {
            let first = IngestCoordinator(store: store, adapters: [], capture: settings)
            let result = try await first.forget(request)
            #expect(result.pendingErasure)
            #expect(settings.matchCount(request) == 0)
        }
        let text = Data("https://target.example/p0".utf8)
        #expect(try Data(contentsOf: file).range(of: text) != nil)
        try execute("COMMIT;")
        let next = IngestCoordinator(store: try ActivityStore(directory: directory), adapters: [], capture: settings)
        #expect(next.pendingErasure)
        await next.run()
        #expect(!next.pendingErasure)
        #expect(try Data(contentsOf: file).range(of: text) == nil)
        #expect(settings.matchCount(.init(target: .everything, start: 0, end: .max)) == 1)
        let relaunched = IngestCoordinator(store: store, adapters: [], capture: settings)
        #expect(relaunched.pendingErasure, "nothing is shown before it has looked")
        await relaunched.prepare()
        #expect(!relaunched.pendingErasure)
    }

    @Test func stalledReadCannotBlockOtherSourcesForgetOrQuitOrSaveWhenReleased() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = IngestGate(), calls = LockedCounter()
        let stalled = CoordinatorFeed(source: "slow", readBatch: { _ in
            calls.increment()
            if calls.value == 1 { gate.pause(); #expect(Task.isCancelled) }
            let item = try ActivityRecord(source: "slow", sourceReference: "late", kind: .ownerTurn, startMs: 1)
            return SourceBatch(records: [item], next: SourceCursor(position: 1))
        })
        let entered = Task { await gate.wait() }
        let limit = SessionReadLimit(.zero) { _ in await entered.value }
        let coordinator = IngestCoordinator(store: store, adapters: [stalled, moment()],
                                            stallLimit: .seconds(TestLimit.seconds), readLimits: [stalled.source: limit])
        let pass = Task { await coordinator.run() }
        await entered.value
        let result = try await coordinator.forget(.source("pi"))
        #expect(result.removed == 1)
        #expect(coordinator.problem?.contains("slow") == true)
        #expect(calls.value == 1)
        pass.cancel()
        await pass.value
        gate.release.signal()
        #expect(try store.count() == 0)
    }

    @Test func forgettingT3KeepsPiActivityFirstReadAtTheConfirmation() async throws {
        let confirmed: Int64 = 1_790_000_000_000
        let run = try linkedSessions([("earlier", confirmed - 1), ("later", confirmed)])
        let pi = PiSessionAdapter(sessionsFolder: run.piSessions)
        let window = try await offMain { [directory] in try StoreWindow(directory: directory) }
        let turns = WindowTurn(window: window, adapters: [pi], t3Home: run.root, now: { confirmed })
        await turns.settle()
        let coordinator = IngestCoordinator(store: store, adapters: [pi], turns: turns, t3Home: run.root)

        // Both messages arrive in the opening ingest of the confirmed turn.
        let result = try await coordinator.forget(.source(.t3Code))
        #expect(result.confirmed && result.removed == 1)
        #expect(try store.records().map(\.text) == ["later"])
        try store.resetCursors(of: "pi")
        try await store.ingestSessions([pi], t3Home: run.root)
        #expect(try store.records().map(\.text) == ["later"])
        #expect(try store.count(matching: ActivityFilter(sources: [.t3Code])) == 1)
    }

    @Test func timeForgetSweepsLateArrivalsFromTheFinalPass() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let commits = LockedCounter()
        let feed = CoordinatorFeed(source: "pi", readBatch: { _ in
            commits.increment()
            let first = commits.value == 1
            let item = try ActivityRecord(source: "pi", sourceReference: first ? "a" : "late", kind: .agentTurn,
                                          startMs: first ? 1000 : 1500)
            return SourceBatch(records: [item], next: SourceCursor(position: first ? 1 : 2))
        })
        let coordinator = IngestCoordinator(store: store, adapters: [feed])
        let result = try await coordinator.forget(.timeMs(0..<2000))
        #expect(result.removed == 2 && result.erased)
        #expect(try store.count() == 0)
    }

    /// The first removal takes what matches by then. One that is made because more came in takes only what is from before
    /// the confirmation, in the capture store as in this one.
    @Test(arguments: [ForgetScope.source("capture"), .timeMs(0..<(.max))])
    func aFurtherRemovalLeavesWhatWasCapturedAfterTheConfirmation(_ scope: ForgetScope) async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 1, appEvents: 1)), deletions = LockedCounter()
        let confirmed = Date.now.milliseconds - 60_000
        let settings = CaptureSettings(directory: folder, openStore: {
            LateCaptures(events: try EventStore(directory: $0), confirmed: confirmed, deletions: deletions)
        })
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let result = try await IngestCoordinator(store: store, adapters: [], capture: settings).forget(scope, confirmedMs: confirmed)
        #expect(deletions.value == 2 && result.confirmed)
        #expect(settings.matchCount(.init(target: .everything, start: confirmed, end: .max)) == 1)
        #expect(settings.matchCount(.init(target: .everything, start: 0, end: confirmed - 1)) == 0)
        #expect(try store.records().map(\.text) == ["newer"])
    }

    @Test func aFailureAfterDeletionKeepsTheRemovalCountAndWithholdsConfirmation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let attempts = LockedCounter()
        let feed = CoordinatorFeed(source: "pi", list: {
            attempts.increment()
            if attempts.value == 2 { throw SourceRefusal(reason: "Stopped reading") }
        }, readBatch: moment().readBatch)
        let coordinator = IngestCoordinator(store: store, adapters: [feed])
        let result = try await coordinator.forget(.source("pi"))
        #expect(result.removed == 1 && !result.confirmed)
        #expect(try store.count() == 0)
        #expect(result.problem == "Pi · Stopped reading")
    }

    @Test func statusIncludesAgentCleanupAndCountsEvenWhenReadingFails() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let settings = CaptureSettings(directory: sandbox.directory, openStore: { _ in
            throw MinniError.database("Text could not be cleared from the disk yet")
        })
        let feed = CoordinatorFeed(source: "pi", readBatch: { _ in
            SourceBatch(records: [], next: SourceCursor(position: 1), skipped: 3, failed: 2, unsupported: 4)
        })
        let coordinator = IngestCoordinator(store: store, adapters: [feed], capture: settings)
        _ = try await coordinator.forget(.source("capture"))
        let status = coordinator.status(agent: "Paused")
        #expect(status.contains("Paused"))
        #expect(status.contains("Clearing removed items from Rúnir’s store"))
        #expect(status.contains("Pi · 2 malformed items"))
        #expect(coordinator.counts == ["Capture · 0 unsupported, 0 skipped, 0 failed", "Pi · 4 unsupported, 3 skipped, 2 failed"])
    }

    @Test func theAppNeverInjectsAnEnvironmentSelectedCaptureFolder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Sources/RunirCompanion/RunirCompanionApp.swift"), encoding: .utf8)
        #expect(!app.contains("capture: capture.settings") && !app.contains("DataDirectory"))
        // Capture settings are given to the coordinator in a test run only, which a command-line argument asks for.
        let launch = try String(contentsOf: root.appendingPathComponent("Sources/RunirCompanion/TestRunWiring.swift"), encoding: .utf8)
        let ordinary = "guard case .testRun(let folder) = launch else {\n            return ([ClaudeCodeAdapter(), CodexSessionAdapter(), PiSessionAdapter(), GrokBuildAdapter()], nil)\n        }"
        let only = try #require(launch.range(of: ordinary))
        #expect(launch[only.upperBound...].contains("GrokBuildAdapter(root: folder.grokSessions)], capture.settings)"))
        #expect(launch.components(separatedBy: "capture.settings").count == 2)
    }

    @Test func aBrokenNeighborDoesNotBlockForgettingPi() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let bad = CoordinatorFeed(source: "codex", list: { throw SourceRefusal(reason: "Fixture unavailable") })
        let coordinator = IngestCoordinator(store: store, adapters: [bad, moment()])
        let result = try await coordinator.forget(.source("pi"))
        #expect(result.removed == 1 && result.erased)
        #expect(try store.count() == 0)
        #expect(coordinator.problem == "Codex · Fixture unavailable")
    }

    @Test func unreadableSettingsDoNotPreventCaptureDeletion() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try makeLargeStore(count: 2, appEvents: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let coordinator = IngestCoordinator(store: store, adapters: [], capture: settings)
        await coordinator.run()
        #expect(try store.count() == 1)
        try Data("invalid".utf8).write(to: settings.configURL)
        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)
        let result = try await coordinator.forget(request)
        #expect(result.removed == 1 && settings.matchCount(request) == 0)
        #expect(try store.count() == 0)
        #expect(coordinator.problem != nil)
    }

    @Test func resolvesAfterSourcesAndOnlyPublishesChangesIncludingMoments() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = store
        let second = CoordinatorFeed(source: "second", list: {
            if try store.cursor(of: "second", inputID: "one") == nil {
                #expect(try store.count() == 1)
                #expect(try store.records().first?.project == nil)
            }
        })
        let coordinator = IngestCoordinator(store: store, adapters: [moment(), second])
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1))
        let day = start..<start.addingTimeInterval(86400)
        #expect(try await coordinator.timeline.timeline(in: day).projects.isEmpty)
        await coordinator.run()
        #expect(coordinator.problem == nil)
        let data = try await coordinator.timeline.timeline(in: day)
        #expect(data.projects == ["other"])
        #expect(data.days.first?.stretches.first?.extent.isEmpty == true)
        let published = coordinator.timeline.revision
        #expect(published > 0)
        let version = try store.reading { try $0.integer("PRAGMA data_version") }
        await coordinator.run()
        #expect(try store.reading { try $0.integer("PRAGMA data_version") } == version)
        #expect(coordinator.timeline.revision == published)
        let result = try await coordinator.forget(.source("pi"))
        #expect(result.removed == 1 && result.erased)
        #expect(coordinator.timeline.revision > published)
        #expect(try await coordinator.timeline.timeline(in: day).projects.isEmpty)
    }

    @Test func movesAndForeignCommitsRefreshTheDays() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = IngestCoordinator(store: store, adapters: [])
        await coordinator.run()
        let first = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_700_000_000))
        let third = Calendar.current.date(byAdding: .day, value: 2, to: first)!
        let end = Calendar.current.date(byAdding: .day, value: 3, to: first)!
        func turn(_ date: Date) throws -> ActivityRecord {
            try ActivityRecord(source: "pi", sourceReference: "moving", kind: .agentTurn, startMs: date.milliseconds)
        }
        try store.ingest([turn(first)])
        await coordinator.run()
        let timeline = coordinator.timeline
        #expect(try await timeline.timeline(in: first..<end).days.map { $0.stretches.count } == [1, 0, 0])
        var revision = timeline.revision
        try store.ingest([turn(third)])
        await coordinator.run()
        #expect(timeline.revision > revision)
        revision = timeline.revision
        #expect(try await timeline.timeline(in: first..<end).days.map { $0.stretches.count } == [0, 0, 1])
        try ActivityStore(directory: directory).forget(.source("pi"))
        await coordinator.run()
        #expect(timeline.revision > revision)
        #expect(try await timeline.timeline(in: first..<end).days.map { $0.stretches.count } == [0, 0, 0])
    }

    @Test func aLaterPassReadsFromTheFirstCursor() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = IngestGate()
        let feed = CoordinatorFeed(source: "codex", readBatch: { cursor in
            if let cursor {
                #expect(cursor.position == 42)
                gate.pause()
            }
            return SourceBatch(records: [], next: SourceCursor(position: 42))
        })
        let coordinator = IngestCoordinator(store: store, adapters: [feed])
        let passes = Task {
            await coordinator.run()
            await coordinator.run()
        }
        await gate.wait()
        passes.cancel()
        gate.release.signal()
        await passes.value
        #expect(coordinator.problem == nil)
    }

    @Test func launchFinishesAttributionWhenQuitFollowedTheLastSavedBatch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let adapter = moment()
        _ = try await offMain { [store] in try store.ingest(from: adapter) }
        let coordinator = IngestCoordinator(store: store, adapters: [moment()])
        await coordinator.run()
        #expect(try store.records().first?.project?.projectID == "other")
        #expect(coordinator.timeline.revision > 0)
    }

    @Test func aCaptureCleanupRetryDoesNotRepeatAnUnboundedDeletion() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sandbox = try Sandbox()
        defer { sandbox.remove() }
        let attempts = LockedCounter(), recorder = sandbox.recorder
        let settings = CaptureSettings(directory: sandbox.directory, openStore: { _ in
            attempts.increment()
            if attempts.value == 1 { throw MinniError.database("Text could not be cleared from the disk yet") }
            return recorder
        })
        let coordinator = IngestCoordinator(store: store, adapters: [], capture: settings)
        let result = try await coordinator.forget(.source("capture"))
        #expect(result.erasure == .waiting)
        await coordinator.run()
        #expect(!coordinator.pendingErasure)
        #expect(attempts.value == 2)
        #expect(recorder.calls == [.finish], "finishing disk cleanup must not issue a new Forget")
    }

    @Test func refusalDoesNotHideTheNextSourceOrLeakInputNames() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let broken = CoordinatorFeed(source: "broken", list: { throw SourceRefusal(reason: "Fixture unavailable") })
        let coordinator = IngestCoordinator(store: store, adapters: [broken, moment()])
        await coordinator.run()
        #expect(coordinator.problem == "broken · Fixture unavailable")
        #expect(try store.search("dandelion").first?.project?.projectID == "other")
    }

    @Test func quitHasAnIndependentDeadlineEvenWhenShutdownDoesNotReturn() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish() }
        let outcome = await QuitPolicy.finish(within: .milliseconds(100)) {
            for await _ in gate.stream { break }
            return .stayAndTell("Too late")
        }
        #expect(outcome == .quit)
    }

    @Test func aPassShowsProgressAndStopsWithinASource() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = IngestGate()
        let slow = CoordinatorFeed(source: "pi", readBatch: { cursor in
            if cursor == nil { gate.pause() } else { Issue.record("Read after quit") }
            return SourceBatch(records: [], next: SourceCursor(position: 1), hasMore: cursor == nil)
        })
        let coordinator = IngestCoordinator(store: store, adapters: [slow, CoordinatorFeed(source: "later")])
        let pass = Task { await coordinator.run() }
        await gate.wait()
        // Opening a file and delivering progress to the main actor are independent.
        if coordinator.progress == "Reading Pi…" {
            await withCheckedContinuation { continuation in
                _ = withObservationTracking { coordinator.progress } onChange: { continuation.resume() }
            }
        }
        #expect(coordinator.progress == "Reading Pi · 1 of 1")
        #expect(try store.count() == 0)
        pass.cancel()
        await pass.value
        gate.release.signal()
        #expect(try store.cursor(of: "later", inputID: "one") == nil)
        #expect(try store.cursor(of: "pi", inputID: "one") == nil)
        #expect(coordinator.progress == nil && coordinator.problem == nil)
    }

    @Test func captureForgetWaitsForIngestAndReconcilesBeforeReturning() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try makeLargeStore(count: 2, appEvents: 1)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = CaptureSettings(directory: folder, openStore: { folder in
            // A delayed capture lands after the preview but before the deletion takes its turn.
            let writer = try EventStore(directory: folder)
            let app = AppIdentity(bundleID: "dev.example.target", name: "Target App")
            let page = "https://target.example/late"
            let content = try CaptureGate(config: MinniConfig()).capture(
                app: app, window: WindowMetadata(title: "Test", url: page), read: { _ in "late arrival" })
            let input = EventInput(ts: 1, app: app.name, bundleID: app.bundleID, windowTitle: "Test",
                                   url: page, kind: "clipboard", text: "late arrival")
            try writer.insertCapturedEvent(input, content: #require(content))
            return writer
        })
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        try settings.setDecision(bundleID: "dev.example.other1", name: "Other 1", .allow)
        let gate = IngestGate(), calls = LockedCounter()
        let request = ForgetRequest(target: .site("target.example"), start: 0, end: Int64.max)
        let store = store
        let observer = CoordinatorFeed(source: "observer", list: { () throws in
            calls.increment()
            if calls.value == 1 { gate.pause() }
            if calls.value == 3 {
                #expect(settings.matchCount(request) == 0)
                #expect(try store.count(matching: ActivityFilter(sources: ["capture"])) == 1)
            }
        })
        let coordinator = IngestCoordinator(store: store, adapters: [observer, moment()], capture: settings)
        let run = Task { await coordinator.run() }
        await gate.wait()
        #expect(try store.count() == 2)
        let forget = Task { try await coordinator.forget(request) }
        await Task.yield()
        #expect(settings.matchCount(request) == 1)
        gate.release.signal()
        await run.value
        let result = try await forget.value
        #expect(result.removed == 2 && !result.pendingErasure)
        #expect(calls.value == 3)
        #expect(try store.search("dandelion").count == 1)
        #expect(try store.search("invented").map(\.appID) == ["dev.example.other1"])
    }

    /// Clearing the disk can take minutes. What was not forgotten comes back when the items are gone, not after that.
    @Test func theRestIsShownAgainWhileTheDiskIsStillBeingCleared() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 400, appEvents: 100))
        let gate = IngestGate()
        let settings = CaptureSettings(directory: folder, openStore: { folder in
            let store = try EventStore(directory: folder)
            nonisolated(unsafe) var isFirst = true
            store.watching { if $0 == "merge", isFirst { isFirst = false; gate.pause() } }
            return store
        })
        for app in ["target", "other1"] { try settings.setDecision(bundleID: "dev.example." + app, name: app, .allow) }
        let coordinator = IngestCoordinator(store: store, adapters: [moment()], capture: settings)
        await coordinator.run()
        let screen = CaptureModel(settings: settings)
        screen.coordinator = coordinator
        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)
        let forget = Task { try await coordinator.forget(request) }
        await gate.wait()
        // The Forget now stands still in the middle of clearing.
        let deadline = ContinuousClock.now + .seconds(60)
        while coordinator.finishingCapture, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!coordinator.finishingCapture, "still hidden")
        #expect(coordinator.pendingErasure, "and said to be unfinished")
        #expect(try !store.hidingCapture)
        #expect(try store.search("Invented", limit: 1_000).allSatisfy { $0.appID != "dev.example.target" })
        #expect(try store.count(matching: ActivityFilter(sources: ["capture"])) > 0)
        #expect(settings.matchCount(request) == 0)
        await screen.reload()
        #expect(screen.snapshot.storeProblem == nil && !screen.snapshot.seenApps.isEmpty)
        gate.release.signal()
        let result = try await forget.value
        #expect(result.removed == 100 && !result.pendingErasure)
        #expect(!coordinator.finishingCapture, "the end of the Forget hid it again")
    }

    /// Quitting during the clearing: the next launch shows everything at once and finishes the rest.
    @Test func theNextLaunchFinishesClearingWithoutHidingAnything() async throws {
        let folder = try removedAfterTest(makeLargeStore(count: 400, appEvents: 100))
        let settings = CaptureSettings(directory: folder)
        for app in ["target", "other1"] { try settings.setDecision(bundleID: "dev.example." + app, name: app, .allow) }
        await IngestCoordinator(store: store, adapters: [], capture: settings).run()
        let child = childProcess()
        child.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/store-helper")
        child.arguments = ["forget", folder.path, "dev.example.target", "step", "clear", "1"]
        try child.run()
        child.waitUntilExit()
        try #require(child.terminationReason == .uncaughtSignal)
        #expect(EventStore.clearingForget(in: folder))
        let next = IngestCoordinator(store: store, adapters: [], capture: settings)
        #expect(next.pendingErasure)
        await next.run()
        #expect(!next.pendingErasure && next.cleanupProblem == nil)
        #expect(try store.search("Invented", limit: 1_000).allSatisfy { $0.appID != "dev.example.target" })
        #expect(try store.count(matching: ActivityFilter(sources: ["capture"])) > 0)
        #expect(!EventStore.clearingForget(in: folder))
    }

    @Test func aHeldReadMakesErasurePendingUntilTheNextRun() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = IngestCoordinator(store: store, adapters: [moment()])
        await coordinator.run()
        var reader: OpaquePointer?
        try #require(sqlite3_open_v2(store.file.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(reader) }
        try #require(sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM records", nil, nil, nil) == SQLITE_OK)
        let result = try await coordinator.forget(.timeMs(1_000..<1_001))
        #expect(result.erasure == .waiting && coordinator.pendingErasure)
        #expect(try store.search("dandelion").isEmpty)
        try #require(sqlite3_exec(reader, "COMMIT", nil, nil, nil) == SQLITE_OK)
        await coordinator.run()
        #expect(!coordinator.pendingErasure)
        #expect(try store.reading { try $0.integer("SELECT count(*) FROM erasures") } == 0)
    }

    @Test func anErasureThatFailsIsExplainedUntilOneSucceeds() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = IngestCoordinator(store: store, adapters: [moment()])
        await coordinator.run()
        var other: OpaquePointer?
        try #require(sqlite3_open_v2(store.file.path, &other, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(other) }
        try #require(sqlite3_exec(other, "CREATE TRIGGER stop BEFORE DELETE ON erasures BEGIN SELECT RAISE(ABORT, 'no'); END", nil, nil, nil) == SQLITE_OK)
        let result = try await coordinator.forget(.timeMs(1_000..<1_001))
        #expect(!result.erased && coordinator.pendingErasure)
        #expect(coordinator.status(agent: "Paused").contains("its text is still on this disk"))
        #expect(try store.search("dandelion").isEmpty)
        try #require(sqlite3_exec(other, "DROP TRIGGER stop", nil, nil, nil) == SQLITE_OK)
        await coordinator.run()
        #expect(coordinator.status(agent: "Paused") == "Paused")
    }
}

@Suite(.limited) struct CaptureIndicatorTests {
    @Test func reportsOnlyWhatTheAgentSaysWithoutRepeatingTheAppName() {
        #expect(CaptureIndicator.label("Rúnir, not capturing: Private Notebook is excluded") == "Not capturing · excluded")
        #expect(CaptureIndicator.label("Minni, capturing") == "Capturing")
        #expect(CaptureIndicator.label("Minni, waiting for your answer · notes") == "Waiting for a choice")
        #expect(CaptureIndicator.label("Minni, paused until 18:30") == "Paused")
        #expect(CaptureIndicator.label("Minni, not capturing: capturing is excluded") == "Not capturing · excluded")
        #expect(CaptureIndicator.label("Minni needs Accessibility permission") == "Capture needs Accessibility permission")
        #expect(CaptureIndicator.label("Minni, not capturing · private window") == "Not capturing · private window")
        #expect(CaptureIndicator.label("Minni, not capturing · text recognition failed") == "Not capturing · text recognition failed")
        #expect(CaptureIndicator.label("Minni, a settings change is not saved yet") == "Capture settings not saved")
        #expect(CaptureIndicator.label("Minni, not capturing · unknown situation") == "Not capturing")
        #expect(CaptureIndicator.label("something unknown") == nil)
    }
}
