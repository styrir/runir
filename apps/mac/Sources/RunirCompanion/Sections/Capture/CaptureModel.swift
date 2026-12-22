import Foundation
import MinniCore
import Observation
import SwiftUI

/// Time ranges the Forget sheet offers.
enum ForgetRange: String, CaseIterable, Identifiable {
    case last15Minutes, lastHour, today, last7Days, everything, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .last15Minutes: "Last 15 minutes"
        case .lastHour: "Last hour"
        case .today: "Today"
        case .last7Days: "Last 7 days"
        case .everything: "All stored activity"
        case .custom: "Custom range…"
        }
    }

    /// Start and end in milliseconds since 1970. Custom times are cut to the minute the pickers show,
    /// so a time shown as 13:00 means 13:00:00 and not whatever seconds the clock held.
    func bounds(now: Date = Date(), calendar: Calendar = .current, custom: ClosedRange<Date>? = nil) -> (start: Int64, end: Int64)? {
        let end = Clock.milliseconds(now)
        switch self {
        case .last15Minutes: return (Clock.milliseconds(now.addingTimeInterval(-15 * 60)), end)
        case .lastHour: return (Clock.milliseconds(now.addingTimeInterval(-3_600)), end)
        case .today: return (Clock.milliseconds(calendar.startOfDay(for: now)), end)
        case .last7Days: return (Clock.milliseconds(now.addingTimeInterval(-7 * 86_400)), end)
        case .everything: return (0, end)
        case .custom:
            guard let custom else { return nil }
            func minute(_ date: Date) -> Int64 { Clock.milliseconds(Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)) }
            return (minute(custom.lowerBound), minute(custom.upperBound))
        }
    }
}

extension ForgetRequest {
    /// The sentence a confirmation shows, naming what will be removed and between which clock times.
    /// An app is shown by its name and its bundle identifier, which is what is actually matched.
    func summary(range: ForgetRange, appName: String? = nil, format: Date.FormatStyle = Date.FormatStyle(date: .abbreviated, time: .shortened)) -> String {
        let what: String
        switch target {
        case .everything: what = "all stored activity, from every app and site,"
        case .app(let bundleID):
            what = appName.map { $0 == bundleID ? "stored activity from the app \(bundleID)" : "stored activity from the app \($0) (\(bundleID))" }
                ?? "stored activity from the app \(bundleID)"
        case .site(let domain): what = "stored activity from \(domain) and its subdomains"
        }
        let when: String
        if range == .everything {
            when = "with no time limit"
        } else {
            let from = Date(timeIntervalSince1970: Double(start) / 1_000).formatted(format)
            let to = Date(timeIntervalSince1970: Double(end) / 1_000).formatted(format)
            when = "from \(from) to \(to)" + (range == .custom ? "" : " (\(range.title.lowercased()))")
        }
        return "This removes \(what) \(when)."
    }
}

/// Runs blocking file or store work on a dispatch thread, not on the cooperative pool, which a few seconds
/// of blocking reads would otherwise starve for every other task in the app.
func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try work() })
        }
    }
}

func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
    }
}

/// Keeps something large until the caller has surely let go of it, so that its memory is not given back on the main thread.
func giveBackOffMain<T: Sendable>(_ value: T) {
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { withExtendedLifetime(value) {} }
}

/// A change to the settings that is not saved yet, or could not be.
struct PendingChange: Identifiable, Equatable {
    enum Key: Hashable { case app(String), site(String) }
    /// Tightening stops capture. The core library keeps trying to save what is handed to it, an Allow
    /// included: it gives way to a later Don't allow, so a late save cannot undo a newer choice. The one
    /// change it cannot carry, removing a blocked site, is never retried on its own.
    enum Kind { case tighten, loosen }
    enum State: Equatable {
        case saving
        /// The core is trying again; the change is not in the file yet.
        case retrying(String)
        /// Refused or failed, and waiting for the owner.
        case failed(String)
    }

    let id: Int
    let key: Key
    let kind: Kind
    /// What the owner asked for: "Don't allow Calendar".
    let label: String
    var state: State
    /// Held by the core library, which cannot be told to stop: there is no "stop trying".
    var viaCore = false
    /// The core has been given it. Until then it is only queued here, and the core's "nothing is unsaved"
    /// says nothing about it.
    var handedOver = false
    /// The core's number for it. 0 for what was left from the last run.
    var number = 0

    /// What the screen says while it is not saved. Capture follows the file, so until the file holds a
    /// Don't allow, capture of that app goes on.
    var message: String {
        switch (kind, state) {
        case (.tighten, .saving): "Not saved yet: \(label). Capture continues until it is saved."
        case (.tighten, .retrying(let why)): "Not saved: \(label). \(why) Capture continues while Rúnir keeps trying."
        case (.tighten, .failed(let why)): "Not saved: \(label). \(why)"
        case (.loosen, .saving): "Not saved yet: \(label)."
        case (.loosen, .retrying(let why)): "Not saved: \(label). \(why) Rúnir keeps trying."
        case (.loosen, .failed(let why)): "Not saved: \(label). \(why)"
        }
    }

