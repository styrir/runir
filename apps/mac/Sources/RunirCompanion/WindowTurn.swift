import Foundation
import Observation
import RunirSources

/// The window's side of its turn: hides what is recorded, has changes made in the turn, and deals with whatever an
/// earlier window, or this one, could not bring to its end. One for each window, made before any store is opened.
///
/// While `stage` is set nothing recorded is shown, and for the mark the reader writes nothing. Only two things take it away: the
/// Forget is finished, or the owner has discarded it. A Forget that had begun is finished without asking, once, when the
/// window opens. In every other case it waits for the owner.
@MainActor @Observable final class WindowTurn {
    enum Stage: Equatable {
        case looking
        /// The mark says that it has begun, so a window after this one would go on with it.
        case finishing
        /// Confirmed, but cut off before it began. The owner says whether to finish it.
        case asks(OwnerChange)
        /// A mark that this build cannot read.
        case unclear
        /// It cannot be finished as things are. Why, and whether the owner may discard it instead.
        case blocked(String, canDiscard: Bool)
    }
    enum Progress { case waiting, begun }
    /// The next window may find a Forget begun, and finish it without asking, though this one knows better.
    enum Unsaved { case neverBegan, discarded }

    private(set) var stage: Stage? = .looking
    /// The Forget that was confirmed in this window, until its turn is over.
    private(set) var forget: Progress?
    /// What became of an earlier Forget.
    private(set) var note: String?
    private(set) var leftover: StoreWindow.Leftover?
    private(set) var mayResume: Unsaved?
    /// The owner has said yes once to discarding it.
    private(set) var asked: StoreWindow.Discard?

    @ObservationIgnored let answers = LateAnswers()
    @ObservationIgnored weak var ingest: IngestCoordinator?
    @ObservationIgnored private let window: StoreWindow
    @ObservationIgnored private let t3Home: URL?
    @ObservationIgnored private let adapters: [any SourceAdapter]
    @ObservationIgnored private let capture: CaptureSettings?
    @ObservationIgnored private let now: @Sendable () -> Int64
    @ObservationIgnored private var isHolding = false
    @ObservationIgnored private var isChanging = false
    /// The owner's last press is still being carried out. Another one meanwhile does nothing.
    @ObservationIgnored private var isAnswering = false
    @ObservationIgnored private var tidying: Task<Void, Never>?
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Hides everything until `settle()` has looked.
    init(window: StoreWindow, adapters: [any SourceAdapter], capture: CaptureSettings? = nil, t3Home: URL? = nil,
         now: @escaping @Sendable () -> Int64 = { Date.now.milliseconds }) {
        self.t3Home = t3Home
        (self.window, self.adapters, self.capture, self.now) = (window, adapters, capture, now)
        hold()
    }

    // MARK: A Forget that is not finished

    /// Before anything is opened for display, and when the owner wants to try again.
    func settle() async {
        guard !isAnswering else { return }
        isAnswering = true
        defer { isAnswering = false }
        hold()
        (stage, asked) = (.looking, nil)
        await look(after: nil)
    }

    /// Comes back when nothing is unfinished any more.
    func untilClear() async {
        while stage != nil { await withCheckedContinuation { waiting.append($0) } }
    }

    /// The owner's answer to a Forget that was cut off before it began. It stays the one confirmed then.
    func finish() async {
        guard !isAnswering, case .asks(let change) = stage else { return }
        isAnswering = true
        defer { isAnswering = false }
        (stage, asked) = (.looking, nil)
        do {
            try await offMain { [window] in try window.resume(change) }
            mayResume = nil
            await look(after: nil)
        } catch { await look(after: error) }
    }

    var canDiscard: Bool {
        switch stage {
        case .asks, .unclear, .blocked(_, canDiscard: true): true
        default: false
        }
    }

    /// The owner's first yes. Nothing is discarded before the second.
    func askToDiscard() async {
        guard !isAnswering, canDiscard else { return }
        isAnswering = true
        defer { isAnswering = false }
        do { asked = try await offMain { [window, isAway] in try window.askToDiscard(ifGone: isAway) } }
        catch { await look(after: error) }
    }

    func keep() { asked = nil }
    func dismissNote() { note = nil }

    /// The owner's second yes. Takes the mark away and nothing else.
    func discard(_ asked: StoreWindow.Discard) async {
        guard !isAnswering, canDiscard else { return }
        isAnswering = true
        defer { isAnswering = false }
        let hadBegun = if case .blocked = stage { true } else { false }
        (stage, self.asked) = (.looking, nil)
        do {
            try await offMain { [window] in try window.discard(asked) }
            note = "The unfinished Forget was discarded. Items you asked to forget may show again."
            await look(after: nil)
        } catch {
            if hadBegun, error as? StoreWindowError == .notWithdrawn { mayResume = .discarded }
            await look(after: error)
        }
    }

    /// Looked at anew each time it is asked. One that cannot be looked at is not there for a Forget either.
    private var isAway: @Sendable (Data) -> Bool {
        { [capture] folder in (try? capture?.captureIdentity()) != folder }
    }

