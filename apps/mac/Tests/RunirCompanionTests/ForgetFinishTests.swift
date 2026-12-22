import CSQLite
import Foundation
import MinniCore
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// A Forget that was cut off is finished by the next window: what it takes, and above all what it leaves.
/// All sessions and captures are invented.
@Suite(.limited, .serialized) struct ForgetFinishTests {
    private struct CutOff: Error {}

    private let root: URL
    private var store: URL { root.appendingPathComponent("store") }
    private var sessions: URL { root.appendingPathComponent("sessions") }
    private var mark: Data? { FileManager.default.contents(atPath: store.appendingPathComponent("owner-change").path) }
    /// When the owner confirmed.
    private let confirmed = Date.now.milliseconds - 60_000

    init() throws {
        root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // MARK: Invented activity

    private static func line(_ text: String, at ms: Int64) -> String {
        #"{"type":"message","id":"\#(text)","message":{"role":"user","content":"\#(text)","timestamp":\#(ms)}}"# + "\n"
    }

    private static func append(_ text: String, at ms: Int64, in sessions: URL) throws {
        let folder = sessions.appendingPathComponent("work"), file = folder.appendingPathComponent("a.jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) {
            try Data((#"{"type":"session","version":3,"id":"invented","cwd":"/invented/garden"}"# + "\n").utf8).write(to: file)
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line(text, at: ms).utf8))
        try handle.close()
    }
    private func append(_ text: String, _ offset: Int64) throws { try Self.append(text, at: confirmed + offset, in: sessions) }

    private static func record(_ name: String, _ source: SourceID, from start: Int64, until end: Int64? = nil, folder: String? = nil) throws -> ActivityRecord {
        try ActivityRecord(source: source, sourceReference: name, kind: .agentTurn, startMs: start, endMs: end, workingFolder: folder, text: name)
    }

    /// The Pi sessions, or those of `files`, as they are read in the app. Its second pass comes after the removal.
    private struct Sessions: SessionAdapter {
        let files: any SessionAdapter
        var listed = LockedCounter()
        var onListing: @Sendable (Int) throws -> Void = { _ in }
        var source: SourceID { files.source }

        init(_ folder: URL, onListing: @escaping @Sendable (Int) throws -> Void = { _ in }) {
            self.init(PiSessionAdapter(sessionsFolder: folder), onListing: onListing)
        }
        init(_ files: any SessionAdapter, onListing: @escaping @Sendable (Int) throws -> Void) { (self.files, self.onListing) = (files, onListing) }
        func inputs() throws -> [SourceInput] {
            listed.increment()
            try onListing(listed.value)
            return try files.inputs()
        }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch { try files.read(input, after: cursor) }
    }

    /// `old` was read before the Forget, with something of another source beside it.
    private func readOnce() async throws {
        try append("quillwort", -5_000)
        let store = try ActivityStore(directory: store)
        try store.ingest([Self.record("neighbour", "beta", from: confirmed - 5_000)])
        await IngestCoordinator(store: store, adapters: [Sessions(sessions)]).run()
        #expect(try texts(store) == ["neighbour", "quillwort"])
    }

    // MARK: What is there afterwards

    private func texts(_ store: ActivityStore) throws -> [String] { try store.records().map(\.text).sorted() }

    private func forgotten(_ store: ActivityStore) throws -> Set<String> {
        Set(try store.reading { try $0.query("SELECT id FROM forgotten") { $0.text(0) ?? "" } })
    }

    /// The whole of the store that matters here, to see that nothing at all changed.
    private struct Contents: Equatable { let records: [ActivityRecord], forgotten: Set<String>, cursors: [String] }
    private func contents() throws -> Contents {
        let store = try ActivityStore(directory: store)
        return Contents(records: try store.records(), forgotten: try forgotten(store), cursors: try store.reading {
            try $0.query("SELECT source, input_id, position, revision FROM cursors ORDER BY 1, 2") {
                "\($0.text(0) ?? "") \($0.text(1) ?? "") \($0.integer(2) ?? 0) \($0.integer(3) ?? 0)"
            }
        })
    }

    private func isInAFileOfTheStore(_ word: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).contains {
            try Data(contentsOf: $0).range(of: Data(word.utf8)) != nil
        }
    }

    // MARK: The next window

    private func finish(adapters: [any SourceAdapter], capture: CaptureSettings? = nil,
                        now: @escaping @Sendable () -> Int64 = { Date.now.milliseconds }) async throws -> FinishedForget? {
        let window = try StoreWindow(directory: store)
        return try await IngestCoordinator.finishInterruptedForget(in: window, adapters: adapters, capture: capture, now: now)
    }

    /// Leaves the mark as a window does that ends in the middle of a Forget, after `work`.
    private func cutOff(_ scope: OwnerChange.Forget.Scope, folder: Data? = nil,
                        after work: @escaping @Sendable (ActivityStore) async throws -> Void = { _ in }) async throws {
        let window = try StoreWindow(directory: store)
        await #expect(throws: CutOff.self) {
            try await window.turn(.forget(.init(scope, captureFolder: folder)), confirmedMs: confirmed) {
                try await work($0)
                throw CutOff()
            }
        }
        try #require(mark != nil)
    }

