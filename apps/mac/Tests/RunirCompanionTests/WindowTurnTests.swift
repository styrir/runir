import Foundation
import MinniCore
import RunirTestRun
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// What the window makes of its turn: its models, tried without a window on the screen. All activity is invented.
@Suite(.limited, .serialized) @MainActor struct WindowTurnTests {
    private let root: URL
    /// A test run's folder, so that the app's own way of opening can be tried on it.
    private let run: TestRunFolder
    private var folder: URL { run.activity }
    private var markPath: URL { folder.appendingPathComponent("owner-change") }
    private var mark: Data? { FileManager.default.contents(atPath: markPath.path) }
    /// When the owner confirmed.
    private let confirmed = Date.now.milliseconds - 60_000

    init() throws {
        root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        run = try TestRunFolder.create(path: root.appendingPathComponent("run").path, realLocations: [])
    }

    // MARK: Invented activity

    private static func record(_ name: String, _ source: SourceID = "alpha", at ms: Int64) throws -> ActivityRecord {
        try ActivityRecord(source: source, sourceReference: name, sessionID: "invented", kind: .ownerTurn, startMs: ms,
                           workingFolder: "/invented/garden", text: "dandelion " + name)
    }

    /// Two that a Forget of alpha takes, one that began after the confirmation and one of another source.
    private func fill() throws -> ActivityStore {
        let store = try ActivityStore(directory: folder)
        try store.ingest([Self.record("one", at: confirmed - 5_000), Self.record("two", at: confirmed - 1),
                          Self.record("later", at: confirmed), Self.record("other", "beta", at: confirmed - 5_000)])
        // As a pass leaves them, so that no later one has a reason to change them.
        try ProjectResolver.attribute(in: store)
        return store
    }

    /// Without those of alpha from before the confirmation.
    private func kept(of records: [String: [String?]]) -> [String: [String?]] {
        records.filter { !$0.value.contains("one") && !$0.value.contains("two") }
    }

    private var forgetAlpha: OwnerChange { OwnerChange(.forget(.init(.activity(.source("alpha")))), confirmedMs: confirmed) }

    /// What a window left behind that ended in the middle of a Forget.
    private func leave(_ change: OwnerChange, _ phase: OwnerChange.Phase) throws {
        try change.bytes(as: phase).write(to: markPath)
    }