    var isFailure: Bool { state != .saving }
}

/// State and actions behind the Capture screen. One instance lives as long as the app, so a change or
/// a Forget that is running is not lost when the owner switches section, and its outcome is shown
/// whichever section is open.
///
/// Settings changes and the store are different files and take different queues: a "Don't allow" never
/// waits behind a running Forget. Each queue is serial, in the order things were asked for. A settings
/// change reads the file, changes it and writes it back, so two at once would overwrite each other.
/// Calls return at once; the work runs in order behind them. All file and store work runs off the main
/// thread.
@MainActor @Observable
final class CaptureModel {
    struct Notice: Equatable {
        enum Kind { case info, problem }
        let kind: Kind
        let text: String
        /// A blocked site that can be put back.
        var undoSite: String?
    }

    enum ForgetStatus: Equatable {
        case idle
        case running(String)
        case finished(String)
        case failed(String)
    }

    /// Where on the Capture screen a Forget was asked for. Its result is shown there.
    enum ForgetControl { case offer, sheet }

    enum StoredSites: Equatable {
        case loading
        case ready([String])
        case failed
    }

    /// Offered right after a rule is tightened and saved. Tightening never removes what is already
    /// stored; that stays until Forget, and this is the one-step way to Forget it too.
    struct ForgetOffer: Equatable, Identifiable {
        let target: ForgetTarget
        /// What the owner knows it by: the app's name or the site.
        let name: String

        var id: String {
            switch target {
            case .everything: "everything"
            case .app(let value): "app:" + value.lowercased()
            case .site(let value): "site:" + value.lowercased()
            }
        }
        var title: String { "Also forget what's already stored from \(name)" }
        static let rule = "Stored activity is not removed by this. It stays until you forget it."

        var isSite: Bool { if case .site = target { true } else { false } }

        /// What the offer is about, as the owner would say it: the app, or the site that is now blocked.
        var subjectSentence: String { isSite ? "\(name) is now blocked." : "\(name) is no longer captured." }

        /// The request the offer stands for, its count and its Forget alike: everything stored from the app or site.
        /// Counted again when the owner asks to Forget, and that count is what is confirmed.
        var request: ForgetRequest? {
            guard let bounds = ForgetRange.everything.bounds() else { return nil }
            return ForgetRequest(target: target, start: bounds.start, end: bounds.end)
        }

        /// The one sentence of the bar. It names the app or site, or counts them when there are several, and says
        /// what the owner needs to know: the stored activity stays until it is forgotten.
        static func sentence(_ offers: [ForgetOffer], count: Int?? = nil) -> String {
            guard offers.count == 1, let only = offers.first else {
                return "\(offers.count) apps and sites are no longer captured. Their stored activity stays until you forget it."
            }
            switch count {
            case .some(.some(let stored)) where stored > 0:
                return only.subjectSentence + " \(stored.formatted()) stored \(stored == 1 ? "item stays" : "items stay") until you forget \(stored == 1 ? "it" : "them")."
            case .some(.some):
                return only.subjectSentence + " Nothing is stored from it."
            default:
                return only.subjectSentence + " Its stored activity stays until you forget it."
            }
        }
    }

    /// A Forget whose target and range were fixed, counted and put in front of the owner to confirm.
    /// What is confirmed is this value and no other.
    struct ForgetPlan: Equatable, Identifiable {
        let id = UUID()
        let request: ForgetRequest
        let sentence: String
        /// Who it is about, for the result: "Calendar".
        let subject: String
        /// nil when the store could not be counted.
        let count: Int?

        var confirmation: String {
            let tail = " Imported history is kept."
            switch count {
            case 0?: return sentence + " Nothing stored matches, so there is nothing to remove." + tail
            case let count?:
                return sentence + " \(count.formatted()) stored \(count == 1 ? "item matches" : "items match"). Capture may pause while this runs, longer on a large store. This can’t be undone." + tail
            case nil:
                return sentence + " The number of matching items could not be counted. Capture may pause while this runs, longer on a large store. This can’t be undone." + tail
            }
        }

        /// Nothing counted and nothing to run: zero matches.
        var isEmpty: Bool { count == 0 }
    }

    private typealias Job = @MainActor @Sendable () async -> Void

