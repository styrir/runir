import Foundation
import MinniCore
import Observation
import RunirCaptureSource
import RunirSources

/// What the screens go by, and the work of a turn. In the window it reads no source and its store is open for reading only:
/// the reader does that, see `reads`. A Forget is carried out by a second one of these on the turn's own store.
///
/// Only presentation and sequencing live on the main actor. Hold the turn
/// across all awaits, including the final reconciliation after Forget.
@MainActor @Observable final class IngestCoordinator {
    let store: ActivityStore
    let timeline: StoreTimeline
    /// Every change the owner asks for goes through it. Nil in the turn itself, and in tests of what happens there.
    let turns: WindowTurn?
    /// What every screen asks the store through.
    let answers: LateAnswers
    /// How the reader stands. Nil in the turn itself, where there is none.
    var reads: WindowReads? { didSet { reads?.turns = turns } }
    private var adapters: [any SourceAdapter]
    private let t3Home: URL?
    private var capture: CaptureSettings?
    private let cleanupSettings: CaptureSettings?
    private var identity: Data?
    private var marker: URL { store.captureCleanup.marker }
    private let readLimits: [SourceID: SessionReadLimit]
    var captureEnabled: Bool { capture != nil }
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var reading: Set<SourceID> = []
    private var resolutionDue: Bool?
    private var captureDue = false
    /// The last read of what was captured did not come to its end, or left something out that another one may get.
    private var isReadCutShort = false
    /// The items of the running Forget are gone from the capture store.
    private var cleanupFinished = false
    /// Nothing was due when the running pass began. A marker that is there at its end is the window's, for a Forget which it
    /// saw meanwhile.
    private var beganUnmarked = false
    private var removedBeforeClearing: Int?
    private var erasure = Erasure.complete
    // A second coordinator can reconcile the database, but cannot invalidate this
    // window's cached answers. Keep them hidden until our own pass publishes.
    private(set) var reconciledCapture: Data?
    /// How the files beside the two stores say a Forget of captured activity stands.
    private struct Notice: Sendable, Equatable {
        enum Revision: Sendable, Equatable { case unreadable, known(Data?) }
        /// This app has marked a clean-up as due.
        var marked: Bool
        var revision: Revision
        /// The clean-up that is due belongs to a capture folder that is not the one in use, or cannot be told to.
        /// Its stored copies stay hidden, and nothing is read from or taken for deleted by whatever is there now.
        var isHeld = false
        /// The capture folder is gone or is another one than when this began, and no clean-up is due. Nothing is read there.
        /// The stored copies are not hidden for it: as far as is known, nothing of them was forgotten.
        var isElsewhere = false
        /// The capture agent's own notice says a Forget is under way.
        var isFinishing = false
        /// What a Forget removed from the capture store is gone from every screen, but not yet cleared from the disk.
        var isClearing = false
    }
    /// As last looked at. Screens ask on every redraw, so they get this and never look at the files themselves.
    /// Until the first look nothing captured is shown.
    private var notice = Notice(marked: true, revision: .unreadable)
    private var looks = 0
    private var latestLook = 0
    private var hasLooked = false
    private var captureChanged: Bool {
        notice.marked || capture != nil && notice.revision != .known(reconciledCapture)
    }

    /// Looks at the files again. The window does this every second, and whoever is about to show what was read from the store
    /// does it too. So does a pass or a Forget, which can take minutes, all the while.
    func checkForget() async {
        looks += 1
        let look = looks
        let cleanup = store.captureCleanup, directory = capture?.directory
        // A Forget of this window's own puts the marker down itself, before it removes anything.
        let isWindow = turns != nil, notes = turns.map { $0.stage == nil && $0.forget == nil } ?? false
        let found = await offMain { [cleanupSettings, identity] in
            let isElsewhere = identity != nil && (try? cleanupSettings?.captureIdentity()) != identity
            if isWindow, let identity, !isElsewhere, let directory { cleanup.look(in: directory, of: identity) }
            // If it cannot be written, the next look tries again.
            if notes { try? cleanup.writeMarker() }
            var found = Notice(marked: cleanup.marked, revision: .known(nil))
            if found.marked, let cleanupSettings {
                do { found.isHeld = try isElsewhere || cleanupSettings.detachedCleanup(cleanup.due()) != nil } catch { found.isHeld = true }
            } else { found.isElsewhere = isElsewhere }
            if let directory {
                do { found.revision = .known(try cleanup.revision(in: directory)) } catch { found.revision = .unreadable }
                found.isFinishing = EventStore.finishingForget(in: directory)
                found.isClearing = EventStore.clearingForget(in: directory)
            }
            return found
        }
        // A slow look does not take back what a later one saw.
        guard look > latestLook else { return }
        latestLook = look
        hasLooked = true
        if notice != found { notice = found }
        guard turns != nil else { return }
        if found.isHeld { cleanupProblem = Self.needsOriginalFolder }
        else if found.isElsewhere { cleanupProblem = Self.otherFolder }
        else if [Self.needsOriginalFolder, Self.otherFolder].contains(cleanupProblem) { cleanupProblem = nil }
    }

