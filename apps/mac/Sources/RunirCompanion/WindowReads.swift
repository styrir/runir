import Foundation
import Observation
import RunirReaderLink
import RunirSources

/// What the window knows of the reader, which is another process and the only one that reads session files. If nobody
/// reads, the window starts a reader of its own, which ends with it.
@MainActor @Observable final class WindowReads {
    /// The reader that this window starts.
    struct Program: Equatable, Sendable {
        let file: URL
        let arguments: [String]
    }

    private(set) var health = ReaderHealth.checking
    /// Nil unless the owner has not allowed the reader to look for projects. The judge passes over that.
    private(set) var foldersWithoutProject: Int?
    /// Three readers of this window have ended within five minutes. No more is started until the owner says so.
    private(set) var hasGivenUp = false
    var isReading: Bool { if case .reading = health { true } else { false } }
    @ObservationIgnored private let directory: URL
    @ObservationIgnored let program: Program
    @ObservationIgnored private let changePatience: Duration
    @ObservationIgnored private let isSeen: @MainActor () -> Bool
    /// A post says that the reader did something, and may be lost, so the looks go on without one. It is never answered
    /// with a ping.
    @ObservationIgnored private lazy var monitor = ReaderMonitor(directory: directory) { [weak self] in
        Task { @MainActor in await self?.look(ping: false) }
    }
    /// Nil until the store is open.
    @ObservationIgnored private weak var timeline: StoreTimeline?
    @ObservationIgnored private var lookingAtStore: Task<Void, Never>?
    @ObservationIgnored private var isStoreDue = false
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private(set) var hasStopped = false
    /// Since when the reader has been asked without a break. Nobody can have been silent for longer.
    @ObservationIgnored private var began: ContinuousClock.Instant?
    /// Whose mark may keep the reader from writing.
    @ObservationIgnored weak var turns: WindowTurn?
    /// Since when the mark of a change that is over is still there. `WindowTurn` tries every second to take it away.
    @ObservationIgnored private var markLeft: ContinuousClock.Instant?
    /// When `judgeAgain` last did.
    @ObservationIgnored private var judged: ContinuousClock.Instant?
    @ObservationIgnored private var observation: ReaderObservation?
    /// From the decision to start one until it has ended.
    @ObservationIgnored private var own: Task<OwnReader?, Never>?
    /// When readers of this window ended that nobody had told to, in the last five minutes.
    @ObservationIgnored private var endings: [ContinuousClock.Instant] = []

    init(directory: URL, program: Program, changePatience: Duration = .seconds(30), isSeen: @escaping @MainActor () -> Bool = { true }) {
        (self.directory, self.program, self.changePatience, self.isSeen) = (directory, program, changePatience, isSeen)
    }

    /// From now on the screens hear of what is stored. When this returns they know what there is.
    func follow(_ timeline: StoreTimeline) async {
        self.timeline = timeline
        await timeline.publish()
        judge()
    }