    let settings: CaptureSettings
    var coordinator: IngestCoordinator?
    /// The safety latch is on and this is the real data directory: the screen only reads. So it does until the
    /// folder has been looked at.
    private(set) var isViewOnly = true
    private var loadedSnapshot = CaptureSnapshot() { didSet { snapshotRevision += 1 } }
    private var snapshotRevision = 0
    private var loadedRevision: Data?
    /// Recorded activity is hidden, also what is only counted or listed here.
    var isHidden: Bool { coordinator?.isHidden == true }
    private let alone = LateAnswers()
    private var answers: LateAnswers { coordinator?.answers ?? alone }
    var finishingForget: Bool {
        isHidden || coordinator?.finishingCapture == true || loadedRevision != coordinator?.reconciledCapture
            || loadedSnapshot.storeProblem == CaptureReadError.finishingForget.description
    }
    var snapshot: CaptureSnapshot {
        guard finishingForget else { return loadedSnapshot }
        return CaptureSnapshot(config: loadedSnapshot.config, configProblem: loadedSnapshot.configProblem,
                               storeProblem: coordinator?.cleanupProblem ?? CaptureReadError.finishingForget.description)
    }
    private(set) var loaded = false
    var search = ""
    var newSite = ""
    private(set) var siteProblem: String?
    private(set) var notice: Notice?
    private(set) var forgetStatus: ForgetStatus = .idle
    /// The control that started the latest Forget.
    private(set) var forgetControl = ForgetControl.sheet
    private var loadedSites: StoredSites = .loading
    var storedSites: StoredSites { finishingForget ? .loading : loadedSites }
    /// One offer per app or site that was tightened and saved, until it is taken up, declined, or that
    /// app or site is loosened.
    private(set) var forgetOffers: [ForgetOffer] = []
    /// The offer whose matching items are being counted, if any.
    private(set) var countingOffer: ForgetOffer?
    /// A frozen Forget waiting for the owner's yes. One at a time.
    private(set) var pendingPlan: ForgetPlan?
    /// Changes not saved yet, and why, by app or site. Never cleared by another change succeeding.
    private(set) var changes: [PendingChange.Key: PendingChange] = [:]
    /// Apps reset with Ask again, kept in the waiting list while the app is open even when nothing is
    /// stored for them, so the choice does not vanish.
    private(set) var resetApps: [SeenApp] = []
    /// Stored apps for the Forget sheet, sorted once per load, with names that need telling apart marked.
    private var loadedApps: [ForgetAppChoice] = []
    var forgetApps: [ForgetAppChoice] { finishingForget ? [] : loadedApps }

    /// Jobs queued or running, on both queues. The app waits for this to reach zero before it quits.
    private(set) var pendingJobs = 0
    private var settingsJobs = 0
    private var storeJobs = 0
    /// Bumped each time a change finishes, so a read that began before it is not shown after it.
    private var writeGeneration = 0
    private var storeReloadWanted = false
    private let settingsQueue: AsyncStream<Job>.Continuation
    private let storeQueue: AsyncStream<Job>.Continuation
    private var nextChangeID = 0
    private let reads = StoreReads()
    private var appliers: [Int: Applier] = [:]
    private var planGeneration = 0

    private struct Applier {
        let reloadsStore: Bool
        let after: @MainActor () -> Void
        /// For a change the core cannot carry: written here, once.
        let work: (@Sendable (CaptureSettings) throws -> Void)?
        /// For a change the core carries: checked here, then handed over.
        let core: (change: SettingsChange, check: @Sendable (CaptureSettings) throws -> Void)?
    }

    init(settings: CaptureSettings = CaptureSettings()) {
        self.settings = settings
        let (settingsStream, settingsContinuation) = AsyncStream.makeStream(of: Job.self)
        let (storeStream, storeContinuation) = AsyncStream.makeStream(of: Job.self)
        settingsQueue = settingsContinuation
        storeQueue = storeContinuation
        Task { await prepare(); for await job in settingsStream { await job() } }
        Task { await prepare(); for await job in storeStream { await job() } }
    }

    private var preparing: Task<Void, Never>?

    /// Looks at the capture folder and reads what the last run left unsaved, off the main thread. Done before
    /// anything else, once, however many ask.
    func prepare() async {
        if preparing == nil {
            preparing = Task { [self] in
                let settings = settings
                let viewOnly = await offMain { settings.isViewOnly }
                isViewOnly = viewOnly
                guard !viewOnly else { return }
                let update: @Sendable (CoreSettingsWriter.State) -> Void = { [weak self] state in Task { @MainActor in self?.coreUpdated(state) } }
                let restored = await offMain {
                    settings.writer.setOnUpdate(update)
                    return settings.writer.restored()
                }
                show(restored)
                await offMain { settings.writer.resume() }
            }
        }
        await preparing?.value
    }

    var isForgetting: Bool {
        if case .running = forgetStatus { true } else { false }
    }

    // MARK: What is not saved

    func pendingChange(for key: PendingChange.Key) -> PendingChange? { changes[key] }

    /// Unsaved tightenings: capture of these apps or sites continues until they are saved.
    var unsavedTightenings: [PendingChange] { changes.values.filter { $0.kind == .tighten }.sorted { $0.id < $1.id } }