    /// For what surely comes. The limit only ends a test that is failing anyway.
    private func wait(until isSo: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(120)
        while !isSo() {
            try #require(.now < limit, "it never came")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: The guard on a Forget that could not be withdrawn

    @Test func aForgetThatCouldNotBeWithdrawnIsNotResumed() async throws {
        let window = try StoreWindow(directory: folder), change = forgetAlpha
        try leave(change, .pending)
        let asked = try window.askToDiscard()
        StoreWindow.$onStep.withValue({ if $0 == .void || $0 == .remove { throw POSIXError(.EIO) } }) {
            #expect(throws: StoreWindowError.notWithdrawn) { try window.discard(asked) }
        }
        #expect(throws: StoreWindowError.notWithdrawn) { try window.resume(change) }
        #expect(try Data(contentsOf: markPath) == change.bytes(as: .pending), "whoever finds it has to ask")
    }

    // MARK: A window that starts

    @Test func aStartingWindowFinishesWhatHadBegunBeforeAnythingIsOpened() async throws {
        let before = try everyRecord(in: fill()), launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch)
        try leave(forgetAlpha, .started)
        let turns = try await Launch.window(launch, capture: capture)
        let path = markPath.path, opened = LockedCounter()
        let ingest = try await Launch.coordinator(launch, capture: capture, turns: turns, reads: Launch.reads(launch)) { folder in
            opened.increment()
            #expect(!FileManager.default.fileExists(atPath: path), "opened before the Forget was finished")
            return try ActivityStore(forReading: folder)
        }
        #expect(opened.value == 1)
        #expect(try everyRecord(in: ingest.store) == kept(of: before))
        #expect(kept(of: before).count == 2)
        #expect(turns.note?.hasSuffix("1 matching item recorded since then was kept.") == true)
        #expect(turns.stage == nil && !ingest.isHidden)
    }

    /// Has been opened the way the app does it, with the store's adapter replaced where that matters.
    private func started(_ store: ActivityStore, adapters: [any SourceAdapter] = [], capture: CaptureSettings? = nil) async throws -> (WindowTurn, IngestCoordinator) {
        let window = try await offMain { [folder] in try StoreWindow(directory: folder) }, confirmed = confirmed
        let turns = WindowTurn(window: window, adapters: adapters, capture: capture, now: { confirmed })
        await turns.settle()
        let ingest = IngestCoordinator(store: store, adapters: adapters, capture: capture, turns: turns)
        await ingest.prepare()
        return (turns, ingest)
    }

    /// It was cut off while it waited. The whole of the app's opening stands still until the owner has answered.
    @Test(arguments: ["finish", "discard"]) func anInterruptedWaitIsTheOwnersToAnswer(_ answer: String) async throws {
        let store = try fill(), before = try everyRecord(in: store), change = forgetAlpha
        try leave(change, .pending)
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch)
        let turns = try await Launch.window(launch, capture: capture), opened = LockedCounter()
        let opening = Task {
            try await Launch.coordinator(launch, capture: capture, turns: turns, reads: Launch.reads(launch)) {
                opened.increment()
                return try ActivityStore(forReading: $0)
            }
        }
        try await wait { turns.stage == .asks(change) }
        #expect(turns.words?.title == "A Forget was interrupted before it began." && turns.answers.isHidden)
        if answer == "finish" {
            await turns.finish()
        } else {
            await turns.askToDiscard()
            let asked = try #require(turns.asked)
            #expect(try mark == change.bytes, "the first yes discards nothing")
            #expect(opened.value == 0)
            await turns.discard(asked)
        }
        let ingest = try await opening.value
        #expect(opened.value == 1 && mark == nil && !ingest.isHidden && turns.closeWarning == nil)
        #expect(try everyRecord(in: store) == (answer == "finish" ? kept(of: before) : before))
    }

    /// Gives what it is told to, and nothing more once that is read.
    private static func feed(_ records: [ActivityRecord], onListing: @escaping @Sendable () throws -> Void = {}) -> CoordinatorFeed {
        CoordinatorFeed(source: "alpha", list: onListing) { SourceBatch(records: $0 == nil ? records : [], next: SourceCursor(position: 1)) }
    }