    var finishingCapture: Bool { captureDue || captureChanged }
    var pendingErasure: Bool { erasure != .complete || timeline.state?.isErasing == true || finishingCapture || notice.isClearing }
    /// What the top bar and status line say. Until the first look nothing is known to be waiting, so the note stays out
    /// unless the store itself, a running Forget or a clean-up already due says so.
    var showsErasureNote: Bool {
        erasure != .complete || timeline.state?.isErasing == true || captureDue || notice.isClearing || (hasLooked && captureChanged)
    }
    /// From when a Forget starts to delete until the store is done with it.
    /// Screens show nothing recorded meanwhile: the records go at once, but the
    /// call returns only after their text is cleared from the file.
    private(set) var isRemoving = false
    /// Nothing recorded is shown: from the moment a Forget is confirmed until it is over.
    var isHidden: Bool { isRemoving || answers.isHidden }
    private(set) var progress: String?
    private(set) var counts: [String] = []
    private var failures: [SourceID: String] = [:]
    private(set) var cleanupProblem: String?
    private var storeProblem: String?
    /// Without what the reader has. That stands beside it.
    var updateProblem: String? {
        let messages = [cleanupProblem, storeProblem].compactMap { $0 } + failures.values.sorted()
        return messages.isEmpty ? nil : messages.joined(separator: " · ")
    }
    var problem: String? {
        let messages = [updateProblem, readerProblem].compactMap(\.self)
        return messages.isEmpty ? nil : messages.joined(separator: " · ")
    }

    var readerWords: ReaderWords? { reads?.words(hidesTimes: isHidden) }
    private var readerProblem: String? { if case .notUpdating = reads?.health { readerWords?.state } else { nil } }
    /// What is being done, so that more may still come.
    var readingNote: String? { if case .reading = reads?.health { progress ?? readerWords?.state } else { progress } }

    func status(agent: String) -> String {
        // Waiting ends by itself; about a failure the owner may have to do something, such as make room on the disk.
        var failure: String?
        if case .failed = erasure { failure = erasure.explanation }
        return [agent, readerWords?.all, showsErasureNote ? "Clearing removed items from Rúnir’s store" : nil, failure, progress, updateProblem]
            .compactMap { $0 }.joined(separator: " · ")
    }

    init(store: ActivityStore, adapters: [any SourceAdapter] = [
        ClaudeCodeAdapter(), CodexSessionAdapter(), PiSessionAdapter(), GrokBuildAdapter()
    ], capture: CaptureSettings? = nil, stallLimit: Duration = .seconds(30), readLimits: [SourceID: SessionReadLimit] = [:],
         captureRetry: Duration = .seconds(60), turns: WindowTurn? = nil, t3Home: URL? = nil) {
        self.t3Home = t3Home
        self.store = store
        self.captureRetry = captureRetry
        self.turns = turns
        answers = turns?.answers ?? LateAnswers()
        // A window follows what the store says, because its reader clears it.
        erasure = store.isReadOnly ? .complete : store.erasureAtOpen
        cleanupSettings = capture
        timeline = StoreTimeline(store: store, answers: answers)
        let sessions = adapters.filter { $0.source != "capture" }
        // Real-data hold. The app passes no capture settings, even with a
        // directory override. Only tests explicitly inject a synthetic folder.
        self.capture = capture
        self.adapters = sessions
        self.readLimits = Dictionary((["capture"] + sessions.map(\.source)).map { ($0, readLimits[$0] ?? SessionReadLimit(stallLimit)) },
                                     uniquingKeysWith: { first, _ in first })
        timeline.turns = turns
        turns?.ingest = self
    }

    private var preparing: Task<Void, Never>?

    /// Reads what there is to know about the capture folder and an interrupted Forget, off the main thread. Done
    /// before anything else, once, however many ask.
    func prepare() async {
        if preparing == nil { preparing = Task { await readFiles() } }
        await preparing?.value
    }