    // MARK: Killed

    /// In the child: dies before the n-th statement that the writing connection runs after the removal is committed.
    private enum Statements {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var removal = 0, count = 0, target = 0
        static var since: Int { lock.withLock { count } }

        static func watch(dyingAt n: Int) {
            lock.withLock { target = n }
            let opened: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafeRawPointer?) -> Int32 = { database, _, _ in
                sqlite3_trace_v2(database, UInt32(SQLITE_TRACE_STMT), { _, _, statement, sql in
                    let statement = OpaquePointer(statement)
                    guard sqlite3_db_readonly(sqlite3_db_handle(statement), "main") == 0, let sql else { return 0 }
                    ForgetFinishTests.Statements.begins(String(cString: sql.assumingMemoryBound(to: CChar.self)))
                    return 0
                }, nil)
            }
            sqlite3_auto_extension(unsafeBitCast(opened, to: (@convention(c) () -> Void).self))
        }

        private static func begins(_ sql: String) {
            lock.withLock {
                // Only the Forget deletes records here. Its transaction is over once a statement follows the commit.
                switch removal {
                case 0: if sql.hasPrefix("DELETE FROM records WHERE") { removal = 1 }
                case 1: if sql == "COMMIT" { removal = 2 }
                default:
                    count += 1
                    if count == target { die() }
                }
            }
        }