    /// Changes whose failure the owner has to see, oldest first.
    var failedChanges: [PendingChange] { changes.values.filter(\.isFailure).sorted { $0.id < $1.id } }

    /// Whatever the owner has not yet been told: a failed Forget, or a change that could not be saved.
    var outstandingProblem: String? {
        if case .failed(let text) = forgetStatus { return text }
        if let turns = coordinator?.turns, turns.stage != nil, let words = turns.words { return words.title + " " + words.text }
        return failedChanges.first?.message
    }

    /// What has to be said before the app goes: what failed, and what going now would mean for a Forget. That one is
    /// unfinished is not among it, because the next window sees to that.
    var quitProblems: [QuitProblem] {
        var problems = failedChanges.map(QuitProblem.init)
        if case .failed(let text) = forgetStatus { problems.insert(QuitProblem(text), at: 0) }
        if let warning = coordinator?.turns?.closeWarning { problems.append(QuitProblem(warning)) }
        return problems
    }

    struct QuitProblem {
        /// The same for as long as it is the same problem, also if its words change.
        let id: String
        let text: String
        init(_ text: String) { (id, self.text) = (text, text) }
        init(_ change: PendingChange) { (id, text) = ("change \(change.id)", change.message) }
    }

    // MARK: Reading

    /// Reloads. The store is opened only when asked, because opening it briefly locks the
    /// agent's database; settings alone are cheap to re-read. A read that began before a change
    /// finished is dropped, and nothing is shown while changes are still queued: the last change
    /// reloads once, so an old value never replaces a newer one. The store is not read while a Forget
    /// holds it.
    func reload(includeStore: Bool = true) async {
        let settings = settings
        let startedAt = writeGeneration
        let withStore = includeStore && storeJobs == 0 && !answers.isHidden
        let revision = coordinator?.reconciledCapture
        if withStore {
            try? await answers.ask({ await offMain { settings.load(includeStore: true) } }) {
                take($0, withStore: true, revision: revision, startedAt: startedAt)
            }
        } else {
            take(await offMain { settings.load(includeStore: false) }, withStore: false, revision: revision, startedAt: startedAt)
        }
    }

    private func take(_ fresh: CaptureSnapshot, withStore: Bool, revision: Data?, startedAt: Int) {
        guard writeGeneration == startedAt, settingsJobs == 0, !(withStore && storeJobs > 0) else { return }
        if withStore {
            if loadedRevision != revision { loadedSites = .loading }
            loadedRevision = revision
            if loadedSnapshot != fresh { loadedSnapshot = fresh }
            loadedApps = ForgetAppChoice.choices(from: fresh.seenApps)
        } else {
            // Keep what the store said last time; take the new settings.
            var merged = loadedSnapshot
            merged.config = fresh.config
            merged.configProblem = fresh.configProblem
            // The settings are read every few seconds, and are nearly always as they were.
            if loadedSnapshot != merged { loadedSnapshot = merged }
        }
        loaded = true
    }

    /// Every site with stored activity, for the Forget sheet. Read when the sheet opens.
    func loadStoredSites() async {
        loadedSites = .loading
        let settings = settings
        try? await answers.ask({ [reads] in await reads.run { try? settings.storedSites() } }) {
            loadedSites = $0.map(StoredSites.ready) ?? .failed
        }
    }

    /// How many stored items a request matches now; nil if the store cannot be read.
    func matchCount(_ request: ForgetRequest) async -> Int? {
        let settings = settings
        var count: Int?
        try? await answers.ask({ [reads] in await reads.run { settings.matchCount(request) } }) { count = $0 }
        return count
    }

    // MARK: Changes, in the order they were asked for

    func choose(_ consent: AppConsent, bundleID: String, name: String) {
        let shown = name.isEmpty ? bundleID : name
        let target = ForgetTarget.app(bundleID)
        submitToCore(key: .app(bundleID.lowercased()), kind: consent == .deny ? .tighten : .loosen,
                     label: consent == .deny ? "Don’t allow \(shown)" : "Allow \(shown)",
                     change: .decide(bundleID: bundleID, name: name, decision: consent, source: .settings, at: Clock.milliseconds()),
                     check: { try $0.checkDecision(bundleID: bundleID, name: name) },
                     after: { [self] in
                         // Tightening stops new capture only. What is stored stays, and the owner is offered the Forget.
                         if consent == .deny { offer(ForgetOffer(target: target, name: shown)) } else { withdrawOffer(for: target) }
                     })
    }

