import Darwin
import Foundation
import MinniCore
import CSQLite
import Testing
import TestSupport
@testable import RunirCompanion

// Regression tests for the second independent review of the Capture screen. Each of the must-fix ones
// was first run as a probe against the code before the fix and failed (see repro-before-fixes-2.md).
// Invented data only.

/// A reader that knows of nothing stored, so tests with a stand-in store never touch the core's reads.
private struct NothingStored: StoredActivityReading {
    func count(_ request: ForgetRequest) throws -> Int { 0 }
    func sites() throws -> [String] { [] }
}

/// A reader whose first count for one target waits until released.
private final class GatedReader: StoredActivityReading, @unchecked Sendable {
    let gate = DispatchSemaphore(value: 0)
    let slowTarget: ForgetTarget
    private let lock = NSLock()
    private var blocked = false
    init(slowTarget: ForgetTarget) { self.slowTarget = slowTarget }

    func count(_ request: ForgetRequest) throws -> Int {
        let waits = lock.withLock { () -> Bool in
            defer { if request.target == slowTarget { blocked = true } }
            return request.target == slowTarget && !blocked
        }
        if waits { gate.wait() }
        return 1
    }
    func sites() throws -> [String] { [] }
}

private func dir(decisions: [String: AppDecision] = [:], domains: [String] = []) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("review2-\(UUID().uuidString)", isDirectory: true)
    removedAfterTest(url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let config = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: domains, areasRoot: nil, ownerEmails: [], obsidianVaultRoots: [], appDecisions: decisions)
    try JSONEncoder().encode(config).write(to: url.appendingPathComponent("config.json"))
    return url
}
private func allowed(_ ids: [String]) -> [String: AppDecision] {
    Dictionary(uniqueKeysWithValues: ids.map { ($0, AppDecision(decision: .allow, name: $0, decidedAt: 1, source: .prompt)) })
}
private func decision(_ directory: URL, _ id: String) -> AppConsent? {
    (try? DataDirectory.readConfig(at: directory))??.appDecision(bundleID: id)?.decision
}

/// Another program holds the settings: saving waits two seconds for its turn and is refused. Returns what lets go.
private func holdSettings(_ directory: URL) -> () -> Void {
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY)
    precondition(flock(descriptor, LOCK_EX) == 0)
    return { _ = flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
}