    /// What is there now decides what the window does. After an error nothing is begun again by itself.
    private func look(after error: (any Error)?) async {
        if error as? StoreWindowError == .notStarted { mayResume = .neverBegan }
        do {
            switch try await offMain({ [window] in try window.settle() }) {
            case .nothing:
                (mayResume, leftover) = (nil, window.leftover)
                await clear()
            case .pending(let change): stage = .asks(change)
            case .unfinishable: stage = .unclear
            case .forget(let change):
                guard let error else { return await finishStarted() }
                let canDiscard = if let folder = change.forget?.captureFolder { await offMain { [isAway] in isAway(folder) } } else { false }
                stage = .blocked(why(error), canDiscard: canDiscard)
            }
        } catch StoreWindowError.markNotRemoved {
            // It asks nothing. Only its file is still there.
            leftover = .mark
            await clear()
        } catch {
            leftover = window.leftover
            stage = .blocked(why(error), canDiscard: false)
        }
    }

    private func finishStarted() async {
        stage = .finishing
        do {
            let finished = try await IngestCoordinator.finishInterruptedForget(in: window, adapters: adapters, capture: capture, t3Home: t3Home, now: now)
            note = finished?.notice
            mayResume = nil
            await tidy()
            await clear()
        } catch { await look(after: error) }
    }

    private func why(_ error: any Error) -> String {
        if error as? StoreWindowError == .notWithdrawn, let closeWarning { return closeWarning }
        return switch error {
        case let known as ForgetNotFinished: known.description
        case let known as StoreWindowError: known.description
        case let known as ActivityStoreError: known.description
        default: CaptureErrorText.message(for: error, action: "forget", fallback: "A Forget is not finished yet.")
        }
    }

    // MARK: Changes of this window

    /// Right when the owner confirms: hides everything, and gives the time of the confirmation. Throws if this is not
    /// the moment for one, and then nothing has happened.
    func confirm() throws -> Int64 {
        guard stage == nil, forget == nil else { throw StoreWindowError.unfinishedForget }
        guard !isChanging else { throw StoreWindowError.inTurn }
        (forget, note) = (.waiting, nil)
        hold()
        return now()
    }

    /// After `confirm()`. Can be cancelled until `forget` says that it has begun. Throws `CancellationError` only if it is
    /// certain that it will not be carried out, and `ForgetNotFinished.unfinished` if `stage` says what is left.
    func forget<T: Sendable>(_ what: OwnerChange.Forget, confirmedMs: Int64,
                             _ work: @escaping @Sendable (ActivityStore) async throws -> T) async throws -> T {
        defer { forget = nil }
        await tidying?.value
        do {
            let result = try await window.turn(.forget(what), confirmedMs: confirmedMs) { store in
                await self.begins()
                return try await work(store)
            }
            await tidy()
            await clear()
            return result
        } catch {
            await look(after: error)
            if stage != nil { throw ForgetNotFinished.unfinished }
            // Withdrawn after all, and what hindered that is over or harmless.
            guard [.notWithdrawn, .markNotRemoved].contains(error as? StoreWindowError) else { throw error }
            throw Task.isCancelled ? CancellationError() : StoreWindowError.markNotWritten(diskFull: false)
        }
    }

    private func begins() async {
        forget = .begun
    }

    /// A correction: made in a turn, with nothing hidden.
    func change(_ work: @escaping @Sendable (ActivityStore) async throws -> Void) async throws {
        guard stage == nil, forget == nil, !isChanging else { throw StoreWindowError.inTurn }
        isChanging = true
        defer { isChanging = false }
        await tidying?.value
        do { try await window.turn(.turn, confirmedMs: now(), work) } catch {
            await tidy()
            throw error
        }
        await tidy()
    }

    /// Nothing is being changed, and nothing is unfinished.
    var isFree: Bool { stage == nil && forget == nil && !isChanging }

    /// The window asks this every second, because the reader stands aside for as long as the mark is there.
    func tidyWhileIdle() async {
        if isFree { await tidy() }
    }

    /// Tries again to take away what a change that is over has left behind.
    func tidy() async {
        if leftover == nil { leftover = window.leftover }
        guard leftover != nil else { return }
        if tidying == nil {
            tidying = Task {
                do {
                    _ = try await offMain { [window] in try window.settle() }
                    leftover = window.leftover
                } catch StoreWindowError.markNotRemoved { leftover = .mark }
                catch { leftover = window.leftover ?? leftover }
                tidying = nil
            }
        }
        await tidying?.value
    }

    // MARK: Hiding

    private func hold() {
        guard !isHolding else { return }
        isHolding = true
        answers.hide()
    }

    private func clear() async {
        await ingest?.catchUp()
        (stage, asked) = (nil, nil)
        isHolding = false
        answers.show()
        let ready = waiting
        waiting = []
        for one in ready { one.resume() }
    }
}