    func askAgain(bundleID: String, name: String = "") {
        let known = SeenApp(bundleID: bundleID, name: name)
        // A cleared choice may move the app to the waiting group, which needs the store's list.
        submitToCore(key: .app(bundleID.lowercased()), kind: .loosen, label: "Ask again for \(name.isEmpty ? bundleID : name)", reloadsStore: true,
                     change: .askAgain(bundleID: bundleID), check: { _ in },
                     after: { [self] in
                         withdrawOffer(for: .app(bundleID))
                         if !resetApps.contains(where: { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }) { resetApps.append(known) }
                     })
    }

    /// Apps waiting for a choice: those with stored activity, then any reset since launch that have none.
    func waitingApps(search: String = "") -> [SeenApp] {
        CaptureAppLists.waiting(snapshot, reset: resetApps, search: search)
    }

    /// Changes whenever the lists have to be worked out again.
    struct AppListRequest: Equatable {
        let snapshot: Int
        let search: String
        let reset: Int
        let isFinishingForget: Bool
    }
    var appListRequest: AppListRequest {
        AppListRequest(snapshot: snapshotRevision, search: search, reset: resetApps.count, isFinishingForget: finishingForget)
    }
    /// The lists of the Apps section for the latest request that has been worked out. Nil before the first.
    private(set) var appLists: CaptureAppLists?

    func makeAppLists() async {
        let request = appListRequest, snapshot = snapshot, reset = resetApps
        let lists = await offMain { CaptureAppLists(snapshot, reset: reset, search: request.search) }
        if request == appListRequest { appLists = lists }
    }

    func addSite() {
        let typed = newSite
        siteProblem = nil
        let check: SiteCheck
        do { check = try SiteRules.check(typed) }
        catch { siteProblem = CaptureErrorText.message(for: error, action: "add site"); return }
        newSite = ""
        if let correction = check.correction { notice = Notice(kind: .info, text: correction) }
        submitToCore(key: .site(check.domain.lowercased()), kind: .tighten, label: "Block \(check.domain)",
                     change: .blockSite(check.stored), check: { try $0.checkBlockedSite(check.stored) },
                     after: { [self] in offer(ForgetOffer(target: .site(check.domain), name: check.domain)) })
    }

    /// Removing a block is the one change the core library has no call for, so it is written here, once,
    /// and never tried again on its own.
    func removeSite(_ site: String) {
        let bare = site.lowercased().hasPrefix("*.") ? String(site.dropFirst(2)) : site
        submitDirect(key: .site(bare.lowercased()), kind: .loosen, label: "Stop blocking \(site)",
                     after: { [self] in
                         withdrawOffer(for: .site(bare))
                         notice = Notice(kind: .info, text: "\(site) is no longer blocked.", undoSite: site)
                     }) { try $0.removeBlockedSite(site) }
    }

    /// Puts back a site the owner just removed, exactly as it was.
    func undoRemoveSite(_ site: String) {
        let bare = site.lowercased().hasPrefix("*.") ? String(site.dropFirst(2)) : site
        submitToCore(key: .site(bare.lowercased()), kind: .tighten, label: "Block \(bare)", change: .blockSite(site), check: { _ in })
    }

    /// Tries a failed removal of a block again. Only the owner does this; everything else the core retries.
    func retry(_ key: PendingChange.Key) {
        guard var change = changes[key], !change.viaCore, change.isFailure else { return }
        change.state = .saving
        changes[key] = change
        attemptDirect(change.id)
    }

    /// Gives up on a change: it is dropped from the screen and never tried again.
    func dismissChange(_ key: PendingChange.Key) {
        guard let change = changes.removeValue(forKey: key) else { return }
        appliers[change.id] = nil
    }

    // MARK: Forget