    private struct Tracked: Sendable {
        var identity: Data?
        var reconciled: Data?
        var isTracking = false
    }

    private func readFiles() async {
        if let capture {
            let found = await offMain { [store] in
                var found = Tracked(identity: try? capture.captureIdentity())
                if found.identity != nil, (try? store.captureCleanup.startTracking()) != nil {
                    found.isTracking = true
                    found.reconciled = (try? store.captureCleanup.acknowledged(in: capture.directory)) ?? nil
                }
                return found
            }
            identity = found.identity
            if identity == nil {
                self.capture = nil
            } else {
                adapters = [CaptureSourceAdapter(directory: capture.directory)] + adapters
                reconciledCapture = found.reconciled
                if !found.isTracking {
                    captureDue = true
                    cleanupProblem = "Couldn’t track capture cleanup"
                }
            }
        }
        await checkForget()
        if notice.marked { captureDue = true }
    }

    // MARK: In the window

    /// Goes on from `start` to `stop`.
    private var watching: Task<Void, Never>?
    private var readingCapture: Task<Void, Never>?
    /// The work in that turn, which does not hear of a cancellation by itself.
    private var capturePass: Task<Void, Never>?
    private let captureRetry: Duration
    /// No turn for the capture folder has read all there is yet, or the last one could not.
    private var isCaptureUnread = true
    /// What the last one was to settle.
    private var tried: Notice?
    private var lastTry: ContinuousClock.Instant?