        static func die() -> Never { kill(getpid(), SIGKILL); while true { pause() } }
    }

    /// A window in a process of its own forgets the Pi sessions as the app does, and is killed: `at` a statement after
    /// the removal, or if that is never reached right before the mark goes; with 0 while it waits for its turn.
    private func killAWindow(at: Int) async throws {
        setenv("RUNIR_FINISH_ROOT", root.path, 1)
        setenv("RUNIR_FINISH_CONFIRMED", "\(confirmed)", 1)
        setenv("RUNIR_FINISH_AT", "\(at)", 1)
        defer { for name in ["ROOT", "CONFIRMED", "AT"] { unsetenv("RUNIR_FINISH_" + name) } }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let environment = ProcessInfo.processInfo.environment
            let root = URL(fileURLWithPath: environment["RUNIR_FINISH_ROOT"]!), at = Int(environment["RUNIR_FINISH_AT"]!)!
            let confirmed = Int64(environment["RUNIR_FINISH_CONFIRMED"]!)!, sessions = root.appendingPathComponent("sessions")
            if at > 0 { Statements.watch(dyingAt: at) }
            let window = try StoreWindow(directory: root.appendingPathComponent("store"))
            try await StoreWindow.$onStep.withValue({ step in
                if step == .wait, at == 0 { Statements.die() }
                if step == .remove {
                    try Data("\(Statements.since)".utf8).write(to: root.appendingPathComponent("statements"))
                    Statements.die()
                }
            }) {
                try await window.turn(.forget(.init(.activity(.source("pi")))), confirmedMs: confirmed) { store in
                    let adapter = Sessions(sessions) {
                        // Written after the confirmation, and stored by the dead window's own second pass.
                        if $0 == 2 { try ForgetFinishTests.append("larkspur", at: confirmed + 1_000, in: sessions) }
                    }
                    _ = try await IngestCoordinator(store: store, adapters: [adapter]).forget(.source("pi"), confirmedMs: confirmed)
                }
            }
        }
    }

    /// Starts over with the same invented past.
    private func startOver() throws {
        for folder in [store, sessions] { try? FileManager.default.removeItem(at: folder) }
    }

    @Test func killedAfterTheRemovalAndAtEachLaterPointTheNextWindowTakesOnlyWhatCameBefore() async throws {
        try await readOnce()
        try await killAWindow(at: .max)
        let all = try #require(Int(String(contentsOf: root.appendingPathComponent("statements"), encoding: .utf8)))
        try #require(all > 20, "the statements after the removal were not counted")
        let spread = ProcessInfo.processInfo.environment["RUNIR_CRASH_ALL"] == "1" ? Array(1...all) : (0..<6).map { 1 + $0 * (all - 1) / 5 }
        var storedByTheDead = 0
        for at in spread + [.max] {
            try startOver()
            try await readOnce()
            try await killAWindow(at: at)
            try #require(mark != nil, "killed at \(at) of \(all)")
            do {
                let left = try ActivityStore(directory: store, migrations: StoreSchema.migrations, deferErasure: true)
                let found = try texts(left)
                #expect(!found.contains("quillwort"), "the removal was committed")
                if found.contains("larkspur") { storedByTheDead += 1 }
            }
            if try !String(contentsOf: sessions.appendingPathComponent("work/a.jsonl"), encoding: .utf8).contains("larkspur") { try append("larkspur", 1_000) }
            // Unread when it was killed, and written out of order.
            try append("sedgewren", -1_000)
            try append("marigold", 2_000)

            let finished = try #require(await finish(adapters: [Sessions(sessions)]))
            #expect(finished.kept == 2 && finished.removal.erased, "killed at \(at) of \(all)")
            #expect(mark == nil)
            let store = try ActivityStore(directory: store)
            #expect(try texts(store) == ["larkspur", "marigold", "neighbour"], "killed at \(at) of \(all)")
            #expect(try forgotten(store).isDisjoint(with: store.records().map(\.id)))
            #expect(try forgotten(store).count == 2)
            for word in ["quillwort", "sedgewren"] { #expect(try !isInAFileOfTheStore(word), "\(word), killed at \(at) of \(all)") }
            // What is gone stays gone, and what stayed stays, also when everything is read again.
            try store.resetCursors(of: "pi")
            await IngestCoordinator(store: store, adapters: [Sessions(sessions)]).run()
            #expect(try texts(store) == ["larkspur", "marigold", "neighbour"])
        }
        #expect(storedByTheDead > 0, "no kill came after the dead window's second pass")
        print("Killed at \(spread.count + 1) of \(all) statements after the removal; \(storedByTheDead) times after its second pass")
    }

    // MARK: The bound

    @Test(arguments: ["source", "project", "time"]) func whatBeginsAtTheConfirmationOrLaterIsKept(_ kind: String) async throws {
        let garden = "/invented/garden", pond = "/invented/pond", t = confirmed
        let scope: ForgetScope = switch kind {
        case "source": .source("alpha")
        case "project": .project("garden")
        default: .timeMs((t - 5_000)..<(t + 5_000))
        }
        do {
            let store = try ActivityStore(directory: store)
            try store.assignProject(Project(id: "garden", name: "Garden"), toWorkingFolder: garden)
            try store.assignProject(Project(id: "pond", name: "Pond"), toWorkingFolder: pond)
            try store.ingest([
                Self.record("before", "alpha", from: t - 1, folder: garden),
                // It began before, so it was there to be seen when the owner confirmed.
                Self.record("across", "alpha", from: t - 10, until: t + 10, folder: garden),
                Self.record("at", "alpha", from: t, folder: garden),
                Self.record("after", "alpha", from: t + 1, folder: garden),
                // Matches none of the three scopes.
                Self.record("other", "beta", from: t - 10_000, folder: pond)
            ])
            try ProjectResolver.attribute(in: store)
        }
        try await cutOff(.activity(scope))
        let finished = try #require(await finish(adapters: []))
        #expect(finished.removal.removed == 2 && finished.kept == 2)
        let store = try ActivityStore(directory: store)
        #expect(try texts(store) == ["after", "at", "other"])
        #expect(try forgotten(store).count == 2)
        #expect(try forgotten(store).isDisjoint(with: store.records().map(\.id)))
        #expect(try store.records().first { $0.text == "after" }?.project?.projectID == "garden")
    }

    /// A source that could not be listed at first is read by the pass after the removal. What that brings from before the
    /// confirmation goes too, or the Forget would be called finished with it still there to find.
    @Test func whatTheLastPassBringsFromBeforeTheConfirmationGoesToo() async throws {
        let t = confirmed, claude = root.appendingPathComponent("claude")
        func line(_ text: String, at ms: Int64) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "type": "user", "uuid": text, "sessionId": "invented", "entrypoint": "t3-code", "cwd": "/invented/garden", "isSidechain": false,
                "timestamp": Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date(timeIntervalSince1970: Double(ms) / 1000)),
                "message": ["role": "user", "content": text]
            ] as [String: Any]) + Data("\n".utf8)
        }
        try FileManager.default.createDirectory(at: claude.appendingPathComponent("garden"), withIntermediateDirectories: true)
        try (line("sedgewren", at: t - 1_000) + line("larkspur", at: t + 1_000)).write(to: claude.appendingPathComponent("garden/invented.jsonl"))
        try ActivityStore(directory: store).ingest([ActivityRecord(
            source: "codex", sourceReference: "quillwort", kind: .ownerTurn, startMs: t - 5_000, startedFrom: "T3 Code", text: "quillwort")])
        try await cutOff(.activity(.source(.t3Code)))

        let sessions = Sessions(ClaudeCodeAdapter(root: claude)) { if $0 == 1 { throw SourceRefusal(reason: "Not now") } }
        let finished = try #require(await finish(adapters: [sessions]))
        let store = try ActivityStore(directory: store)
        #expect(try texts(store) == ["larkspur"] && forgotten(store).count == 2)
        #expect(finished.removal.removed == 2 && finished.removal.confirmed && finished.kept == 1 && mark == nil)
    }

    // MARK: The clock

    @Test func aClockBehindTheConfirmationRemovesNothing() async throws {
        try await readOnce()
        try await cutOff(.activity(.source("pi")))
        try append("sedgewren", -1_000)
        let before = try contents(), left = mark, adapter = Sessions(sessions), t = confirmed
        await #expect(throws: ForgetNotFinished.clockBehind) { try await finish(adapters: [adapter], now: { t - 1 }) }
        #expect(try contents() == before && mark == left)
        #expect(adapter.listed.value == 0, "nothing is read either")

        // Set back while the pass goes on.
        let set = Sessions(sessions)
        await #expect(throws: ForgetNotFinished.clockBehind) { try await finish(adapters: [set], now: { set.listed.value == 0 ? t : t - 1 }) }
        #expect(try texts(ActivityStore(directory: store)) == ["neighbour", "quillwort", "sedgewren"])
        #expect(try contents().forgotten.isEmpty && mark == left)

        // Once the clock is right it is finished.
        let finished = try #require(await finish(adapters: [Sessions(sessions)], now: { t }))
        #expect(finished.removal.removed == 2 && mark == nil)
        #expect(try texts(ActivityStore(directory: store)) == ["neighbour"])
    }

    // MARK: Which marks

    @Test func withoutAForgetToFinishNothingIsTouched() async throws {
        try await readOnce()
        let before = try contents(), adapter = Sessions(sessions)
        #expect(try await finish(adapters: [adapter]) == nil)
        // A correction that was cut off asks nothing.
        let path = store.appendingPathComponent("owner-change")
        try OwnerChange(.turn, confirmedMs: confirmed).bytes.write(to: path)
        #expect(try await finish(adapters: [adapter]) == nil)
        #expect(mark == nil)
        // One that nobody here understands is the owner's to discard.
        try Data("{}".utf8).write(to: path)
        await #expect(throws: ForgetNotFinished.unknownMark) { try await finish(adapters: [adapter]) }
        #expect(mark == Data("{}".utf8))
        try FileManager.default.removeItem(at: path)
        #expect(try contents() == before && adapter.listed.value == 0)
    }

    /// The mark may outlive the Forget it stood for. Finishing it once more takes nothing that came since.
    @Test func finishedOnceMoreItTakesNothingElse() async throws {
        try await readOnce()
        try await cutOff(.activity(.source("pi")))
        try append("marigold", 2_000)
        _ = try await StoreWindow.$onStep.withValue({ if $0 == .void || $0 == .remove { throw POSIXError(.EIO) } }) {
            try await finish(adapters: [Sessions(sessions)])
        }
        try #require(mark != nil)
        try append("larkspur", 3_000)
        let finished = try #require(await finish(adapters: [Sessions(sessions)]))
        #expect(finished.removal.removed == 0 && finished.kept == 2 && mark == nil)
        #expect(try texts(ActivityStore(directory: store)) == ["larkspur", "marigold", "neighbour"])
    }

    enum NeverBegun: CaseIterable { case killedWhileWaiting, cancelled, refused }

    /// The window ended while the Forget still waited for its turn, or the owner cancelled it, or it was refused in
    /// words, and its mark was still there. Nothing had been removed, and the next window must not do it by itself:
    /// it asks again, or sees that it was withdrawn.
    @Test(arguments: NeverBegun.allCases) func aForgetThatNeverBeganRemovesNothingByItself(_ how: NeverBegun) async throws {
        try await readOnce()
        let before = try contents()
        if how == .killedWhileWaiting {
            try await killAWindow(at: 0)
        } else {
            // In a task of its own: the test goes on after the cancellation.
            let asked = Task { [store, confirmed] in
                let window = try StoreWindow(directory: store)
                try await StoreWindow.$onStep.withValue({ step in
                    if step == .wait, how == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                    if [.flushFolder, .flushFolderAgain].contains(step), how == .refused { throw POSIXError(.EIO) }
                    if step == .remove { throw POSIXError(.EIO) }
                }) {
                    try await window.turn(.forget(.init(.activity(.source("pi")))), confirmedMs: confirmed) { _ in
                        Issue.record("the Forget was carried out")
                    }
                }
            }
            await #expect(throws: StoreWindowError.markNotRemoved) { try await asked.value }
        }
        #expect(try contents() == before)
        do { _ = try await finish(adapters: [Sessions(sessions)]) } catch { #expect(!(error is CancellationError)) }
        let after = try contents()
        #expect(after.records == before.records && after.forgotten.isEmpty)
    }

    // MARK: Captured activity, in an invented folder

    private struct Captured {
        let folder: URL
        let settings: CaptureSettings
        func count(_ target: ForgetTarget = .everything, _ range: ClosedRange<Int64> = 0...(.max)) -> Int? {
            settings.matchCount(.init(target: target, start: range.lowerBound, end: range.upperBound))
        }
    }

    /// 40 captures, the first 20 of one app. The confirmation falls among those.
    private func captured() async throws -> (Captured, confirmed: Int64) {
        let folder = try removedAfterTest(makeLargeStore(count: 40, appEvents: 20)), settings = CaptureSettings(directory: folder)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        for n in 20..<40 { try settings.setDecision(bundleID: "dev.example.other\(n)", name: "Other \(n)", .allow) }
        let store = try ActivityStore(directory: store)
        await IngestCoordinator(store: store, adapters: [], capture: settings).run()
        let events = try store.records(matching: ActivityFilter(sources: ["capture"]))
        try #require(events.count == 40)
        return (Captured(folder: folder, settings: settings), events[10].startMs)
    }

    private static let target = ForgetTarget.app("dev.example.target")

    /// A test of captures has a confirmation of its own, among them.
    private func cutOff(_ scope: OwnerChange.Forget.Scope, at confirmed: Int64, folder: Data?) async throws {
        let window = try StoreWindow(directory: store)
        await #expect(throws: CutOff.self) {
            try await window.turn(.forget(.init(scope, captureFolder: folder)), confirmedMs: confirmed) { _ in throw CutOff() }
        }
    }

    @Test(arguments: ["app", "time"]) func theCaptureSideStopsAtTheConfirmationToo(_ kind: String) async throws {
        let (capture, t) = try await captured()
        let scope: OwnerChange.Forget.Scope = kind == "app"
            ? .captured(.app("dev.example.target"), from: 0, through: .max) : .activity(.timeMs(0..<(.max)))
        try await cutOff(scope, at: t, folder: capture.settings.captureIdentity())
        let finished = try #require(await finish(adapters: [], capture: capture.settings))
        #expect(finished.kept == (kind == "app" ? 10 : 30))
        #expect(finished.removal.confirmed)
        #expect(capture.count(Self.target) == 10 && capture.count() == 30)
        #expect(capture.count(.everything, 0...(t - 1)) == 0)
        let left = try ActivityStore(directory: store).records()
        #expect(left.count == 30 && left.allSatisfy { $0.startMs >= t })
        #expect(mark == nil)
    }

    @Test func killedInTheCaptureStoreItIsFinishedWithinTheSameBound() async throws {
        let (capture, t) = try await captured()
        setenv("RUNIR_FINISH_ROOT", root.path, 1)
        setenv("RUNIR_FINISH_CAPTURE", capture.folder.path, 1)
        setenv("RUNIR_FINISH_CONFIRMED", "\(t)", 1)
        defer { for name in ["ROOT", "CAPTURE", "CONFIRMED"] { unsetenv("RUNIR_FINISH_" + name) } }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let environment = ProcessInfo.processInfo.environment, confirmed = Int64(environment["RUNIR_FINISH_CONFIRMED"]!)!
            let settings = CaptureSettings(directory: URL(fileURLWithPath: environment["RUNIR_FINISH_CAPTURE"]!), openStore: { folder in
                let store = try EventStore(directory: folder)
                store.deleteInShortTurns()
                store.watching { if $0 == "delete" { Statements.die() } }
                return store
            })
            let scope = OwnerChange.Forget.Scope.captured(.app("dev.example.target"), from: 0, through: .max)
            let window = try StoreWindow(directory: URL(fileURLWithPath: environment["RUNIR_FINISH_ROOT"]!).appendingPathComponent("store"))
            try await window.turn(.forget(.init(scope, captureFolder: settings.captureIdentity())), confirmedMs: confirmed) { store in
                _ = try await IngestCoordinator(store: store, adapters: [], capture: settings)
                    .forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: confirmed - 1))
            }
        }
        try #require(mark != nil)
        let finished = try #require(await finish(adapters: [], capture: capture.settings))
        #expect(finished.removal.confirmed && mark == nil)
        #expect(capture.count() == 30 && capture.count(Self.target) == 10)
        let store = try ActivityStore(directory: store)
        #expect(try store.records().count == 30 && store.records().allSatisfy { $0.startMs >= t })
        #expect(!store.captureCleanup.marked)
    }

    /// One mark is about another folder than the one in use, the other about none.
    @Test(arguments: [true, false]) func onlyTheCaptureFolderTheOwnerMeantIsTouched(isOther: Bool) async throws {
        let (capture, t) = try await captured()
        try await cutOff(.activity(.timeMs(0..<t)), at: t, folder: isOther ? Data("1/2".utf8) : nil)
        if isOther {
            let before = try contents()
            await #expect(throws: ForgetNotFinished.otherCaptureFolder) { try await finish(adapters: [], capture: capture.settings) }
            await #expect(throws: ForgetNotFinished.otherCaptureFolder) { try await finish(adapters: []) }
            #expect(try contents() == before && mark != nil)
        } else {
            let finished = try #require(await finish(adapters: [], capture: capture.settings))
            #expect(finished.removal.removed == 10 && mark == nil)
            #expect(try ActivityStore(directory: store).count() == 30)
        }
        #expect(capture.count() == 40)
    }

    // MARK: Where it may run

    /// Every file and lock is used off the main thread, in a process of its own where nothing else uses that thread.
    @Test func finishingLeavesTheMainThreadAlone() async throws {
        try await readOnce()
        try await cutOff(.activity(.source("pi")))
        try append("sedgewren", -1_000)
        setenv("RUNIR_FINISH_ROOT", root.path, 1)
        defer { unsetenv("RUNIR_FINISH_ROOT") }
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            try await ForgetFinishTests.finishFromTheMainThread()
        }
        if let said = result?.standardErrorContent, !said.isEmpty { Issue.record("\(String(decoding: said, as: UTF8.self))") }
        #expect(try texts(ActivityStore(directory: store)) == ["neighbour"])
    }

    @MainActor private static func finishFromTheMainThread() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_FINISH_ROOT"]!)
        Launch.listenForFileUse { FileHandle.standardError.write(Data("on the main thread: \($0)\n".utf8)) }
        let window = try await offMain { try StoreWindow(directory: root.appendingPathComponent("store")) }
        let finished = try await IngestCoordinator.finishInterruptedForget(in: window, adapters: [Sessions(root.appendingPathComponent("sessions"))])
        guard finished?.removal.removed == 2 else { fatalError("\(String(describing: finished))") }
    }

    // MARK: Words

    @Test(arguments: [(0, nil), (1, "1 matching item recorded since then was kept."), (3, "3 matching items recorded since then were kept.")] as [(Int?, String?)])
    func itSaysWhatWasKept(_ kept: Int?, _ rest: String?) {
        let words = FinishedForget(removal: .init(removed: 1, erasure: .complete, problem: nil), confirmedMs: 0, kept: kept).words
        #expect(words.hasPrefix("Finished the Forget from "))
        #expect(rest.map(words.hasSuffix) ?? words.hasSuffix("."))
        #expect(words.contains("kept") == (rest != nil))
    }
}