    /// Runs `forget` on the store queue: a Forget never holds up a settings change. Reads of the store
    /// (counts, the site list) are stopped first, because an open read keeps a Forget waiting. Progress
    /// and a failure show in the shell; the result shows beside the control it was asked from. Each stays
    /// until dismissed.
    ///
    /// In the app everything recorded is hidden before this returns, and the turn is asked for at once, whatever else
    /// the queue has to do: from then on a Forget that is cut off is not lost. One at a time, because there is one mark.
    func forget(_ request: ForgetRequest, sentence: String, subject: String? = nil, from control: ForgetControl = .sheet) {
        var asked: Task<CaptureSettings.ForgetResult, any Error>?
        do {
            if let coordinator, let confirmedMs = try coordinator.confirm(request) {
                asked = Task { try await coordinator.forget(request, confirmedMs: confirmedMs) }
            }
        } catch {
            notice = Notice(kind: .problem, text: "Nothing was removed. " + CaptureErrorText.message(for: error, action: "forget"))
            return
        }
        cancelPlan()
        forgetTask = asked
        forgetControl = control
        forgetStatus = .running(sentence)
        enqueueStore { [self] in
            defer { if asked == forgetTask { forgetTask = nil } }
            let settings = settings
            do {
                let result: CaptureSettings.ForgetResult
                if let asked {
                    result = try await asked.value
                } else if let coordinator {
                    result = try await coordinator.forget(request)
                } else {
                    result = try await offMain { try settings.forget(request) }
                }
                let of = subject.map { " from \($0)" } ?? ""
                let text: String
                switch result.removed {
                case 0?: text = "Nothing matched\(subject.map { " for \($0)" } ?? ""), so nothing was removed."
                case let count?: text = "Removed \(count.formatted()) stored \(count == 1 ? "item" : "items")\(of). Copies already sent to readers can’t be taken back."
                case nil: text = "Removed what matched\(of). The number removed could not be counted. Copies already sent to readers can’t be taken back."
                }
                if let problem = result.problem {
                    let count = result.removed.map { "Removed \($0.formatted()) from the capture store. " } ?? ""
                    let warning = count + "Couldn’t confirm removal from all activity. " + problem
                    forgetStatus = .failed(warning)
                    announce(warning)
                } else {
                    forgetStatus = .finished(text)
                    announce(result.pendingErasure ? text + " Removed items are still being cleared from Rúnir’s store." : text)
                }
            } catch is CancellationError {
                forgetStatus = .idle
                notice = Notice(kind: .info, text: "The Forget was cancelled. Nothing was removed.")
            } catch ForgetNotFinished.unfinished {
                // The window says what is left, in place of everything recorded.
                forgetStatus = .idle
            } catch {
                let why = CaptureErrorText.message(for: error, action: "forget", fallback: CaptureErrorText.forgetNotFinished)
                let text = CaptureErrorText.isTextNotCleared(error)
                    ? (subject.map { "\($0): " } ?? "") + why
                    : "Forget did not finish" + (subject.map { " for \($0)" } ?? "") + ". " + why
                forgetStatus = .failed(text)
                announce(text)
            }
            storeReloadWanted = true
        }
    }

    /// The one that was confirmed last, in a window that takes turns.
    private var forgetTask: Task<CaptureSettings.ForgetResult, any Error>?

    /// Until it has begun.
    var canCancelForget: Bool { forgetTask != nil && coordinator?.turns?.forget == .waiting }
    func cancelForget() { if canCancelForget { forgetTask?.cancel() } }

    func dismissNotice() { notice = nil }

    private func offer(_ offer: ForgetOffer) {
        forgetOffers.removeAll { $0.id == offer.id }
        forgetOffers.append(offer)
    }

    private func withdrawOffer(for target: ForgetTarget) {
        let id = ForgetOffer(target: target, name: "").id
        forgetOffers.removeAll { $0.id == id }
    }

    func dismissOffer(_ offer: ForgetOffer) { forgetOffers.removeAll { $0.id == offer.id } }

    /// "Not now" on the bar: none of the pending offers is taken up. Nothing is removed.
    func dismissAllOffers() { forgetOffers.removeAll() }

    /// Turns an offer into a Forget of everything stored for that app or site: fixes the target and the
    /// range now, counts what matches, and waits for a yes. Nothing is removed until `confirmPlan`. Only
    /// one plan exists at a time: starting another drops the first, and a count that finishes after that
    /// is thrown away.
    func planForget(_ offer: ForgetOffer) async {
        planGeneration += 1
        let mine = planGeneration
        pendingPlan = nil
        dismissOffer(offer)
        countingOffer = offer
        let range = ForgetRange.everything
        guard let bounds = range.bounds() else { countingOffer = nil; return }
        let request = ForgetRequest(target: offer.target, start: bounds.start, end: bounds.end)
        let count = await matchCount(request)
        guard mine == planGeneration else { return }
        countingOffer = nil
        let appName: String? = if case .app = offer.target { offer.name } else { nil }
        pendingPlan = ForgetPlan(request: request, sentence: request.summary(range: range, appName: appName), subject: offer.name, count: count)
    }

    /// Runs exactly the plan the owner was shown, not whatever is stored now.
    func confirmPlan(_ plan: ForgetPlan) {
        if pendingPlan?.id == plan.id { pendingPlan = nil }
        if !plan.isEmpty { forget(plan.request, sentence: plan.sentence, subject: plan.subject, from: .offer) }
    }

    func cancelPlan() {
        planGeneration += 1
        pendingPlan = nil
        countingOffer = nil
    }

    func dismissForgetStatus() {
        if !isForgetting { forgetStatus = .idle }
    }

    /// Resolves once everything asked for so far has finished and the screen has been refreshed from it.
    func settle() async {
        await withCheckedContinuation { continuation in
            enqueueSettings(then: { continuation.resume() }) {}
        }
        await withCheckedContinuation { continuation in
            enqueueStore(then: { continuation.resume() }) {}
        }
    }