    /// The app is ended at each point between the owner's yes and the end of the Forget, and opened again. What was
    /// confirmed is never lost, nothing is shown before it is settled, and what began later stays.
    @Test(arguments: ["wait", "work", "remove"]) func aConfirmedForgetOutlivesTheApp(endedAt: String) async throws {
        let store = try fill()
        setenv("RUNIR_WINDOW_FOLDER", folder.path, 1)
        setenv("RUNIR_WINDOW_STEP", endedAt, 1)
        setenv("RUNIR_WINDOW_CONFIRMED", "\(confirmed)", 1)
        defer { for name in ["FOLDER", "STEP", "CONFIRMED"] { unsetenv("RUNIR_WINDOW_" + name) } }
        await #expect(processExitsWith: .signal(SIGKILL)) { @MainActor in
            let environment = ProcessInfo.processInfo.environment, confirmed = Int64(environment["RUNIR_WINDOW_CONFIRMED"]!)!
            let folder = URL(fileURLWithPath: environment["RUNIR_WINDOW_FOLDER"]!), step = environment["RUNIR_WINDOW_STEP"]!
            let window = try await offMain { try StoreWindow(directory: folder) }
            let turns = WindowTurn(window: window, adapters: [], now: { confirmed })
            await turns.settle()
            let ingest = IngestCoordinator(store: try await offMain { try ActivityStore(forReading: folder)! }, adapters: [], turns: turns)
            try await StoreWindow.$onStep.withValue({ if "\($0)" == step { kill(getpid(), SIGKILL); while true { pause() } } }) {
                _ = try await ingest.forget(.source("alpha"))
            }
        }
        try #require(mark != nil)
        // Written meanwhile, or not read yet when the app ended.
        let unread = Self.feed([try Self.record("two", at: confirmed - 1), try Self.record("newer", at: confirmed + 1_000)])
        let before = try everyRecord(in: store)
        let window = try StoreWindow(directory: folder), turns = WindowTurn(window: window, adapters: [unread])
        #expect(turns.answers.isHidden)
        await turns.settle()
        if endedAt == "wait" {
            #expect(try turns.stage == .asks(forgetAlpha(in: mark)) && turns.answers.isHidden)
            #expect(try everyRecord(in: store) == before, "nothing is removed without the answer")
            await turns.finish()
        }
        #expect(turns.stage == nil && !turns.answers.isHidden && mark == nil)
        let after = try everyRecord(in: store)
        // The Forget that ran in its own window took all there was, as it always has. The bound is for a late finish.
        let later = endedAt == "remove" ? 0 : 1
        #expect(before.values.filter { $0.contains("later") }.count == later)
        #expect(after.count == 2 + later && after.values.contains { $0.contains("newer") })
        #expect(after.filter { !$0.value.contains("newer") } == kept(of: before))
        #expect(turns.note?.contains(later == 1 ? "2 matching items recorded" : "1 matching item recorded") == true)
    }

    private func forgetAlpha(in mark: Data?) throws -> OwnerChange { try OwnerChange.read(#require(mark)).change }

    // MARK: A Forget of this window

    /// Keeps the turn waiting, as a writer in a long step does.
    private func holdGate() throws -> StoreLock {
        let path = try #require(realpath(folder.path, nil))
        defer { free(path) }
        let gate = try StoreLock(.writer, in: String(cString: path))
        try gate.acquire(blocking: false)
        return gate
    }

    /// The mark's own file stays, and nothing in it can be read or changed as a mark.
    private func garble(_ bytes: Data) throws {
        let file = try FileHandle(forWritingTo: markPath)
        try file.write(contentsOf: bytes)
        try file.close()
    }

    private final class Button: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?
        func set(_ action: @escaping @Sendable () -> Void) { lock.withLock { self.action = action } }
        func press() { lock.withLock { action }?() }
    }

    /// The owner's Cancel can come when the Forget has just begun, and then it is carried out all the same. With
    /// `isBusy` another read of the same store takes its time just then.
    @Test(arguments: [(false, false), (true, false), (true, true)])
    func afterAForgetThatWasCarriedOutNothingKeptFromBeforeIsShown(_ isCancelled: Bool, _ isBusy: Bool) async throws {
        let store = try fill(), before = try everyRecord(in: store), (turns, ingest) = try await started(store)
        await ingest.run()
        let screen = RecollectionModel(ingest: ingest)
        screen.words = "dandelion"
        await screen.run()
        try #require(found(screen) == 4)
        let gate = IngestGate(), cancel = Button()
        if isBusy {
            Thread.detachNewThread { store.reading { _ in gate.pause() } }
            await gate.wait()
        }
        let forget = StoreWindow.$onStep.withValue({ if isCancelled, $0 == .work { cancel.press() } }) {
            Task { try await ingest.forget(.source("alpha")) }
        }
        cancel.set { forget.cancel() }
        let removal = try await forget.value
        let outcome = screen.outcome, isHidden = ingest.isHidden
        if isBusy { gate.release.signal() }
        #expect(removal.removed == 3 && !isHidden && turns.stage == nil && mark == nil)
        #expect(outcome == .outdated, "what it kept from before may be gone")
        #expect(try everyRecord(in: store) == before.filter { $0.value.contains("dandelion other") })
    }

    @Test func aStopThatCannotBeSavedIsSaidAndNotOfferedToFinish() async throws {
        let store = try fill(), before = try everyRecord(in: store), (turns, ingest) = try await started(store)
        let gate = try holdGate(), forget = Task { try await ingest.forget(.source("alpha")) }
        try await wait { mark != nil }
        let bytes = try #require(mark)
        try garble(Data(repeating: 0, count: 8))
        forget.cancel()
        await #expect(throws: ForgetNotFinished.unfinished) { try await forget.value }
        #expect(turns.leftover == .notWithdrawn && ingest.isHidden && !turns.canDiscard)
        let warning = "A Forget was stopped and nothing was removed, but Rúnir could not save that. If Rúnir closes now, it asks you about this Forget again the next time it opens."
        #expect(turns.closeWarning == warning && turns.quitQuestion?.text == warning && turns.words?.text.hasPrefix(warning) == true)
        await turns.finish()
        #expect(turns.stage == .blocked(warning, canDiscard: false), "there is nothing to finish")
        try garble(bytes)
        gate.release()
        await turns.settle()
        #expect(turns.stage == nil && turns.closeWarning == nil && turns.quitQuestion == nil && mark == nil)
        #expect(try everyRecord(in: store) == before)
    }

    /// "Started" is on the disk though it failed, and cannot be taken back. Only this window knows.
    @Test func anUncertainStartIsSaidAtOnceAndBeforeClosing() async throws {
        let store = try fill(), before = try everyRecord(in: store), (turns, ingest) = try await started(store), path = markPath
        let forget = StoreWindow.$onStep.withValue({ step in
            guard step == .flushStart else { return }
            // The turn goes on writing to the old file. The one under the name says that it has begun.
            let old = try FileHandle(forWritingTo: path)
            try Data(contentsOf: path).write(to: path, options: .atomic)
            try old.write(contentsOf: Data(repeating: 0, count: 8))
            throw POSIXError(.EIO)
        }) { Task { try await ingest.forget(.source("alpha")) } }
        await #expect(throws: ForgetNotFinished.unfinished) { try await forget.value }
        #expect(try OwnerChange.read(#require(mark)).phase == .started, "the next window would not ask")
        let said = try #require(turns.closeWarning)
        #expect(said.contains("the result is uncertain") && said.contains("it may carry out this Forget the next time it opens, without asking again"))
        #expect(turns.words?.text.hasPrefix(said) == true && turns.quitQuestion?.text == said)
        #expect(try everyRecord(in: store) == before && ingest.isHidden)

        let gate = try holdGate(), finish = Task { await turns.finish() }
        try await wait { turns.stage == .finishing }
        #expect(turns.closeWarning == nil, "that it has begun is saved now, and nothing is uncertain")
        gate.release()
        await finish.value
        #expect(turns.stage == nil && turns.closeWarning == nil && mark == nil)
        #expect(try everyRecord(in: store) == kept(of: before))
    }

    @Test func aMarkThatWillNotGoIsTriedAgainAndAsksNothing() async throws {
        let store = try fill(), before = try everyRecord(in: store), path = markPath.path
        defer { chflags(path, 0) }
        // As the Finder does when the owner locks a file.
        let (turns, ingest) = try await started(store, adapters: [Self.feed([]) { chflags(path, UInt32(UF_IMMUTABLE)) }])
        let removal = try await ingest.forget(.source("alpha"))
        #expect(removal.removed == 3 && removal.confirmed)
        #expect(turns.leftover == .mark && turns.stage == nil && turns.closeWarning == nil && !ingest.isHidden)
        chflags(path, 0)
        await turns.tidy()
        #expect(turns.leftover == nil && mark == nil)
        #expect(try everyRecord(in: store) == before.filter { $0.value.contains("dandelion other") })
    }

    /// The correction and the Forget each have a turn of their own, in the order the owner asked for them.
    @Test func whatWasMovedToAnotherProjectStaysWhenTheOldOneIsForgotten() async throws {
        let store = try ActivityStore(directory: folder), day = Calendar.current.startOfDay(for: .now - 86_400)
        let old = Project(id: "old", name: "Old"), noon = day.milliseconds + 43_200_000
        try store.assignProject(old, toWorkingFolder: "/invented/garden")
        try store.assignProject(old, toWorkingFolder: "/invented/pond")
        try store.save(Project(id: "new", name: "New"))
        for (name, place) in [("moved", "garden"), ("stays", "pond")] {
            try store.ingest([ActivityRecord(source: "alpha", sourceReference: name, kind: .ownerTurn, startMs: noon,
                                             workingFolder: "/invented/" + place, text: name)])
        }
        try ProjectResolver.attribute(in: store)
        let (_, ingest) = try await started(store), range = day..<day.addingTimeInterval(86_400)
        let stretch = try #require(try await ingest.timeline.timeline(in: range).days.first?.stretches.first { $0.projectID == "old" })
        try await ingest.timeline.correct(stretch, folder: "/invented/garden", projectID: "new")
        #expect(mark == nil && !ingest.isHidden)
        let before = try everyRecord(in: store)
        let removal = try await ingest.forget(.project("old"))
        #expect(removal.removed == 1 && mark == nil)
        #expect(try everyRecord(in: store) == before.filter { $0.value.contains("moved") })
        #expect(try store.records().map(\.project?.projectID) == ["new"])
    }

    // MARK: The Capture screen and quitting

    @Test(arguments: ["cancel", "quit"]) func whileItWaitsItCanBeCancelledAndQuittingLeavesItToTheOwner(_ how: String) async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 4, appEvents: 2))
        let settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        let store = try fill(), (turns, ingest) = try await started(store, capture: settings), capture = CaptureModel(settings: settings)
        capture.coordinator = ingest
        await capture.prepare()
        await ingest.run()
        let before = try everyRecord(in: store), gate = try holdGate()
        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)
        capture.forget(request, sentence: "")
        #expect(ingest.isHidden && capture.isForgetting, "before anything else")
        // There is one mark, so a second one would be lost with the app.
        capture.forget(request, sentence: "")
        #expect(capture.notice?.kind == .problem && capture.notice?.text == "Nothing was removed. An earlier Forget has to be finished first. Nothing was changed.")
        try await wait { mark != nil }
        #expect(capture.canCancelForget)
        let question = try #require(turns.quitQuestion)
        #expect(question.text.contains("If it has not, nothing is removed, and Rúnir asks you then whether to finish it."))
        if how == "cancel" {
            capture.cancelForget()
            await capture.settle()
            #expect(capture.notice?.text == "The Forget was cancelled. Nothing was removed." && capture.forgetStatus == .idle)
            #expect(mark == nil && !ingest.isHidden && turns.quitQuestion == nil)
        } else {
            let answer = await QuitPolicy.finish(within: .milliseconds(200)) { await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true) }
            #expect(answer == .quit)
            #expect(try OwnerChange.read(#require(mark)).phase == .pending, "the next window asks, as the question said")
        }
        #expect(try everyRecord(in: store) == before && settings.matchCount(request) == 2)
        if how == "quit" { capture.cancelForget() }
        await capture.settle()
        gate.release()
    }

    /// The owner was asked "A Forget is not settled." and pressed "Quit anyway". What was said is no reason to stay, and the
    /// only other way out is the very write that failed.
    @Test func quitAnywayQuitsWhileAStopIsNotSaved() async throws {
        let store = try fill(), before = try everyRecord(in: store), (turns, ingest) = try await started(store)
        let capture = CaptureModel(settings: CaptureSettings(directory: root.appendingPathComponent("none"), unsavedStore: MemoryUnsavedStore()))
        capture.coordinator = ingest
        let gate = try holdGate(), forget = Task { try await ingest.forget(.source("alpha")) }
        try await wait { mark != nil }
        let bytes = try #require(mark)
        try garble(Data(repeating: 0, count: 8))
        forget.cancel()
        await #expect(throws: ForgetNotFinished.unfinished) { try await forget.value }
        try #require(turns.leftover == .notWithdrawn && turns.quitQuestion != nil)

        let answer = await QuitPolicy.finish { await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true) }
        #expect(answer == .quit)
        try garble(bytes)
        gate.release()
        #expect(try OwnerChange.read(#require(mark)).phase == .pending, "the next window asks, as was said")
        #expect(try everyRecord(in: store) == before)
    }

    /// The owner pressed "Finish the Forget" in an open window, and quits while that waits for its turn. It has begun as far
    /// as the next window is concerned, so nobody will be asked.
    @Test func quittingDuringAFinishSaysThatItGoesOnNextTime() async throws {
        let store = try fill(), before = try everyRecord(in: store), change = forgetAlpha
        try leave(change, .pending)
        let (turns, ingest) = try await started(store), gate = try holdGate()
        let capture = CaptureModel(settings: CaptureSettings(directory: root.appendingPathComponent("none"), unsavedStore: MemoryUnsavedStore()))
        capture.coordinator = ingest
        try #require(turns.stage == .asks(change))
        #expect(turns.quitQuestion == nil, "the next window asks the same again")
        let finish = Task { await turns.finish() }
        try await wait { turns.stage == .finishing }
        #expect(try OwnerChange.read(#require(mark)).phase == .started)
        #expect(turns.quitQuestion == .init(title: "Rúnir is still finishing a Forget.",
                                            text: "If you quit now, Rúnir goes on with it the next time it opens, without asking again. Nothing recorded is shown before it is done."))
        let answer = await QuitPolicy.finish { await QuitPolicy.stopForQuit(ingest: ingest, capture: capture, settle: true) }
        #expect(answer == .quit && mark != nil)
        #expect(try everyRecord(in: store) == before)
        gate.release()
        await finish.value
        #expect(try everyRecord(in: store) == kept(of: before))
    }

    @Test func aSecondWindowBringsTheFirstForwardOrSaysSo() async throws {
        let launch = TestRunLaunch.testRun(run), capture = Launch.captureModel(launch)
        guard case .window(let first) = await Launch.take(launch, capture: capture, raiseOther: { false }) else { Issue.record("no window"); return }
        guard case .elsewhere = await Launch.take(launch, capture: capture, raiseOther: { true }) else { Issue.record("not raised"); return }
        guard case .refused("Rúnir is already open") = await Launch.take(launch, capture: capture, raiseOther: { false }) else { Issue.record("not said"); return }
        withExtendedLifetime(first) {}
    }

    // MARK: A capture folder that is gone

    /// The Forget had begun in a folder that another one has replaced. Nothing goes on beside the block, and discarding
    /// it removes the mark and nothing else.
    @Test(arguments: ["retry", "discard"]) func aReplacedCaptureFolderBlocksTheForget(_ how: String) async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 4, appEvents: 2)), settings = CaptureSettings(directory: captured, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        for n in 2..<4 { try settings.setDecision(bundleID: "dev.example.other\(n)", name: "Other \(n)", .allow) }
        let store = try fill()
        await IngestCoordinator(store: store, adapters: [], capture: settings).run()
        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max), all = ForgetRequest(target: .everything, start: 0, end: .max)
        let change = OwnerChange(.forget(.init(.captured(.app("dev.example.target"), from: 0, through: .max), captureFolder: try settings.captureIdentity())),
                                 confirmedMs: Date.now.milliseconds)
        try leave(change, .started)
        try settings.markCleanup(at: store.captureCleanup.marker)
        let before = try everyRecord(in: store)
        try #require(before.count == 8)
        let original = removedAfterTest(root.appendingPathComponent("original"))
        try FileManager.default.moveItem(at: captured, to: original)
        try FileManager.default.moveItem(at: makeLargeStore(count: 6, appEvents: 3), to: captured)
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)

        let listed = LockedCounter(), unread = Self.feed([try Self.record("unread", at: confirmed - 1)]) { listed.increment() }
        let window = try StoreWindow(directory: folder), turns = WindowTurn(window: window, adapters: [unread], capture: settings)
        await turns.settle()
        let ingest = IngestCoordinator(store: store, adapters: [unread], capture: settings, turns: turns)
        await ingest.prepare()
        guard case .blocked(_, canDiscard: true) = turns.stage else { Issue.record("\(String(describing: turns.stage))"); return }
        #expect(turns.words?.text.contains("Put the original folder back, then try again.") == true)
        // The window reads nothing by itself, and the reader is kept from it by the mark.
        #expect(try ActivityStore(forReader: folder).mustStandAside)
        #expect(try listed.value == 0 && everyRecord(in: store) == before && ingest.isHidden && mark != nil)

        if how == "retry" {
            try FileManager.default.removeItem(at: captured)
            try FileManager.default.moveItem(at: original, to: captured)
            await turns.settle()
            #expect(turns.stage == nil && mark == nil && settings.matchCount(request) == 0 && settings.matchCount(all) == 2)
            let after = try everyRecord(in: store)
            #expect(after.count == 7 && after.allSatisfy { before[$0.key] == $0.value || $0.value.contains("unread") })
            #expect(after.values.allSatisfy { !$0.contains("dev.example.target") })
        } else {
            await turns.askToDiscard()
            let asked = try #require(turns.asked)
            #expect(turns.secondQuestion.text == "This can’t undo what was already removed. Items you asked to forget may show again. You can forget them again afterwards. If the original capture folder comes back, a removal that had already begun there may still finish.")
            await turns.discard(asked)
            #expect(turns.stage == nil && mark == nil && !ingest.isHidden)
            #expect(try everyRecord(in: store) == before)
            // The sessions go on, also in the next turn. What was captured is kept, and hidden.
            await IngestCoordinator(store: store, adapters: [unread], capture: settings).run()
            let after = try everyRecord(in: store)
            #expect(after.count == 9 && before.allSatisfy { after[$0.key] == $0.value })
            #expect(try !store.recordedSources().contains("capture") && store.captureCleanup.marked)
            #expect(ingest.cleanupProblem == IngestCoordinator.needsOriginalFolder)
            #expect(settings.matchCount(all) == 6)

            // The window goes on beside it and takes no turn for it, also when the original is back: it was opened on the other one.
            let taken = LockedCounter(), replacement = removedAfterTest(root.appendingPathComponent("replacement"))
            StoreWindow.$onStep.withValue({ if $0 == .work { taken.increment() } }) { ingest.start() }
            try await Task.sleep(for: .seconds(1.5))
            try FileManager.default.moveItem(at: captured, to: replacement)
            try FileManager.default.moveItem(at: original, to: captured)
            try await Task.sleep(for: .seconds(2.5))
            #expect(taken.value == 0)
            #expect(try everyRecord(in: store) == after)
            #expect(try ingest.cleanupProblem == IngestCoordinator.needsOriginalFolder && !store.recordedSources().contains("capture"))
            await ingest.stop()

            // Opened again, as that says. Nobody forgets anything now, so every copy is there again.
            let again = IngestCoordinator(store: store, adapters: [unread], capture: settings, turns: turns)
            await again.prepare()
            again.start()
            try await wait { !again.finishingCapture && again.progress == nil }
            #expect(try everyRecord(in: store) == after && !store.captureCleanup.marked)
            #expect(try store.records(matching: ActivityFilter(sources: ["capture"])).count == 4 && settings.matchCount(all) == 4)
            #expect(CaptureSettings(directory: replacement).matchCount(all) == 6)
            await again.stop()
        }
    }

    // MARK: Where it runs

    /// Looking, asking, discarding, changing and forgetting use every file and lock off the main thread. In a process of
    /// its own, where nothing else uses that thread.
    @Test func theMainThreadIsLeftAlone() async throws {
        _ = try fill()
        try leave(forgetAlpha, .pending)
        setenv("RUNIR_WINDOW_FOLDER", folder.path, 1)
        defer { unsetenv("RUNIR_WINDOW_FOLDER") }
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) { @MainActor in
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_WINDOW_FOLDER"]!)
            Launch.listenForFileUse { FileHandle.standardError.write(Data("on the main thread: \($0)\n".utf8)) }
            let window = try await offMain { try StoreWindow(directory: folder) }, turns = WindowTurn(window: window, adapters: [])
            await turns.settle()
            await turns.askToDiscard()
            await turns.discard(turns.asked!)
            let ingest = IngestCoordinator(store: try await offMain { try ActivityStore(forReading: folder)! }, adapters: [], turns: turns)
            try await turns.change { _ in }
            let removal = try await ingest.forget(.source("alpha"))
            guard removal.removed == 3, turns.stage == nil else { fatalError("\(removal)") }
        }
        if let said = result?.standardErrorContent, !said.isEmpty { Issue.record("\(String(decoding: said, as: UTF8.self))") }
    }

    // MARK: Every surface

    private func found(_ model: RecollectionModel) -> Int {
        if case .found(let results) = model.outcome { results.matches.count } else { 0 }
    }

    /// Everything the app can show is on the screen, and every one of the screens has asked again and waits, when the
    /// owner confirms a Forget.
    @Test func fromTheConfirmationNoSurfaceShowsAnythingAndLateAnswersAreDropped() async throws {
        let captured = try removedAfterTest(makeLargeStore(count: 4, appEvents: 2))
        let gates = (reading: IngestGate(), searching: IngestGate(), capture: IngestGate()), isArmed = LockedCounter()
        let settings = CaptureSettings(directory: captured, viewStore: {
            if isArmed.value == 1 {
                isArmed.increment()
                gates.capture.pause()
            }
            return try CaptureSettings.readStoreView($0)
        }, unsavedStore: MemoryUnsavedStore())
        try settings.setDecision(bundleID: "dev.example.target", name: "Target App", .allow)
        for n in 2..<4 { try settings.setDecision(bundleID: "dev.example.other\(n)", name: "Other \(n)", .allow) }
        let store = try fill(), window = try StoreWindow(directory: folder)
        let turns = WindowTurn(window: window, adapters: [], capture: settings)
        let ingest = IngestCoordinator(store: store, adapters: [], capture: settings, turns: turns)
        await turns.settle()
        await ingest.run()

        let screen = RecollectionModel(ingest: ingest), panel = RecollectionModel(ingest: ingest)
        for model in [screen, panel] {
            model.words = "dandelion"
            await model.run()
            try #require(found(model) == 4)
        }
        await screen.open(try #require(store.search("dandelion").first?.id))
        try #require(screen.moment != nil)
        let capture = CaptureModel(settings: settings)
        capture.coordinator = ingest
        await capture.prepare()
        await capture.reload()
        try #require(capture.snapshot.seenApps.count == 3 && capture.forgetApps.count == 3)
        let connections = ConnectionsModel(source: ConnectionsSource(directory: captured), answers: ingest.answers)
        let before = try everyRecord(in: store)

        // Nobody gets an answer before it is let go.
        Thread.detachNewThread { store.reading { _ in gates.reading.pause() } }
        Thread.detachNewThread { store.searching { _ in gates.searching.pause() } }
        await gates.reading.wait()
        await gates.searching.wait()
        isArmed.increment()
        let day = Calendar.current.startOfDay(for: .now)
        var shown = 0
        screen.words = "dandelion later"
        let late: [Task<Void, Never>] = [
            Task { await screen.run() },
            Task { await panel.open("invented") },
            Task { try? await ingest.timeline.show(day..<day.addingTimeInterval(86_400)) { _, _ in shown += 1 } },
            Task { await capture.reload() }
        ]
        await gates.capture.wait()
        try await wait { ingest.answers.open == 4 }

        let request = ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)
        let confirmedMs = try #require(try ingest.confirm(request))
        func expectNothing() {
            #expect(ingest.isHidden)
            for model in [screen, panel] {
                #expect(model.outcome == .removing && model.moment == nil && model.momentText == nil)
                #expect(model.sources.isEmpty && model.projects.isEmpty)
            }
            #expect(capture.snapshot.seenApps.isEmpty && capture.snapshot.lastCaptured.isEmpty && capture.forgetApps.isEmpty)
            #expect(shown == 0 && connections.readCount == 0)
        }
        expectNothing()
        for gate in [gates.reading, gates.searching, gates.capture] { gate.release.signal() }
        for task in late { await task.value }
        expectNothing()
        // Nothing is asked either.
        await connections.reload()
        #expect(await capture.matchCount(request) == nil)
        if case .loading = connections.history {} else { Issue.record("the access history was read") }

        let result = try await ingest.forget(request, confirmedMs: confirmedMs)
        #expect(result.removed == 2 && result.problem == nil && !ingest.isHidden && mark == nil)
        #expect(screen.outcome == .outdated && screen.moment == nil, "what it holds may be gone")
        // Its own items and nothing else.
        let after = try everyRecord(in: store)
        #expect(after.count == before.count - 2 && after.allSatisfy { before[$0.key] == $0.value })
        #expect(after.values.allSatisfy { !$0.contains("dev.example.target") })
        screen.words = "dandelion"
        await screen.run()
        #expect(found(screen) == 4)
    }
}