    /// Follows the reader until `stop()`. Waits for nothing.
    func start() {
        guard !hasStopped, following == nil else { return }
        began = .now
        following = Task {
            var isLooking = false
            while !Task.isCancelled {
                judgeAgain()
                // A disk that does not answer holds up the look, and not what is said about that.
                if !isLooking {
                    isLooking = true
                    Task { await look(ping: isSeen()); isLooking = false }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// For quitting. Comes back when this window's own reader has ended, which merges the store's log. That takes a
    /// second at most, and it would end without this too.
    func stop() async {
        hasStopped = true
        following?.cancel()
        expiry?.cancel()
        following = nil
        await own?.value?.end()
    }

    /// The owner wants it to be tried again.
    func retry() {
        (endings, hasGivenUp, began) = ([], false, .now)
        judge()
        Task { await look(ping: true) }
    }

    private func look(ping: Bool) async {
        lookAtStore()
        guard let seen = try? await monitor.sample(ping: ping) else { return judge() }
        observation = seen
        if !seen.held { startReader() } else if own == nil { (endings, hasGivenUp) = ([], false) }
        judge()
    }

    /// At most twice a second, because the screens ask again each time something has changed. By itself, so that a store
    /// that is busy does not keep anybody from hearing that the reader has stopped.
    private func lookAtStore() {
        isStoreDue = true
        guard lookingAtStore == nil, let timeline else { return }
        lookingAtStore = Task {
            while isStoreDue {
                isStoreDue = false
                await timeline.publish()
                judge()
                let counted = observation?.status?.flags.contains(.checksNotAllowed) == true ? await timeline.foldersWithoutProject() : nil
                if foldersWithoutProject != counted { foldersWithoutProject = counted }
                try? await Task.sleep(for: .milliseconds(500))
            }
            lookingAtStore = nil
        }
    }

    /// With no news. What was seen before the Mac slept, or while nobody saw the window, is too old to judge by: nobody
    /// was asked meanwhile.
    func judgeAgain(at now: ContinuousClock.Instant = .now) {
        let isBack = judged.map { $0.duration(to: now) > .seconds(10) } ?? false
        judged = now
        if isBack || !isSeen() { (observation, began, health) = (nil, now, .checking) }
        judge(at: now)
    }

    func judge(at now: ContinuousClock.Instant = .now) {
        markLeft = turns?.leftover == .mark && turns?.stage == nil ? markLeft ?? now : nil
        guard isSeen() else { return health = .checking }
        let isAskedForLong = began.map { $0.duration(to: now) >= .seconds(30) } ?? false
        guard let observation else {
            if isAskedForLong { health = .notUpdating(.noAnswer) }
            return
        }
        let sessions = timeline?.sessions
        var found = ReaderHealth.judge(observation, now: now, markPresent: timeline?.state?.hasMark ?? false,
                                       filesLeft: sessions?.filesLeft, unreadable: sessions?.unreadableFiles ?? 0,
                                       startsInFiveMinutes: hasGivenUp ? 3 : endings.count,
                                       newestRecord: timeline?.state?.newestRecordMs.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        if case .notUpdating(.noAnswer, _) = found, !isAskedForLong { found = .checking }
        // Longer than any change takes to put its mark away.
        if found == .checking, let markLeft, markLeft.duration(to: now) >= changePatience { found = .notUpdating(.unfinishedChange) }
        if health != found { health = found }
        // Nothing has to happen for this to be no longer certain.
        expiry?.cancel()
        guard following != nil, let answered = observation.answered, answered.duration(to: now) < .seconds(5) else { return }
        expiry = Task {
            try? await Task.sleep(until: answered + .seconds(5), clock: .continuous)
            if !Task.isCancelled { judgeAgain() }
        }
    }

    private func startReader() {
        guard own == nil, following != nil, !hasGivenUp else { return }
        own = Task { [program] in
            let reader = try? await offMain { try OwnReader(program) }
            Task {
                await reader?.isOver.wait()
                await ended()
            }
            return reader
        }
    }

    private func ended() async {
        own = nil
        guard following != nil else { return }
        endings = endings.filter { $0.duration(to: .now) < .seconds(300) } + [.now]
        if endings.count >= 3 {
            hasGivenUp = true
            judge()
        }
        await look(ping: false)
    }

    func words(hidesTimes: Bool) -> ReaderWords {
        ReaderWords(health, unreadableFiles: timeline?.sessions?.unreadableFiles ?? 0, foldersWithoutProject: foldersWithoutProject, hidesTimes: hidesTimes)
    }

    /// There is no store yet, or not one that can be shown. Its reader is at it.
    private(set) var isWaitingForStore = false

    var canRetryUpgrade: Bool {
        guard isWaitingForStore, case .notUpdating(.flags(let flags), _) = health else { return false }
        return flags.contains(.olderWindow)
    }

    private(set) var openingWait: String?

    /// Both taking the window and opening for display can wait behind an upgrade.
    func opening<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        defer { openingWait = nil }
        return try await offMain {
            try StoreLock.$onContention.withValue({
                DispatchQueue.main.async { self.openingWait = "Waiting for Rúnir to finish opening the activity store…" }
            }, operation: work)
        }
    }

    /// Opens the store for showing it. What is stored is there at once. If there is no store yet, or one that an older
    /// Rúnir left, a reader has to make or upgrade it first, and this waits for that. Any other obstacle is thrown.
    func open(_ openStore: @escaping @Sendable (URL) throws -> ActivityStore?) async throws -> ActivityStore {
        defer { isWaitingForStore = false }
        while !hasStopped {
            do {
                // It can wait for whoever makes or upgrades the store just now.
                if let store = try await opening({ [directory] in try openStore(directory) }) { return store }
            } catch ActivityStoreError.upgradeRequired {}
            isWaitingForStore = true
            start()
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CancellationError()
    }
}

/// A reader that this window has started. It goes with the window in any case, because it watches its parent, so it has
/// to be started directly and not through another program.
private final class OwnReader: @unchecked Sendable {
    let isOver = DoneSignal()
    private let process = Process()

    /// Not on the main thread.
    init(_ program: WindowReads.Program) throws {
        process.executableURL = program.file
        process.arguments = program.arguments
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { [isOver] _ in isOver.signal() }
        try process.run()
    }

    func end() async {
        kill(process.processIdentifier, SIGTERM)
        await isOver.wait()
    }
}