    /// `settle`, and then until the core library has saved every change it was handed, up to `timeout`
    /// seconds. For tests, and for callers that need the file to hold the change.
    func settleSaved(timeout: Double = 20) async {
        await settle()
        let started = Date()
        while Date().timeIntervalSince(started) < timeout, changes.values.contains(where: { $0.viaCore && !isRefused($0) }) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        await settle()
    }

    private func isRefused(_ change: PendingChange) -> Bool {
        if case .failed = change.state { true } else { false }
    }

    /// Resolves once nothing is queued, running, or waiting to be tried again.
    func waitUntilQuiet() async {
        while pendingJobs > 0 || !unsavedTightenings.isEmpty {
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    // MARK: Saving a change

    /// Registers a change and hands it to the core library, which saves it in the background and keeps
    /// trying until the file holds it. A later change for the same app or site replaces its entry on screen;
    /// the core applies both in order, so the later one wins. The row says "Not saved" until the file has it.
    private func submitToCore(key: PendingChange.Key, kind: PendingChange.Kind, label: String, reloadsStore: Bool = false,
                              change: SettingsChange, check: @escaping @Sendable (CaptureSettings) throws -> Void,
                              after: @escaping @MainActor () -> Void = {}) {
        nextChangeID += 1
        let id = nextChangeID
        if let old = changes[key] { appliers[old.id] = nil }
        var entry = PendingChange(id: id, key: key, kind: kind, label: label, state: .saving)
        entry.viaCore = true
        changes[key] = entry
        appliers[id] = Applier(reloadsStore: reloadsStore, after: after, work: nil, core: (change, check))
        enqueueSettings(reloadsStore: reloadsStore) { [self] in
            guard current(id) != nil, let core = appliers[id]?.core else { return }
            let settings = settings
            do {
                let number = try await offMain {
                    try core.check(settings)
                    return try settings.submit(core.change) { [weak self] in Task { @MainActor in self?.coreSaved(id) } }
                }
                if var handed = current(id) { handed.handedOver = true; handed.number = number; changes[handed.key] = handed; showRetrying() }
            } catch {
                // Refused outright (an always-blocked app, a linked file, the latch): trying again cannot help.
                guard var failing = current(id) else { return }
                failing.state = .failed(CaptureErrorText.message(for: error, action: "change settings"))
                changes[failing.key] = failing
                announce(failing.message)
            }
        }
    }

    /// The core library reports a change in the file.
    private func coreSaved(_ id: Int) {
        guard let change = current(id) else { return }
        changes[change.key] = nil
        let applier = appliers[id]
        appliers[id] = nil
        applier?.after()
        // Show what the file holds now, even if a Forget is still running.
        enqueueSettings(reloadsStore: applier?.reloadsStore ?? false) {}
    }

    /// Called after the core saved, and after it first failed to save.
    private func coreUpdated(_ state: CoreSettingsWriter.State) {
        coreIsFailing = state.isFailing
        if !state.hasUnsavedChanges {
            // Only what the core had been given when it said so.
            for entry in changes.values where entry.viaCore && entry.handedOver && entry.number <= state.submitted { coreSaved(entry.id) }
        } else {
            showRetrying()
        }
    }

    /// The core said it could not save, and has not saved since. It says so once, so a change handed over after that
    /// asks here.
    private var coreIsFailing = false

    private func showRetrying() {
        guard coreIsFailing else { return }
        var announced = false
        for var entry in changes.values where entry.viaCore && entry.handedOver && entry.state == .saving {
            entry.state = .retrying(CaptureErrorText.coreRetrying)
            changes[entry.key] = entry
            if !announced { announce(entry.message); announced = true }
        }
    }

    /// What the last run left unsaved shows again. The core saves it.
    private func show(_ restored: [SettingsChange]) {
        for change in restored {
            let key: PendingChange.Key, kind: PendingChange.Kind, label: String
            switch change {
            case .decide(let bundleID, let name, let decision, _, _):
                key = .app(bundleID.lowercased()); kind = decision == .deny ? .tighten : .loosen
                label = (decision == .deny ? "Don’t allow " : "Allow ") + (name.isEmpty ? bundleID : name)
            case .askAgain(let bundleID):
                key = .app(bundleID.lowercased()); kind = .loosen; label = "Ask again for \(bundleID)"
            case .blockSite(let site):
                let bare = site.lowercased().hasPrefix("*.") ? String(site.dropFirst(2)) : site
                key = .site(bare.lowercased()); kind = .tighten; label = "Block \(bare)"
            case .startPerAppConsent: continue
            }
            // Something asked for since then is the owner's newer word.
            guard changes[key] == nil || changes[key]?.number == 0 && changes[key]?.handedOver == true else { continue }
            nextChangeID += 1
            var entry = PendingChange(id: nextChangeID, key: key, kind: kind, label: label, state: .saving)
            entry.viaCore = true
            entry.handedOver = true   // the holder was given these when it started
            changes[key] = entry
            appliers[entry.id] = Applier(reloadsStore: false, after: {}, work: nil, core: nil)
        }
    }

    /// A change written here, not by the core: removing a block. It is tried once; a failure waits for the owner.
    private func submitDirect(key: PendingChange.Key, kind: PendingChange.Kind, label: String, reloadsStore: Bool = false,
                              after: @escaping @MainActor () -> Void = {}, _ work: @escaping @Sendable (CaptureSettings) throws -> Void) {
        nextChangeID += 1
        let id = nextChangeID
        if let old = changes[key] { appliers[old.id] = nil }
        changes[key] = PendingChange(id: id, key: key, kind: kind, label: label, state: .saving)
        appliers[id] = Applier(reloadsStore: reloadsStore, after: after, work: work, core: nil)
        attemptDirect(id)
    }

    private func current(_ id: Int) -> PendingChange? { changes.values.first { $0.id == id } }

    private func attemptDirect(_ id: Int) {
        enqueueSettings(reloadsStore: appliers[id]?.reloadsStore ?? false) { [self] in
            guard let change = current(id), let applier = appliers[id], let work = applier.work else { return }   // replaced or given up on
            let settings = settings
            do {
                try await offMain { try work(settings) }
                if current(id) != nil {
                    changes[change.key] = nil
                    appliers[id] = nil
                    applier.after()
                }
            } catch {
                // A change replaced since is the owner's newer word: this one is not reported.
                guard var failing = current(id) else { return }
                failing.state = .failed(CaptureErrorText.message(for: error, action: "change settings"))
                changes[failing.key] = failing
                announce(failing.message)
            }
        }
    }

    // MARK: Queues

    private func enqueueSettings(reloadsStore: Bool = false, then: (@MainActor @Sendable () -> Void)? = nil, _ work: @escaping Job) {
        pendingJobs += 1
        settingsJobs += 1
        settingsQueue.yield { [self] in
            await work()
            writeGeneration += 1
            pendingJobs -= 1
            settingsJobs -= 1
            if reloadsStore { storeReloadWanted = true }
            // The screen shows what the file holds as soon as the settings are saved, even if a Forget is still running.
            if settingsJobs == 0 { await reload(includeStore: storeReloadWanted && storeJobs == 0); if storeJobs == 0 { storeReloadWanted = false } }
            then?()
        }
    }

    private func enqueueStore(then: (@MainActor @Sendable () -> Void)? = nil, _ work: @escaping Job) {
        pendingJobs += 1
        storeJobs += 1
        storeQueue.yield { [self] in
            await work()
            writeGeneration += 1
            pendingJobs -= 1
            storeJobs -= 1
            if storeJobs == 0 && settingsJobs == 0 {
                let withStore = storeReloadWanted
                storeReloadWanted = false
                await reload(includeStore: withStore)
            }
            then?()
        }
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

/// Reads of the store started by the screen. A Forget lets them finish before it starts. The core's
/// "a waiting writer goes first" does not reach a read that is already open in this process: a Forget
/// behind a 4 s read finished after 5.2 s on the 60,000-event store (test `aForgetWaitsForARunningRead…`),
/// so this wait stays, and cancelling reads is no longer needed because each is a single short query.
final class StoreReads: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [UUID: DoneSignal] = [:]

    func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let id = UUID()
        let done = DoneSignal()
        lock.withLock { running[id] = done }
        let value = await offMain { () -> T in defer { done.signal() }; return work() }
        lock.withLock { running[id] = nil }
        return value
    }

    func waitForRunning() async {
        let all = lock.withLock { Array(running.values) }
        for read in all { await read.wait() }
    }
}

/// Lets any number of waiters resume once, after `signal`.
final class DoneSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            done = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in toResume { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let finished = lock.withLock { () -> Bool in
                if done { return true }
                waiters.append(continuation)
                return false
            }
            if finished { continuation.resume() }
        }
    }
}

/// An app in the Forget sheet: its bundle identifier decides, its name is only a label.
struct ForgetAppChoice: Equatable, Identifiable {
    let bundleID: String
    let name: String
    /// The name, with the bundle identifier added when another app has the same name.
    let label: String
    var id: String { bundleID }

    /// Sorted once, with names that repeat counted once.
    static func choices(from seen: [SeenApp]) -> [ForgetAppChoice] {
        var counts: [String: Int] = [:]
        for app in seen { counts[app.name.lowercased(), default: 0] += 1 }
        return seen
            .sorted { ($0.name.localizedLowercase, $0.bundleID) < ($1.name.localizedLowercase, $1.bundleID) }
            .map { app in
                let name = app.name.isEmpty ? app.bundleID : app.name
                let shared = (counts[app.name.lowercased()] ?? 0) > 1
                return ForgetAppChoice(bundleID: app.bundleID, name: name, label: shared ? "\(name) · \(app.bundleID)" : name)
            }
    }
}