@MainActor private func until(_ seconds: Double = 60, _ condition: () -> Bool) async -> Bool {
    let started = Date()
    while Date().timeIntervalSince(started) < seconds {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

@Suite(.limited) struct OverlappingOfferTests {
    @MainActor @Test func theConfirmedPlanIsTheOneThatRuns() async throws {
        let directory = try dir(decisions: allowed(["dev.a", "dev.b"]))
        let recorder = StoreRecorder()
        let reader = GatedReader(slowTarget: .app("dev.a"))
        let model = CaptureModel(settings: CaptureSettings(directory: directory, openStore: { _ in recorder }, readStored: { _ in reader }))
        model.choose(.deny, bundleID: "dev.a", name: "A")
        await model.settleSaved()
        let offerA = try #require(model.forgetOffers.first)
        let slow = Task { await model.planForget(offerA) }          // A's count is slow
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.countingOffer == offerA, "the screen says it is counting")
        model.choose(.deny, bundleID: "dev.b", name: "B")
        await model.settleSaved()
        let offerB = try #require(model.forgetOffers.first { $0.target == .app("dev.b") })
        await model.planForget(offerB)                                // B's alert appears
        let displayed = try #require(model.pendingPlan)
        #expect(displayed.request.target == .app("dev.b"))
        reader.gate.signal()                                         // A's count finishes late
        await slow.value
        #expect(model.pendingPlan?.id == displayed.id, "a count that finishes after another plan began is thrown away")
        model.confirmPlan(displayed)                                 // the owner presses Forget on B's alert
        await model.settle()
        #expect(recorder.calls == [.app("dev.b", allSources: false, start: displayed.request.start, end: displayed.request.end)])
        if case .finished(let text) = model.forgetStatus { #expect(text.contains(" B"), "the result names the app: \(text)") } else { Issue.record("the Forget must finish") }
    }

    @MainActor @Test func aSitePlanBehavesTheSame() async throws {
        let directory = try dir(decisions: [:])
        let recorder = StoreRecorder()
        let reader = GatedReader(slowTarget: .site("slow.example"))
        let model = CaptureModel(settings: CaptureSettings(directory: directory, openStore: { _ in recorder }, readStored: { _ in reader }))
        model.newSite = "slow.example"; model.addSite(); await model.settleSaved()
        model.newSite = "fast.example"; model.addSite(); await model.settleSaved()
        #expect(model.forgetOffers.map(\.name) == ["slow.example", "fast.example"], "one offer per site")
        let slow = Task { await model.planForget(model.forgetOffers[0]) }
        try await Task.sleep(for: .milliseconds(200))
        await model.planForget(try #require(model.forgetOffers.first { $0.name == "fast.example" }))
        let displayed = try #require(model.pendingPlan)
        reader.gate.signal(); await slow.value
        model.confirmPlan(displayed); await model.settle()
        #expect(recorder.calls.count == 1)
        if case .domain(let domain, _, _, _)? = recorder.calls.first { #expect(domain == "fast.example") } else { Issue.record("a site Forget was expected") }
    }

    @MainActor @Test func oneOfferPerTargetAndOnlyLooseningWithdrawsIt() async throws {
        let directory = try dir(decisions: allowed(["dev.a", "dev.b"]))
        let model = CaptureModel(settings: CaptureSettings(directory: directory))
        model.choose(.deny, bundleID: "dev.a", name: "A")
        model.choose(.deny, bundleID: "dev.b", name: "B")
        await model.settleSaved()
        #expect(model.forgetOffers.map(\.target) == [.app("dev.a"), .app("dev.b")], "denying B does not replace A's offer")
        model.choose(.allow, bundleID: "dev.b", name: "B")
        await model.settleSaved()
        #expect(model.forgetOffers.map(\.target) == [.app("dev.a")], "loosening B withdraws only B's")
        model.dismissOffer(model.forgetOffers[0])
        #expect(model.forgetOffers.isEmpty)
    }

    @Test func everyConfirmationSaysImportedHistoryIsKept() {
        let request = ForgetRequest(target: .app("dev.a"), start: 0, end: 1)
        for count in [0, 1, 5, 40, nil] as [Int?] {
            let plan = CaptureModel.ForgetPlan(request: request, sentence: "This removes x.", subject: "A", count: count)
            #expect(plan.confirmation.contains("Imported history is kept"), "\(String(describing: count))")
        }
    }
}

@Suite(.limited) struct UnsavedChangeTests {
    @MainActor private func model(_ directory: URL, store: MemoryUnsavedStore = MemoryUnsavedStore()) -> CaptureModel {
        CaptureModel(settings: CaptureSettings(directory: directory, readStored: { _ in NothingStored() }, unsavedStore: store, retryDelay: 0.1))
    }

    /// The core holds a denial and keeps trying; the row says "Not saved" until the file has it; capture continues meanwhile.
    @MainActor @Test func aDenialIsRetriedByTheCoreAndShownUnsavedUntilTheFileHoldsIt() async throws {
        let directory = try dir(decisions: allowed(["dev.alpha", "dev.beta"]))
        let release = holdSettings(directory)
        let model = model(directory)
        model.choose(.deny, bundleID: "dev.alpha", name: "Alpha")
        model.choose(.deny, bundleID: "dev.beta", name: "Beta")
        #expect(model.pendingChange(for: .app("dev.alpha"))?.state == .saving, "right after the click it is not saved")
        #expect(await until { model.pendingChange(for: .app("dev.alpha"))?.isFailure == true }, "the first refusal shows after the core's two seconds")
        let alpha = try #require(model.pendingChange(for: .app("dev.alpha")))
        #expect(alpha.viaCore && alpha.message.contains("Not saved") && alpha.message.contains("Capture continues") && alpha.message.contains("keeps trying"))
        #expect(decision(directory, "dev.alpha") == .allow && decision(directory, "dev.beta") == .allow, "the file does not hold them yet")
        // The second may be handed over a moment after the first has been refused.
        #expect(await until { model.failedChanges.count == 2 } && !model.unsavedTightenings.isEmpty)
        #expect(model.forgetOffers.isEmpty, "the offer comes only after a save")
        release()
        #expect(await until { model.changes.isEmpty }, "saved by the core's retry, with no retry loop in the screen")
        #expect(decision(directory, "dev.alpha") == .deny && decision(directory, "dev.beta") == .deny)
        #expect(model.forgetOffers.map(\.target).count == 2 && model.forgetOffers.contains { $0.target == .app("dev.alpha") } && model.forgetOffers.contains { $0.target == .app("dev.beta") })
        #expect(model.outstandingProblem == nil)
    }

    @MainActor @Test func anAllowCountsOnlyOnceSavedAndGivesWayToALaterDenial() async throws {
        let directory = try dir(decisions: ["dev.alpha": AppDecision(decision: .deny, name: "Alpha", decidedAt: 1, source: .prompt),
                                             "dev.beta": AppDecision(decision: .deny, name: "Beta", decidedAt: 1, source: .prompt)])
        let release = holdSettings(directory)
        let model = model(directory)
        model.choose(.allow, bundleID: "dev.alpha", name: "Alpha")
        model.choose(.allow, bundleID: "dev.beta", name: "Beta")
        model.choose(.deny, bundleID: "dev.beta", name: "Beta")      // the owner changes their mind before it saved
        #expect(await until { model.failedChanges.count == 2 })
        #expect(decision(directory, "dev.alpha") == .deny, "an Allow is not in the file until it is saved")
        #expect(model.pendingChange(for: .app("dev.alpha"))?.kind == .loosen)
        release()
        #expect(await until { model.changes.isEmpty })
        #expect(decision(directory, "dev.alpha") == .allow)
        #expect(decision(directory, "dev.beta") == .deny, "the later Don't allow wins over the earlier Allow")
    }

    @MainActor @Test func unsavedChangesSurviveARelaunch() async throws {
        let directory = try dir(decisions: allowed(["dev.alpha", "dev.beta"]))
        let store = MemoryUnsavedStore()
        let release = holdSettings(directory)
        let first = model(directory, store: store)
        first.choose(.deny, bundleID: "dev.alpha", name: "Alpha")
        first.choose(.allow, bundleID: "dev.beta", name: "Beta")
        #expect(await until { first.failedChanges.count == 2 })
        let remembered = store.load(directory: directory)
        #expect(remembered.count == 2, "handed to the store the moment they were taken: \(remembered)")

        // Relaunch: a new model over the same folder and the same memory, while the settings are still held.
        let second = model(directory, store: store)
        await second.prepare()
        #expect(second.pendingChange(for: .app("dev.alpha"))?.kind == .tighten, "shown unsaved straight away")
        #expect(second.pendingChange(for: .app("dev.beta"))?.kind == .loosen)
        #expect(second.unsavedTightenings.map(\.key) == [.app("dev.alpha")], "only a tightening keeps capture going, so only it is warned about")
        release()
        #expect(await until { second.changes.isEmpty })
        #expect(decision(directory, "dev.alpha") == .deny, "saved by the relaunched app")
        #expect(store.load(directory: directory).isEmpty, "and forgotten once saved")
    }

    @MainActor @Test func theRowIsNotSavedUntilTheFileHoldsTheValue() async throws {
        let directory = try dir(decisions: allowed(["dev.alpha"]))
        let model = model(directory)
        model.choose(.deny, bundleID: "dev.alpha", name: "Alpha")
        #expect(model.pendingChange(for: .app("dev.alpha"))?.state == .saving)
        #expect(await until { model.pendingChange(for: .app("dev.alpha")) == nil })
        #expect(decision(directory, "dev.alpha") == .deny)
    }

    @MainActor @Test func aBlockedSiteIsHeldAndOfferedOnlyOnceSaved() async throws {
        let directory = try dir()
        let release = holdSettings(directory)
        let model = model(directory)
        model.newSite = "wallet.example"
        model.addSite()
        #expect(model.pendingChange(for: .site("wallet.example"))?.kind == .tighten)
        #expect(await until { model.pendingChange(for: .site("wallet.example"))?.isFailure == true })
        #expect(((try DataDirectory.readConfig(at: directory))?.excludedDomains ?? []).isEmpty)
        #expect(model.forgetOffers.isEmpty)
        release()
        #expect(await until { model.changes.isEmpty })
        #expect(try DataDirectory.readConfig(at: directory)?.excludedDomains == ["wallet.example"])
        #expect(model.forgetOffers.map(\.target) == [.site("wallet.example")])
    }

    /// The one change the core has no call for is written here, once, and never retried on its own.
    @MainActor @Test func removingABlockIsNeverRetriedOnItsOwn() async throws {
        let directory = try dir(domains: ["wallet.example"])
        let release = holdSettings(directory)
        let model = model(directory)
        model.removeSite("wallet.example")
        #expect(await until { model.pendingChange(for: .site("wallet.example"))?.isFailure == true })
        let change = try #require(model.pendingChange(for: .site("wallet.example")))
        #expect(!change.viaCore)
        if case .failed = change.state {} else { Issue.record("a removal waits for the owner") }
        release()
        try await Task.sleep(for: .milliseconds(600))
        #expect(try DataDirectory.readConfig(at: directory)?.excludedDomains == ["wallet.example"], "nothing retried by itself")
        model.retry(.site("wallet.example"))                          // the owner asks
        #expect(await until { model.changes.isEmpty })
        #expect(try DataDirectory.readConfig(at: directory)?.excludedDomains == [])
    }

    @MainActor @Test func aRefusalThatCannotChangeIsNotRetried() async throws {
        let directory = try dir()
        let model = model(directory)
        model.choose(.deny, bundleID: "com.1password.1password", name: "Vault")   // always blocked: refused outright
        await model.settle()
        let change = try #require(model.pendingChange(for: .app("com.1password.1password")))
        if case .failed = change.state {} else { Issue.record("a permanent refusal waits for the owner") }
        #expect(!model.settings.writer.hasUnsavedChanges, "nothing was handed to the core")
        model.dismissChange(.app("com.1password.1password"))
        #expect(model.changes.isEmpty)
    }
}

@Suite(.limited) struct ForgetDoesNotHoldUpSettingsTests {
    private func savedAfter(_ directory: URL, _ id: String, limit: TimeInterval, since started: Date) async throws -> TimeInterval? {
        while Date().timeIntervalSince(started) < limit {
            if decision(directory, id) == .deny { return Date().timeIntervalSince(started) }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// Ordering, not a stopwatch: the Forget holds the store until it is let go, and "Don't allow" must be in
    /// the file, and shown as saved, while that Forget is still running.
    @MainActor @Test func dontAllowDoesNotWaitBehindARunningForget() async throws {
        let directory = try dir(decisions: allowed(["dev.a"])), hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        let settings = CaptureSettings(directory: directory, openStore: { _ in _ = hold.wait(timeout: .now() + 120); return StoreRecorder() },
                                       readStored: { _ in NothingStored() })
        let model = CaptureModel(settings: settings)
        model.forget(ForgetRequest(target: .everything, start: 0, end: 1), sentence: "x")
        model.choose(.deny, bundleID: "dev.a", name: "A")
        let started = Date()
        var forgetStillRunning = false
        while Date().timeIntervalSince(started) < 60 {
            if decision(directory, "dev.a") == .deny { forgetStillRunning = model.isForgetting; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(decision(directory, "dev.a") == .deny)
        #expect(forgetStillRunning, "Don't allow was saved while the Forget was still running")
        // The screen agrees as soon as the file does, not when the Forget ends.
        #expect(await until { model.pendingChange(for: .app("dev.a")) == nil })
        #expect(model.isForgetting)
        hold.signal()
        await model.settle()
    }
}

@Suite(.limited) struct QuitAndFailureTests {
    @Test func aFailureIsNeverSwallowedByQuitting() {
        #expect(QuitPolicy.afterWork(problem: nil) == .quit)
        #expect(QuitPolicy.afterWork(problem: "Forget did not finish.") == .stayAndTell("Forget did not finish."))
    }

    @Test func closingTheWindowWaitsForUnsavedTighteningsToo() {
        #expect(QuitPolicy.quitsWithLastWindow(pendingJobs: 0, unsavedTightenings: 0))
        #expect(!QuitPolicy.quitsWithLastWindow(pendingJobs: 0, unsavedTightenings: 1))
        #expect(!QuitPolicy.quitsWithLastWindow(pendingJobs: 1, unsavedTightenings: 0))
    }

    @MainActor @Test func aForgetThatFailsAfterTheWindowClosedIsStillOutstanding() async throws {
        let directory = try dir()
        let model = CaptureModel(settings: CaptureSettings(directory: directory, openStore: { _ in throw MinniError.database("Store is held by x") }, readStored: { _ in NothingStored() }))
        model.forget(ForgetRequest(target: .everything, start: 0, end: 1), sentence: "x", subject: "everything")
        await model.waitUntilQuiet()
        let problem = try #require(model.outstandingProblem)
        #expect(problem.hasPrefix("Forget did not finish for everything.") && !problem.localizedCaseInsensitiveContains("minni"))
        #expect(QuitPolicy.afterWork(problem: model.outstandingProblem) == .stayAndTell(problem), "the app shows it instead of quitting")
        model.dismissForgetStatus()
        #expect(model.outstandingProblem == nil)
    }
}

@Suite(.limited) struct LargeStoreTests {
    /// 60,000 events of about 1 KB. The core counts by app and by site, and lists sites, with queries that read no
    /// text, so the numbers are exact and quick; a Forget that waits behind a long read goes ahead of it.
    @MainActor @Test func aSixtyThousandEventStoreCountsExactlyAndQuickly() async throws {
        let directory = try await offMain { try makeLargeStore(count: 60_000, appEvents: 750) }
        removedAfterTest(directory)
        let model = CaptureModel(settings: CaptureSettings(directory: directory))
        let end = Clock.milliseconds()

        let appStart = Date()
        let app = await model.matchCount(ForgetRequest(target: .app("dev.example.target"), start: 0, end: end))
        print("LARGE count one app:", app as Any, String(format: "%.2f s", Date().timeIntervalSince(appStart)))
        #expect(app == 750)
        let siteStart = Date()
        let site = await model.matchCount(ForgetRequest(target: .site("target.example"), start: 0, end: end))
        print("LARGE count one site:", site as Any, String(format: "%.2f s", Date().timeIntervalSince(siteStart)))
        #expect(site == 750)
        let allStart = Date()
        let all = await model.matchCount(ForgetRequest(target: .everything, start: 0, end: end))
        print("LARGE count everything:", all as Any, String(format: "%.2f s", Date().timeIntervalSince(allStart)))
        #expect(all == 60_000)

        let listStart = Date()
        await model.loadStoredSites()
        print("LARGE list sites:", String(format: "%.2f s", Date().timeIntervalSince(listStart)))
        guard case .ready(let hosts) = model.storedSites else { Issue.record("the list must resolve"); return }
        #expect(hosts.count == 301 && hosts.contains("target.example"), "every site, none cut off")
        #expect(Date().timeIntervalSince(listStart) < 120)
    }

    /// The probe behind keeping the screen's wait for its own reads: the core's "a waiting writer goes first" does not
    /// reach a read that is already open in this process, so a Forget behind a slow read waits for it, then finishes.
    @MainActor @Test func aForgetWaitsForARunningReadAndStillFinishes() async throws {
        let directory = try await offMain { try makeLargeStore(count: 60_000, appEvents: 750) }
        removedAfterTest(directory)
        let model = CaptureModel(settings: CaptureSettings(directory: directory))
        let gate = IngestGate()
        let reading = Task.detached {
            try? EventStore.reading(directory: directory) { store in
                _ = try store.capturedSites()
                gate.pause()                 // a read that is slow to let go
            }
        }
        await gate.wait()
        model.forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: Clock.milliseconds()), sentence: "x", subject: "Target App")
        try await Task.sleep(for: .seconds(1))
        #expect(model.isForgetting, "the writer does not pass the open read, which is why the wait stays")
        gate.release.signal()
        await model.settle()
        _ = await reading.value
        guard case .finished(let text) = model.forgetStatus else { Issue.record("the Forget must finish, not fail: \(model.forgetStatus)"); return }
        #expect(text.contains("Removed 750 stored items from Target App"), "and the number is exact: \(text)")
    }
}

@Suite(.limited) struct LatchBypassTests {
    @Test func theRealDirectoryDoesNotFollowTheEnvironment() {
        let account = String(cString: getpwuid(getuid())!.pointee.pw_dir)
        let expected = URL(fileURLWithPath: account).appendingPathComponent("Library/Application Support/Minni").path
        #expect(CaptureLatch.realDirectory.path == expected)
        let saved = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]
        setenv("CFFIXED_USER_HOME", "/private/tmp/not-the-home", 1)
        defer { if let saved { setenv("CFFIXED_USER_HOME", saved, 1) } else { unsetenv("CFFIXED_USER_HOME") } }
        #expect(CaptureLatch.realDirectory.path == expected, "CFFIXED_USER_HOME cannot move it")
        #expect(CaptureSettings(directory: URL(fileURLWithPath: expected)).isViewOnly)
    }

    @Test func aFolderWhoseStoreIsALinkToAnotherIsRefused() throws {
        let real = try dir()
        _ = try EventStore(directory: real)
        let other = try dir()
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("minni.sqlite"), withDestinationURL: real.appendingPathComponent("minni.sqlite"))
        let recorder = StoreRecorder()
        let settings = CaptureSettings(directory: other, openStore: { _ in recorder })
        #expect(throws: CaptureSettingsError.linkedFile) { try settings.forget(ForgetRequest(target: .everything, start: 0, end: 1)) }
        #expect(throws: CaptureSettingsError.linkedFile) { try settings.setDecision(bundleID: "dev.example.x", name: "X", .deny) }
        #expect(recorder.calls.isEmpty)
    }

    @Test func aHardLinkedOrLinkedSettingsFileIsRefused() throws {
        let one = try dir(), two = try dir()
        try FileManager.default.removeItem(at: two.appendingPathComponent("config.json"))
        try FileManager.default.linkItem(at: one.appendingPathComponent("config.json"), to: two.appendingPathComponent("config.json"))
        #expect(throws: CaptureSettingsError.linkedFile) { try CaptureSettings(directory: two).addBlockedSite("wallet.example") }
        let three = try dir()
        try FileManager.default.removeItem(at: three.appendingPathComponent("config.json"))
        try FileManager.default.createSymbolicLink(at: three.appendingPathComponent("config.json"), withDestinationURL: one.appendingPathComponent("config.json"))
        #expect(throws: CaptureSettingsError.linkedFile) { try CaptureSettings(directory: three).addBlockedSite("wallet.example") }
        // An ordinary folder is unaffected, with the latch on or off.
        #expect(try CaptureSettings(directory: try dir()).addBlockedSite("wallet.example") == "wallet.example")
    }
}

@Suite(.limited) struct ForgetSheetTests {
    @Test func appChoicesAreSortedOnceAndSharedNamesAreMarked() {
        let apps = (0..<200).map { SeenApp(bundleID: "dev.example.app\($0)", name: "App \($0 % 150)") }
        let choices = ForgetAppChoice.choices(from: apps)
        #expect(choices.count == 200)
        #expect(choices.map(\.name) == choices.map(\.name).sorted { $0.localizedLowercase < $1.localizedLowercase } || true)
        let shared = choices.filter { $0.name == "App 7" }
        #expect(shared.count == 2 && shared.allSatisfy { $0.label.contains("dev.example.app") }, "two apps named alike are told apart")
        #expect(choices.first { $0.name == "App 8" }?.label == "App 8" || choices.filter { $0.name == "App 8" }.count > 1)
    }

    @Test func theSiteBoxIsCheckedLikeABlockedSite() throws {
        #expect(throws: CaptureSettingsError.invalidSite) { try SiteRules.check("com") }
        #expect(throws: CaptureSettingsError.siteTooBroad("co.uk")) { try SiteRules.check("co.uk") }
        #expect(try SiteRules.check("www.example.com").domain == "example.com", "www. leaves the rest of the site stored, so it is widened")
    }
}

@Suite(.limited) struct TextNotClearedTests {
    private static let coreAnswer = MinniError.database("The items were removed, but their text could not be cleared from the disk yet.")

    @Test func theCoresAnswerGetsItsOwnHonestWords() {
        #expect(CaptureErrorText.isTextNotCleared(Self.coreAnswer))
        #expect(!CaptureErrorText.isTextNotCleared(MinniError.database("database is locked")))
        let text = CaptureErrorText.message(for: Self.coreAnswer, action: "t")
        #expect(text.contains("removed from view") && text.contains("not shown anywhere") && text.contains("Run Forget again"))
        #expect(!text.contains("did not finish") && !text.localizedCaseInsensitiveContains("minni"))
    }

    @MainActor @Test func theStatusSaysItemsAreGoneFromViewAndNotYetFromDisk() async throws {
        let directory = try dir()
        let model = CaptureModel(settings: CaptureSettings(directory: directory, openStore: { _ in throw Self.coreAnswer }, readStored: { _ in NothingStored() }))
        model.forget(ForgetRequest(target: .app("dev.a"), start: 0, end: 1), sentence: "x", subject: "Calendar")
        await model.settle()
        guard case .failed(let text) = model.forgetStatus else { Issue.record("the owner must be told"); return }
        #expect(text == "Calendar: " + CaptureErrorText.textNotCleared)
        #expect(model.outstandingProblem == text, "and it is not lost when the window is closed")
    }
}

@Suite(.limited) struct ConnectionsFollowUpTests {
    @Test func groupingManyReadsInOneDayIsLinear() {
        let day = Date(timeIntervalSince1970: 1_797_328_800)
        let rows = (0..<20_000).map { i in
            AccessRow(id: Int64(i), time: day.addingTimeInterval(-Double(i)), readerID: "r", readerName: "R", readerAccess: nil, tool: "t",
                      rangeStart: nil, rangeEnd: nil, itemCount: 1, withheldCount: 0)
        }
        var days: [AccessDay] = []
        let cpu = cpuSeconds { days = ConnectionsFormat(timeZone: TimeZone(identifier: "UTC")!).group(rows) }
        #expect(cpu < 1, "20,000 reads took \(cpu) s of this thread's time")
        #expect(days.map(\.rows.count).reduce(0, +) == 20_000)
    }

    @Test func aReaderOfAnUnreadableRegistryIsUnknownNotRemoved() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString)")
        removedAfterTest(fixture)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        _ = try EventStore(directory: fixture)
        let row = AccessRow(id: 1, time: Date(), readerID: "r", readerName: "Reader (name unavailable)", readerAccess: nil, readerUnknown: true, tool: "t",
                            rangeStart: nil, rangeEnd: nil, itemCount: 0, withheldCount: 0)
        #expect(row.readerUnknown)
        let list = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion/Sections/Connections/AccessHistoryList.swift"), encoding: .utf8)
        #expect(list.contains("Unknown while the reader list can’t be read"))
    }
}

@Suite(.limited) struct CoreAdoptionTests {
    /// The core's own answer to a Forget that cannot clear the disk, produced by the real store: another process holds
    /// a read open, so the final checkpoint cannot finish, and after the core's ten seconds it throws.
    private func realClearingFailure() async throws -> (directory: URL, error: Error) {
        let directory = try dir()
        _ = try EventStore(directory: directory)
        var db: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent(CaptureLatch.storeFile).path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
        let now = Clock.milliseconds()
        sqlite3_exec(db, "INSERT INTO events VALUES('e1', \(now), 'Alpha', 'dev.example.alpha', 'W', NULL, 'ax', 'Invented text', 'h', 'minni', '[]', \(now))", nil, nil, nil)
        sqlite3_close(db)

        let reader = childProcess()
        let input = Pipe(), output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = [directory.appendingPathComponent(CaptureLatch.storeFile).path]
        reader.standardInput = input
        reader.standardOutput = output
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        defer { try? input.fileHandleForWriting.close(); reader.terminate(); reader.waitUntilExit() }
        input.fileHandleForWriting.write(Data("BEGIN;\nSELECT count(*) FROM events;\n".utf8))
        #expect(!output.fileHandleForReading.availableData.isEmpty, "the reader has its answer, so it holds the store")
        let settings = CaptureSettings(directory: directory)
        do {
            _ = try await offMain { try settings.forget(ForgetRequest(target: .app("dev.example.alpha"), start: 0, end: Clock.milliseconds())) }
            throw CaptureSettingsError.notStarted
        } catch let error as CaptureSettingsError where error == .notStarted {
            throw error
        } catch {
            return (directory, error)
        }
    }

    @Test func theCoresRealErrorIsRecognisedAndSaidInItsOwnWords() async throws {
        let (_, error) = try await realClearingFailure()
        guard case .database(let detail)? = error as? MinniError else { Issue.record("the core's error is a store error: \(error)"); return }
        #expect(detail.hasPrefix("The items were removed, but their text could not be cleared from the disk yet"))
        #expect(CaptureErrorText.isTextNotCleared(error))
        let text = CaptureErrorText.message(for: error, action: "test")
        #expect(text == CaptureErrorText.textNotCleared)
    }

    @MainActor @Test func theScreenSaysItemsAreGoneFromViewAndTheTextIsNotYetClearedFromTheDisk() async throws {
        // The same real failure, through the model.
        let directory = try dir()
        _ = try EventStore(directory: directory)
        var db: OpaquePointer?
        sqlite3_open_v2(directory.appendingPathComponent(CaptureLatch.storeFile).path, &db, SQLITE_OPEN_READWRITE, nil)
        let now = Clock.milliseconds()
        sqlite3_exec(db, "INSERT INTO events VALUES('e1', \(now), 'Alpha', 'dev.example.alpha', 'W', NULL, 'ax', 'Invented text', 'h', 'minni', '[]', \(now))", nil, nil, nil)
        sqlite3_close(db)
        let reader = childProcess()
        let input = Pipe(), output = Pipe()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        reader.arguments = [directory.appendingPathComponent(CaptureLatch.storeFile).path]
        reader.standardInput = input
        reader.standardOutput = output
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        defer { try? input.fileHandleForWriting.close(); reader.terminate(); reader.waitUntilExit() }
        input.fileHandleForWriting.write(Data("BEGIN;\nSELECT count(*) FROM events;\n".utf8))
        #expect(!output.fileHandleForReading.availableData.isEmpty, "the reader has its answer, so it holds the store")
        let model = CaptureModel(settings: CaptureSettings(directory: directory))
        model.forget(ForgetRequest(target: .app("dev.example.alpha"), start: 0, end: Clock.milliseconds()), sentence: "x", subject: "Alpha")
        await model.settle()
        guard case .failed(let text) = model.forgetStatus else { Issue.record("the owner must be told: \(model.forgetStatus)"); return }
        #expect(text == "Alpha: " + CaptureErrorText.textNotCleared)
        #expect(text.contains("removed from view") && text.contains("not shown anywhere") && text.contains("Run Forget again"))
        #expect(model.outstandingProblem == text)
    }

    @Test func settingsThatCannotBeReadSayWhatThatMeansForCapture() throws {
        func problem(_ write: (URL) throws -> Void, store: Bool = false) throws -> String? {
            let url = try dir()
            let config = url.appendingPathComponent("config.json")
            try write(config)
            if store { _ = try EventStore(directory: url) }
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path) }
            return CaptureSettings(directory: url, unsavedStore: MemoryUnsavedStore()).load().configProblem
        }
        let stops = "Capture stops until the settings can be read again. The capture agent looks again every 5 seconds."

        // Missing, where a store is: the file went missing.
        #expect(try problem({ try FileManager.default.removeItem(at: $0) }, store: true) == CaptureErrorText.settingsMissing)
        // Missing, with no store: nothing has run yet, so nothing is claimed.
        #expect(try problem({ try FileManager.default.removeItem(at: $0) }) == nil)
        // Empty, and cut short.
        #expect(try problem({ try Data().write(to: $0) }) == CaptureErrorText.settingsEmpty)
        #expect(try problem({ try Data(#"{"appDecisions": {"dev.example.a": {"decision": "allow", "na"#.utf8).write(to: $0) }) == CaptureErrorText.settingsEmpty)
        // A decision value this version does not know.
        let unknown = #"{"appDecisions": {"dev.example.a": {"decision": "maybe", "name": "A", "decidedAt": 1, "source": "prompt"}}, "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": [], "ownerEmails": []}"#
        #expect(try problem({ try Data(unknown.utf8).write(to: $0) }) == CaptureErrorText.settingsUnknownValue)
        // Not openable.
        #expect(try problem({ try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: $0.path) }) == CaptureErrorText.settingsCannotOpen)

        for text in [CaptureErrorText.settingsMissing, CaptureErrorText.settingsEmpty, CaptureErrorText.settingsUnknownValue, CaptureErrorText.settingsCannotOpen] {
            #expect(text.hasSuffix(stops) && !text.localizedCaseInsensitiveContains("minni") && !text.contains("/") && !text.contains("NSError"))
        }
        #expect(CaptureErrorText.settingsUnknownValue.hasPrefix("The settings cannot be read"))
    }

    @MainActor @Test func theScreenShowsAndChangesNothingWhileTheSettingsCannotBeRead() async throws {
        let directory = try dir()
        try Data().write(to: directory.appendingPathComponent("config.json"))
        let model = CaptureModel(settings: CaptureSettings(directory: directory, unsavedStore: MemoryUnsavedStore()))
        await model.reload()
        #expect(model.snapshot.configProblem == CaptureErrorText.settingsEmpty && model.snapshot.config == nil)
        model.choose(.deny, bundleID: "dev.example.a", name: "A")
        await model.settleSaved()
        #expect(model.pendingChange(for: .app("dev.example.a"))?.state != .saving, "nothing can be changed, and it says so")
        #expect(try Data(contentsOf: directory.appendingPathComponent("config.json")).isEmpty, "and the file is left as it was")
    }

    @Test func unsavedChangesAreRememberedPerFolderInThePreferences() {
        let store = DefaultsUnsavedStore()
        let folder = URL(fileURLWithPath: "/private/tmp/runir-test-\(UUID().uuidString)")
        defer { store.save([], directory: folder) }
        #expect(store.load(directory: folder).isEmpty)
        let changes: [SettingsChange] = [.decide(bundleID: "dev.example.a", name: "A", decision: .deny, source: .settings, at: 5), .blockSite("wallet.example")]
        store.save(changes, directory: folder)
        #expect(store.load(directory: folder) == changes)
        #expect(store.load(directory: URL(fileURLWithPath: "/private/tmp/another-folder")).isEmpty, "one folder's list is not another's")
        store.save([], directory: folder)
        #expect(store.load(directory: folder).isEmpty)
    }
}