    /// Follows the reader, how a Forget of captured activity stands, and what a turn left behind. Reads no source but the
    /// capture folder of a test run.
    func start() {
        reads?.start()
        guard watching == nil else { return }
        readCaptureIfDue()
        watching = Task {
            while !Task.isCancelled {
                if captureEnabled { await checkForget() }
                readCaptureIfDue()
                // As long as a mark is there the reader stands aside.
                await turns?.tidyWhileIdle()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Brings the copies of what was captured up to date, in a turn. Only a test run has a capture folder, and the reader
    /// knows nothing of it. Done when the window opens, and when a Forget there has left something to do. If that fails it
    /// is tried again when the files say something else, or after a while: each turn stops the reader, and afterwards
    /// every screen asks again.
    private func readCaptureIfDue() {
        guard readingCapture == nil, captureEnabled, !notice.isHeld, !notice.isElsewhere, let turns, turns.isFree,
              isCaptureUnread || finishingCapture || notice.isClearing,
              notice != tried || lastTry.map({ $0.duration(to: .now) >= captureRetry }) == true else { return }
        tried = notice
        progress = "Reading captured activity…"
        readingCapture = Task {
            defer { readingCapture = nil }
            do { try await turns.change { await self.readCapture(into: $0) } }
            catch StoreWindowError.inTurn {
                // A change of the owner's came first. As soon as that is over it is tried again.
                tried = nil
                if turns.forget == nil { progress = nil }
                return
            } catch { failures["capture"] = "Capture · " + Self.reason(error) }
            // It may have removed some of what the screens keep.
            await catchUp()
            (progress, lastTry) = (nil, .now)
        }
    }

    /// With a coordinator of its own, as for a Forget. What that could not do is said here.
    private func readCapture(into store: ActivityStore) async {
        let inner = IngestCoordinator(store: store, adapters: [], capture: capture, readLimits: readLimits)
        await inner.prepare()
        // It would take another folder for the one that the copies come from.
        guard inner.identity == identity, watching != nil else {
            // Nothing was tried. Once the folder is back there is no need to wait.
            tried = nil
            return
        }
        let pass = Task { await inner.run() }
        capturePass = pass
        await pass.value
        capturePass = nil
        // Items that cannot be understood stay so, and are no reason to read again.
        isCaptureUnread = inner.isReadCutShort || inner.captureDue || inner.storeProblem != nil
        (cleanupProblem, storeProblem, failures) = (inner.cleanupProblem, inner.storeProblem, inner.failures)
    }

    /// For quitting: ends a read of the capture folder after the items in hand, then the window's own reader, if there is one,
    /// and comes back when that has closed the store.
    func stop() async {
        watching?.cancel()
        watching = nil
        readingCapture?.cancel()
        capturePass?.cancel()
        await readingCapture?.value
        await reads?.stop()
    }

    /// Before anything is shown again: what is kept from before may hold what is gone now. The turn may have reconciled
    /// the captured activity. If not, it stays hidden.
    func catchUp() async {
        await checkForget()
        captureDue = notice.marked
        if let capture { reconciledCapture = await offMain { [store] in (try? store.captureCleanup.acknowledged(in: capture.directory)) ?? nil } }
        await timeline.dropKept()
    }

    /// Goes on from `enter` to `leave`.
    private var looking: Task<Void, Never>?

    private func take() async {
        if busy { await withCheckedContinuation { waiting.append($0) } }
        busy = true
    }

    private func give() { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }

    private func enter() async {
        await take()
        await prepare()
        if captureEnabled {
            looking = Task {
                while (try? await Task.sleep(for: .seconds(1))) != nil { await checkForget() }
            }
        }
        storeProblem = nil
        await timeline.publish()
    }

    private func leave() {
        progress = nil
        looking?.cancel()
        give()
    }

    /// A whole pass over the sources, on a store that can be written: in a turn, and in tests of what happens there. The
    /// window itself has none.
    func run() async {
        await enter()
        defer { leave() }
        guard !Task.isCancelled else { return }
        await checkForget()
        if notice.isHeld {
            captureDue = true
            cleanupProblem = Self.needsOriginalFolder
            await ingest()
            return
        }
        beganUnmarked = !notice.marked && !notice.isFinishing
        defer { beganUnmarked = false }
        if let capture, !reading.contains("capture"),
           notice.marked || notice.isFinishing {
            captureDue = true
            progress = CaptureReadError.finishingForget.description
            do {
                let before = reconciledCapture
                try await showingRest { [marker, identity] whenRemoved in
                    guard try capture.captureIdentity() == identity else { throw CaptureSettingsError.linkedFile }
                    try capture.markCleanup(at: marker)
                    try capture.finishCleanup(at: marker, whenRemoved: whenRemoved)
                }
                cleanupFinished = true
                let (current, didNotStart) = try await offMain { [store] in
                    (try store.captureCleanup.revision(in: capture.directory), EventStore.forgetDidNotStart(in: capture.directory))
                }
                cleanupProblem = current == before || didNotStart
                    ? "The interrupted Forget didn’t start. Check the activity and run Forget again."
                    : nil
            } catch {
                await checkForget()
                cleanupProblem = await offMain({ EventStore.unreadableForget(in: capture.directory) })
                    ? "Rúnir couldn’t read the interrupted Forget. It kept the request for recovery. Capture can continue, but captured activity stays hidden."
                    : finishingCapture ? "Rúnir couldn’t finish a Forget. Captured activity stays hidden. Rúnir will try again on the next update."
                    : nil
            }
        } else if let capture, !reading.contains("capture"), notice.isClearing {
            progress = Self.clearing
            do { try await offMain { [identity] in try capture.finishClearing(in: identity) } }
            catch where CaptureErrorText.isTextNotCleared(error) {} // Still pending, and shown as that.
            catch { cleanupProblem = CaptureErrorText.message(for: error, action: "clear", fallback: CaptureErrorText.forgetNotFinished) }
        }
        await ingest()
    }

    static let needsOriginalFolder = "Rúnir can’t confirm the original capture folder, which an unfinished removal needs. Captured activity stays hidden, and nothing more is removed or read there. Put the original folder back, then open Rúnir again."
    static let otherFolder = "The capture folder is not the one that was there when Rúnir opened, so nothing is read there. Put the original folder back."
    private static let clearing = "Clearing removed activity from the disk…"

    /// Runs a Forget of captured activity. As soon as the items are gone from the capture store, this drops the
    /// companion's copies and shows the rest again: clearing the text from the disk can take minutes more.
    @discardableResult
    private func showingRest<T: Sendable>(_ work: @escaping @Sendable (@escaping @Sendable (Int) -> Void) throws -> T) async throws -> (value: T, removed: Int?) {
        let (removals, sender) = AsyncStream.makeStream(of: Int.self)
        let worker = Task {
            defer { sender.finish() }
            return try await offMain { try work { sender.yield($0); sender.finish() } }
        }
        var removed: Int?
        for await count in removals { removed = count }
        if removed != nil {
            removedBeforeClearing = removed
            cleanupFinished = true
            await ingest(only: "capture")
            progress = Self.clearing
        }
        return (try await worker.value, removed)
    }

    /// The first thing on the owner's yes: everything is hidden before this returns. Gives what `forget` needs, or nil if
    /// there is no window. If it throws, nothing has happened and nothing will.
    func confirm(_ request: ForgetRequest) throws -> Int64? {
        guard let turns else { return nil }
        guard capture != nil, identity != nil else { throw CaptureSettingsError.viewOnly }
        guard !notice.isHeld else { throw ForgetNotFinished.otherCaptureFolder }
        try request.check()
        return try turns.confirm()
    }

    /// The capture adapter reconciles the deleted event IDs first. It keeps
    /// session turns, imported history and minute samples out of this choice.
    func forget(_ request: ForgetRequest, confirmedMs: Int64? = nil) async throws -> CaptureSettings.ForgetResult {
        guard let capture else { throw CaptureSettingsError.viewOnly }
        if let turns, let identity, let confirmedMs = try confirmedMs ?? confirm(request) {
            let items: OwnerChange.Forget.Captured = switch request.target {
            case .everything: .everything
            case .app(let name): .app(name)
            case .site(let name): .site(name)
            }
            return try await inTurn(of: turns, .init(.captured(items, from: request.start, through: request.end), captureFolder: identity),
                                    confirmedMs) { try await $0.forget(request) }
        }
        await enter()
        defer { leave() }
        await ingest()
        try Task.checkCancellation()
        let removed = try await removeCapture(request, using: capture)
        await ingest()
        try Task.checkCancellation()
        return .init(removed: removed, pendingErasure: pendingErasure, problem: failures["capture"] ?? storeProblem)
    }

    struct Removal {
        let removed: Int
        let erasure: Erasure
        let problem: String?
        var confirmed: Bool { problem == nil }
        var erased: Bool { confirmed && erasure == .complete }
    }

    /// Runs the Forget on the turn's store, with a coordinator of its own. This one stands aside meanwhile.
    private func inTurn<T: Sendable>(of turns: WindowTurn, _ forget: OwnerChange.Forget, _ confirmedMs: Int64,
                                     _ work: @escaping @MainActor @Sendable (IngestCoordinator) async throws -> T) async throws -> T {
        progress = "Removing activity…"
        defer { progress = nil }
        return try await turns.forget(forget, confirmedMs: confirmedMs) { [adapters, capture, readLimits, t3Home] store in
            let inner = await IngestCoordinator(store: store, adapters: adapters, capture: capture, readLimits: readLimits, t3Home: t3Home)
            try await inner.expect(forget.captureFolder)
            return try await work(inner)
        }
    }

    /// A Forget that names no capture folder was not about any. One that does is about that folder alone.
    private func expect(_ folder: Data?) async throws {
        await prepare()
        if let folder { guard capture != nil, identity == folder else { throw ForgetNotFinished.otherCaptureFolder } }
    }

    /// In the turn itself `confirmedMs` is the owner's confirmation, which the window got when everything was hidden.
    func forget(_ scope: ForgetScope, confirmedMs: Int64? = nil) async throws -> Removal {
        if let turns {
            let reachesCapture = switch scope {
            case .source("capture"), .timeMs: true
            default: false
            }
            let confirmedMs = try turns.confirm()
            return try await inTurn(of: turns, .init(.activity(scope), captureFolder: reachesCapture ? identity : nil),
                                    confirmedMs) { try await $0.forget(scope, confirmedMs: confirmedMs) }
        }
        await enter()
        defer { leave() }
        return try await remove(scope, from: capture, confirmedMs: confirmedMs ?? Date.now.milliseconds)
    }

    /// A complete pass, the removal, and another pass. With `late` the same for a Forget that was cut off: it takes
    /// nothing that begins at or after the owner's confirmation, and throws where `forget` reports that
    /// captured activity is left, because then there is still something to finish. Both throw if something from before
    /// the confirmation is still there at the end: it is not finished then, and its mark has to stay.
    private func remove(_ scope: ForgetScope, from capture: CaptureSettings?, confirmedMs: Int64, late: LateForget? = nil) async throws -> Removal {
        await ingest()
        try Task.checkCancellation()
        isRemoving = true
        defer { isRemoving = false }
        var removed = 0
        var incomplete: String?
        let asked = Date.now.milliseconds
        // A final read can itself deliver a late item that matches, also from a source that could not be read before.
        // Bound retries if a producer keeps backdating new items.
        for attempt in 1...3 {
            try late?.checkClock()
            // T3 links can first appear during the opening ingest. Bound even the first removal by the confirmation.
            // Other scopes keep their original first removal. Retries and resumed turns are bounded in both stores.
            let isBounded = scope == .source(.t3Code) || late != nil || attempt > 1
            let cutoff = isBounded ? max(confirmedMs, .min + 1) - 1 : asked
            if let capture {
                do {
                    switch scope {
                    case .source("capture"):
                        _ = try await removeCapture(.init(target: .everything, start: .min, end: cutoff), using: capture)
                    case .timeMs(let range) where !range.isEmpty && (!isBounded || range.lowerBound <= cutoff):
                        _ = try await removeCapture(.init(target: .everything, start: range.lowerBound,
                                                         end: min(cutoff, range.upperBound - 1)), using: capture)
                    default: break
                    }
                } catch {
                    if late != nil { throw error }
                    incomplete = CaptureErrorText.message(for: error, action: "forget", fallback: CaptureErrorText.forgetNotFinished)
                }
            }
            // The capture side can take minutes.
            try late?.checkClock()
            let result = try await offMain { [store] in
                if isBounded { try store.forget(scope, before: confirmedMs) } else { try store.forget(scope) }
            }
            erasure = result.erasure
            removed += result.removed
            if result.removed > 0 { await timeline.publish() }
            await ingest()
            try Task.checkCancellation()
            if try await offMain({ [store] in try store.count(scope, around: confirmedMs).before }) == 0 { break }
            if attempt == 3 { throw ForgetNotFinished.moreArrived }
        }
        let relevant: String?
        switch scope {
        // Any of the harnesses may have left out something that names it.
        case .source(.t3Code):
            let left = SourceID.t3Sources.compactMap { failures[$0] }
            relevant = left.isEmpty ? nil : left.joined(separator: " · ")
        case .source(let source): relevant = failures[source]
        default: relevant = problem
        }
        return Removal(removed: removed, erasure: captureDue && erasure == .complete ? .waiting : erasure,
                       problem: incomplete ?? relevant ?? storeProblem)
    }

    /// Finishes a Forget that a quit, a crash or a kill cut off, before anything recorded is shown. Nil if there is none.
    ///
    /// THE RULE IT STANDS ON: a Forget that `StoreWindow.settle()` returns as one to finish was confirmed by the owner,
    /// was never withdrawn, and had begun; or it was still waiting, and the owner has since been asked and said to
    /// finish it (`StoreWindow.resume`). The mark says which, and `settle()` returns one that still waits for that
    /// answer as `pending`, which removes nothing here. Only `WindowTurn` calls this.
    ///
    /// It takes what matches and begins before the confirmation, stored or not yet read, and nothing else, however
    /// often it is repeated. If it throws, the mark stays and recorded activity has to stay hidden. It opens no
    /// store of its own: everything happens on the one the turn hands over, which is closed when this returns.
    static func finishInterruptedForget(
        in window: StoreWindow, adapters: [any SourceAdapter], capture: CaptureSettings? = nil,
        readLimits: [SourceID: SessionReadLimit] = [:], t3Home: URL? = nil, now: @escaping @Sendable () -> Int64 = { Date.now.milliseconds }
    ) async throws -> FinishedForget? {
        let change: OwnerChange
        switch try await offMain({ try window.settle() }) {
        case .nothing: return nil
        case .unfinishable: throw ForgetNotFinished.unknownMark
        case .pending: throw ForgetNotFinished.waitsForAnswer
        case .forget(let found): change = found
        }
        guard let forget = change.forget else { throw ForgetNotFinished.unknownMark }
        let late = LateForget(confirmedMs: change.confirmedMs, now: now)
        // Before the turn, so that a clock that is behind has not even a pass read anything.
        try late.checkClock()
        return try await window.turn(finishing: change) { store in
            try await IngestCoordinator(store: store, adapters: adapters, capture: capture, readLimits: readLimits, t3Home: t3Home).finish(forget, late)
        }
    }

    private func finish(_ forget: OwnerChange.Forget, _ late: LateForget) async throws -> FinishedForget {
        await enter()
        defer { leave() }
        try await expect(forget.captureFolder)
        let removal: Removal, kept: Int?
        switch forget.scope {
        case .activity(let scope):
            removal = try await remove(scope, from: forget.captureFolder == nil ? nil : capture, confirmedMs: late.confirmedMs, late: late)
            kept = try await offMain { [store] in try store.count(scope, around: late.confirmedMs).since }
        case .captured(let items, let from, let through):
            guard let capture, forget.captureFolder != nil else { throw ForgetNotFinished.otherCaptureFolder }
            let target: ForgetTarget = switch items {
            case .everything: .everything
            case .app(let name): .app(name)
            case .site(let name): .site(name)
            }
            await ingest()
            try late.checkClock()
            let end = min(through, late.lastMs)
            let removed = from <= end ? try await removeCapture(.init(target: target, start: from, end: end), using: capture) : 0
            await ingest()
            removal = Removal(removed: removed ?? 0, erasure: (captureDue || notice.isClearing) && erasure == .complete ? .waiting : erasure,
                              problem: failures["capture"] ?? storeProblem)
            let since = max(from, late.confirmedMs)
            kept = since <= through ? await offMain { capture.matchCount(.init(target: target, start: since, end: through)) } : 0
        }
        return FinishedForget(removal: removal, confirmedMs: late.confirmedMs, kept: kept)
    }

    /// The capture agent's rules as they are now, if this build reads its data at all.
    func captureKnowledge() async -> CaptureKnowledge {
        guard let capture else { return .notRead }
        return await offMain { capture.load(includeStore: false).config }.map(CaptureKnowledge.rules) ?? .unreadable
    }

    private func removeCapture(_ request: ForgetRequest, using settings: CaptureSettings) async throws -> Int? {
        guard !reading.contains("capture") else { throw CaptureReadError.openForWriting }
        progress = "Removing captured activity…"
        guard request.start <= request.end else { throw CaptureSettingsError.invalidRange }
        let request = ForgetRequest(target: request.target, start: request.start, end: min(request.end, Date.now.milliseconds))
        guard request.start <= request.end else { return 0 }
        try await offMain { [marker, identity] in
            guard try settings.captureIdentity() == identity else { throw CaptureSettingsError.linkedFile }
            try settings.markCleanup(at: marker)
        }
        captureDue = true
        cleanupFinished = false
        removedBeforeClearing = nil
        do {
            let removed = try await showingRest { whenRemoved in try settings.forget(request, whenRemoved: whenRemoved).removed }.value
            // Unless that was confirmed already, when the items had gone. Looking for the marker again would find none.
            cleanupFinished = captureDue
            cleanupProblem = nil
            return removed
        } catch where CaptureErrorText.isTextNotCleared(error) {
            return removedBeforeClearing
        }
    }

    private var published: ContinuousClock.Instant?

    private func landed(_ done: Int, of total: Int, through newest: Date?) async {
        guard !Task.isCancelled else { return }
        if let published, .now - published < .milliseconds(500), newest != nil { return }
        await timeline.publish()
        published = .now
        progress = "Reading sessions · \(done) of \(total)"
    }

    /// `only` reads one source, to bring its copies up to date, and leaves what follows a whole pass to the next one.
    private func ingest(only: SourceID? = nil) async {
        let sessions = adapters.compactMap { $0 as? any SessionAdapter }
        var sessionReports: Result<[SourceID: IngestReport], Error>?
        published = nil
        var lastErasure: Erasure?
        var totals: [String] = []
        for adapter in adapters where only == nil || adapter.source == only {
            guard !Task.isCancelled else { break }
            let source = adapter.source
            if source == "capture" {
                await checkForget()
                if notice.isHeld { continue }
            }
            let name = source.title
            progress = "Reading \(name)…"
            var failure: String?
            do {
                let revision = source == "capture" ? try await captureRevision() : nil
                let report: IngestReport
                if adapter is any SessionAdapter {
                    if sessionReports == nil {
                        progress = "Reading sessions…"
                        do {
                            let reports = try await store.ingestSessions(sessions, limits: readLimits, t3Home: t3Home) { done, total, newest in
                                await self.landed(done, of: total, through: newest)
                            }
                            sessionReports = .success(reports)
                        } catch { sessionReports = .failure(error) }
                        await timeline.publish()
                    }
                    report = try sessionReports!.get()[source]!
                } else {
                    report = try await read(adapter, name: name)
                }
                lastErasure = report.erasure
                totals.append("\(name) · \(report.unsupported) unsupported, \(report.skipped) skipped, \(report.failed) failed")
                if report.deletionCheckFailed || !report.failedInputs.isEmpty {
                    failure = report.refusals.first ?? (report.deletionCheckFailed
                        ? "Couldn’t check deletions" : "Couldn’t read \(report.failedInputs.count) inputs")
                } else if report.failed > 0 {
                    failure = "\(report.failed) malformed items"
                }
                if report.inserted + report.updated + report.removed > 0 { resolutionDue = true }
                if source == "capture" { isReadCutShort = report.deletionCheckFailed || !report.failedInputs.isEmpty }
                if source == "capture", !report.deletionCheckFailed, let capture {
                    // Invalidate cached moments and days before making the reconciled store visible.
                    await checkForget()
                    if finishingCapture { await timeline.dropKept() }
                    try await offMain { [store] in try store.captureCleanup.reconciled(revision, in: capture.directory) }
                    reconciledCapture = revision
                    if beganUnmarked, await offMain({ [store] in store.captureCleanup.hasMarker }) { cleanupFinished = true }
                    if cleanupFinished {
                        do {
                            try await offMain { [marker] in try capture.clearCleanup(at: marker) }
                            await checkForget()
                            captureDue = false
                            cleanupFinished = false
                        } catch { cleanupProblem = "Couldn’t confirm capture cleanup" }
                    }
                }
            } catch {
                if source == "capture" { isReadCutShort = true }
                if Task.isCancelled { break }
                failure = Self.reason(error)
                totals.append("\(name) · incomplete")
                // Earlier batches may already have committed.
                if resolutionDue != true { resolutionDue = nil }
            }
            failures[source] = failure.map { "\(name) · \($0)" }
        }
        // The work around this pass may have changed the files since the capture agent's data was read.
        await checkForget()
        if only != nil {
            if let lastErasure { erasure = lastErasure }
            await timeline.publish()
            return
        }
        counts = totals
        if !Task.isCancelled {
            if let lastErasure { erasure = lastErasure }
            else {
                do { erasure = try await offMain { [store] in try store.erase() } }
                catch { storeProblem = Self.reason(error) }
            }
            // What was captured has no folder, so after reading that alone there is nothing to look up. Looking at the
            // sessions' folders is for the reader, which may need the owner's permission.
            let hasFolders = adapters.contains { $0.source != "capture" }
            do {
                if hasFolders, resolutionDue == nil {
                    resolutionDue = try await offMain { [store] in try store.hasUnresolvedFolders }
                }
                if hasFolders, resolutionDue == true {
                    progress = "Resolving projects…"
                    try await Self.resolve(store)
                    resolutionDue = false
                }
            } catch {
                if !Task.isCancelled { storeProblem = "Projects · " + Self.reason(error) }
            }
        }
        await timeline.publish()
    }

    private func captureRevision() async throws -> Data? {
        guard let directory = capture?.directory else { return nil }
        return try await offMain { [store] in try store.captureCleanup.revision(in: directory) }
    }

    private enum Update: Sendable {
        case progress(Int, Int)
        case complete(Result<IngestReport, Error>)
    }

    /// Swift cancellation cannot interrupt a blocked filesystem call. Stop
    /// waiting, but quarantine that source until the cancelled worker exits.
    private func read(_ adapter: any SourceAdapter, name: String) async throws -> IngestReport {
        let source = adapter.source
        guard reading.insert(source).inserted else { throw SourceRefusal(reason: "Previous read is still stalled") }
        let (updates, continuation) = AsyncStream.makeStream(of: Update.self)
        let worker = Task.detached(priority: .utility) { [store, capture, identity] in
            let result = Result {
                if source == "capture", try capture?.captureIdentity() != identity { throw CaptureSettingsError.linkedFile }
                return try store.ingest(from: adapter) { index, total in
                    continuation.yield(.progress(index, total))
                }
            }
            await MainActor.run { _ = self.reading.remove(source) }
            continuation.yield(.complete(result))
            continuation.finish()
        }
        let limit = readLimits[source]!
        var deadline = ContinuousClock.now + limit.duration
        let watchdog = Task {
            while !Task.isCancelled {
                try await limit.sleepUntil(deadline)
                if .now >= deadline {
                    worker.cancel()
                    continuation.finish()
                    return
                }
            }
        }
        defer { watchdog.cancel(); worker.cancel() }
        return try await withTaskCancellationHandler {
            for await update in updates {
                switch update {
                case let .progress(index, total):
                    deadline = .now + limit.duration
                    if total > 0 { progress = "Reading \(name) · \(index) of \(total)" }
                case .complete(let result): return try result.get()
                }
            }
            try Task.checkCancellation()
            throw SourceRefusal(reason: "Reading stalled. Skipped this update.")
        } onCancel: {
            worker.cancel()
            continuation.finish()
        }
    }

    @concurrent private static func resolve(_ store: ActivityStore) async throws {
        try ProjectResolver.attribute(in: store)
    }

    static func reason(_ error: Error) -> String {
        if let refusal = error as? SourceRefusal { return refusal.reason }
        if case ActivityStoreError.newerSchema = error { return "This Rúnir is older than its store. Nothing was changed. Open the newer Rúnir instead." }
        if let store = error as? ActivityStoreError { return store.description }
        if let window = error as? StoreWindowError { return window.description }
        let code = error as NSError
        return "\(code.domain) error \(code.code)"
    }
}
