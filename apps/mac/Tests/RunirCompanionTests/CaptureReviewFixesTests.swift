import Foundation
import MinniCore
import CSQLite
import Testing
import TestSupport
@testable import RunirCompanion

/// Regression tests for the must-fix findings of the independent review of the Capture screen.
/// Every test works in its own temporary directory with invented apps, sites and text.

/// A temporary data directory with settings and, optionally, a real store holding invented events.
private final class Directory {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-fix-\(UUID().uuidString)", isDirectory: true)
    private var serial = 0

    init(config: MinniConfig = Directory.config(), store: Bool = false) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try JSONEncoder().encode(config).write(to: url.appendingPathComponent("config.json"))
        if store { _ = try EventStore(directory: url) }   // creates the schema, then lets go
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static func config(decisions: [String: AppDecision] = [:]) -> MinniConfig {
        MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: ["bank.example"], areasRoot: nil,
                    ownerEmails: [], obsidianVaultRoots: [], appDecisions: decisions)
    }

    var settings: CaptureSettings { CaptureSettings(directory: url) }
    var configJSON: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("config.json"))) as? [String: Any]) ?? [:]
    }

    func event(_ app: String, _ bundleID: String, at ms: Int64, url page: String? = nil, source: String = "minni") throws {
        serial += 1
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
        defer { sqlite3_close(db) }
        let address = page.map { "'\($0)'" } ?? "NULL"
        let sql = "INSERT INTO events VALUES('e\(serial)-\(UUID().uuidString)', \(ms), '\(app)', '\(bundleID)', 'Window', \(address), 'ax', 'Invented text \(serial)', 'h\(serial)-\(ms)', '\(source)', '[]', \(ms))"
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
    }

    func count(_ whereClause: String = "1=1") -> Int {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM events WHERE \(whereClause)", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
    }
}

@Suite(.limited) struct QuickChoiceTests {
    @MainActor @Test func twoQuickChoicesOnDifferentAppsKeepBoth() async throws {
        for _ in 0..<40 {
            let directory = try Directory()
            let model = CaptureModel(settings: directory.settings)
            model.choose(.deny, bundleID: "dev.example.one", name: "One")
            model.choose(.deny, bundleID: "dev.example.two", name: "Two")
            await model.settleSaved()
            let choices = try #require(directory.configJSON["appDecisions"] as? [String: Any])
            #expect(Set(choices.keys) == ["dev.example.one", "dev.example.two"], "neither choice may overwrite the other")
        }
    }

    @MainActor @Test func theLastActionOnAnAppWins() async throws {
        for _ in 0..<40 {
            let directory = try Directory()
            let model = CaptureModel(settings: directory.settings)
            model.choose(.allow, bundleID: "dev.example.one", name: "One")
            model.choose(.deny, bundleID: "dev.example.one", name: "One")
            await model.settleSaved()
            let choice = try #require((directory.configJSON["appDecisions"] as? [String: [String: Any]])?["dev.example.one"])
            #expect(choice["decision"] as? String == "deny")
        }
    }

    @MainActor @Test func aChoiceThenAskAgainLeavesNoChoice() async throws {
        let directory = try Directory()
        let model = CaptureModel(settings: directory.settings)
        model.choose(.allow, bundleID: "dev.example.one", name: "One")
        model.askAgain(bundleID: "dev.example.one")
        model.choose(.deny, bundleID: "dev.example.two", name: "Two")
        await model.settleSaved()
        let choices = try #require(directory.configJSON["appDecisions"] as? [String: Any])
        #expect(Set(choices.keys) == ["dev.example.two"])
    }
}

@Suite(.limited) struct BlockedSiteTests {
    private func stored(_ input: String) throws -> String { try SiteRules.check(input).stored }

    @Test func entriesThatCouldNeverMatchAreRefused() {
        for bad in ["paypal", "https:/paypal.com", "http//paypal.com", "com", "*.com", "https", "a b.com", ""] {
            #expect(throws: CaptureSettingsError.invalidSite, "\(bad)") { try SiteRules.check(bad) }
        }
    }

    @Test func publicSuffixesAreRefused() {
        for broad in ["co.uk", "*.co.uk", "https://com.au/", "org.uk"] {
            #expect(throws: CaptureSettingsError.siteTooBroad(broad.replacingOccurrences(of: "*.", with: "").replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "/", with: ""))) { try SiteRules.check(broad) }
        }
    }

    @Test func entriesAreStoredInTheFormTheGateCompares() throws {
        #expect(try stored("xn--bcher-kva.example") == "bücher.example", "the gate compares the decoded name")
        #expect(try stored("bücher.example") == "bücher.example")
        #expect(try stored("https://Bücher.example/x") == "bücher.example")
        #expect(try stored("paypal.com?x=1") == "paypal.com")
        #expect(try stored("paypal.com#a") == "paypal.com")
        #expect(try stored("HTTPS://Pay.Example:8080/a/b") == "pay.example")
        #expect(try stored("*.Shop.Example.") == "*.shop.example")
        #expect(try stored("localhost") == "localhost")
        #expect(try stored("127.0.0.1") == "127.0.0.1")
    }

    @Test func aWwwEntryBlocksTheWholeSite() throws {
        let check = try SiteRules.check("https://www.paypal.com/signin")
        #expect(check.stored == "paypal.com")
        #expect(check.correction?.contains("paypal.com") == true)
        let gate = CaptureGate(config: MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: [check.stored], areasRoot: nil, obsidianVaultRoots: []))
        for page in ["https://paypal.com/", "https://www.paypal.com/", "https://login.paypal.com/x"] {
            #expect(gate.excludedHost(in: WindowMetadata(title: "t", url: page)) != nil, "\(page)")
        }
    }

    @Test func everyAcceptedEntryBlocksItsOwnSite() throws {
        for input in ["paypal.com", "*.pay.example", "https://shop.example/x", "bücher.example", "xn--bcher-kva.example", "www.example.org", "localhost", "10.0.0.1"] {
            let check = try SiteRules.check(input)
            let gate = CaptureGate(config: MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: [check.stored], areasRoot: nil, obsidianVaultRoots: []))
            #expect(gate.excludedHost(in: WindowMetadata(title: "t", url: "https://\(check.domain)/")) == check.domain, "\(input)")
        }
    }

    @Test func theScreenSaysWhatAnEntryBlocks() throws {
        #expect(try SiteRules.check("shop.example").blocks == "Blocks shop.example and every address under it, such as www.shop.example.")
        #expect(SiteRules.describe(entry: "*.bank") == "Blocks every address ending in .bank.", "the owner's deliberate top-level rule keeps working and is described")
        #expect(SiteRules.describe(entry: "*.shop.example") == "Blocks shop.example and every address under it, such as www.shop.example.")
    }

    @Test func theDeliberateTopLevelRuleStillBlocks() {
        let gate = CaptureGate(config: MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: ["*.bank"], areasRoot: nil, obsidianVaultRoots: []))
        #expect(gate.excludedHost(in: WindowMetadata(title: "t", url: "https://my.example.bank/")) != nil)
    }

    @Test func aSavedEntryIsTheCorrectedOne() throws {
        let directory = try Directory()
        #expect(try directory.settings.addBlockedSite("https://www.paypal.com/signin") == "paypal.com")
        #expect(try directory.settings.load().blockedSites == ["bank.example", "paypal.com"])
        #expect(throws: CaptureSettingsError.invalidSite) { try directory.settings.addBlockedSite("https:/paypal.com") }
        #expect(throws: CaptureSettingsError.siteTooBroad("co.uk")) { try directory.settings.addBlockedSite("co.uk") }
    }
}

@Suite(.limited) struct ForgetByBundleTests {
    private let day: Int64 = 86_400_000
    private var now: Int64 { Clock.milliseconds() }

    @Test func forgettingAnAppRemovesThatAppsDataAndNobodyElses() throws {
        let directory = try Directory(store: true)
        // Two different apps share the name "Code"; one of them also has older events under "Visual Code".
        try directory.event("Code", "dev.example.alpha", at: now - 10_000)
        try directory.event("Visual Code", "dev.example.alpha", at: now - 5 * day)
        try directory.event("Code", "dev.example.beta", at: now - 20_000)
        try directory.event("Notes", "dev.example.gamma", at: now - 30_000)

        let result = try directory.settings.forget(ForgetRequest(target: .app("dev.example.alpha"), start: 0, end: now))
        #expect(result.removed == 2)
        #expect(directory.count("bundle_id='dev.example.alpha'") == 0, "all of this app's events, under any name")
        #expect(directory.count("bundle_id='dev.example.beta'") == 1, "the other app named Code is untouched")
        #expect(directory.count("bundle_id='dev.example.gamma'") == 1)
    }

    @Test func importedHistoryIsKept() throws {
        let directory = try Directory(store: true)
        try directory.event("Code", "dev.example.alpha", at: now - 10_000)
        try directory.event("Code", "dev.example.alpha", at: now - 20_000, source: "pieces-import")
        try directory.settings.forget(ForgetRequest(target: .app("dev.example.alpha"), start: 0, end: now))
        #expect(directory.count("source='pieces-import'") == 1)
    }

    @Test func forgettingASiteRemovesItsSubdomainsOnly() throws {
        let directory = try Directory(store: true)
        try directory.event("Browser", "dev.example.browser", at: now - 1_000, url: "https://shop.example/a")
        try directory.event("Browser", "dev.example.browser", at: now - 2_000, url: "https://pay.shop.example/b")
        try directory.event("Browser", "dev.example.browser", at: now - 3_000, url: "https://notshop.example/c")
        let result = try directory.settings.forget(ForgetRequest(target: .site("shop.example"), start: 0, end: now))
        #expect(result.removed == 2)
        #expect(directory.count("url LIKE 'https://notshop.example/%'") == 1)
    }

    @Test func aRangeLimitsWhatIsRemoved() throws {
        let directory = try Directory(store: true)
        try directory.event("A", "dev.example.a", at: now - 10 * day)
        try directory.event("A", "dev.example.a", at: now - 1_000)
        let result = try directory.settings.forget(ForgetRequest(target: .everything, start: now - day, end: now))
        #expect(result.removed == 1)
        #expect(directory.count() == 1)
    }

    @MainActor @Test func choosingAnAppWithNothingStoredRemovesNothingAndSaysSo() async throws {
        let directory = try Directory(store: true)
        try directory.event("A", "dev.example.a", at: Clock.milliseconds() - 1_000)
        let request = ForgetRequest(target: .app("dev.example.unknown"), start: 0, end: Clock.milliseconds())
        #expect(try directory.settings.forget(request).removed == 0)

        let model = CaptureModel(settings: directory.settings)
        model.forget(request, sentence: "x")
        await model.settleSaved()
        #expect(model.forgetStatus == .finished("Nothing matched, so nothing was removed."), "nothing matched must not read as success")
        #expect(directory.count() == 1)
    }

    @Test func anEmptyTargetIsRefusedByTheTypeItself() throws {
        let directory = try Directory(store: true)
        try directory.event("A", "dev.example.a", at: now - 1_000)
        #expect(throws: CaptureSettingsError.nothingChosen) { try directory.settings.forget(ForgetRequest(target: .app("  "), start: 0, end: now)) }
        #expect(throws: CaptureSettingsError.nothingChosen) { try directory.settings.forget(ForgetRequest(target: .site(""), start: 0, end: now)) }
        #expect(directory.count() == 1)
    }

    @Test func matchCountsAgreeWithWhatForgetRemoves() throws {
        let directory = try Directory(store: true)
        for index in 0..<7 { try directory.event("A", "dev.example.a", at: now - Int64(index) * 1_000, url: "https://shop.example/\(index)") }
        for target in [ForgetTarget.app("dev.example.a"), .site("shop.example"), .everything] {
            let request = ForgetRequest(target: target, start: 0, end: now)
            #expect(directory.settings.matchCount(request) == 7)
        }
        #expect(directory.settings.matchCount(ForgetRequest(target: .site("other.example"), start: 0, end: now)) == 0)
    }
}

@Suite(.limited) struct ForgetChoicesTests {
    @Test func choicesComeFromEverythingStoredNotTheNewest500() throws {
        let directory = try Directory(config: Directory.config(decisions: ["dev.example.old": AppDecision(decision: .allow, name: "Old", decidedAt: 1, source: .prompt)]), store: true)
        let now = Clock.milliseconds()
        try directory.event("Old", "dev.example.old", at: now - 100_000, url: "https://oldsite.example/page")
        for index in 0..<600 { try directory.event("New", "dev.example.new", at: now - Int64(index)) }

        let snapshot = directory.settings.load()
        #expect(Set(snapshot.seenApps.map(\.bundleID)) == ["dev.example.old", "dev.example.new"], "apps come from everything stored")
        #expect(try directory.settings.storedSites() == ["oldsite.example"], "a site with only old activity is still offered")
    }

    @Test func aStoreThatDoesNotExistHasNoSites() throws {
        let directory = try Directory()
        #expect(try directory.settings.storedSites().isEmpty)
        #expect(directory.settings.matchCount(ForgetRequest(target: .everything, start: 0, end: 1)) == 0)
    }
}

@Suite(.limited) struct ForgetRunsWhatWasConfirmedTests {
    @MainActor @Test func theStoreGetsExactlyTheRequestThatWasConfirmed() async throws {
        let recorder = StoreRecorder()
        let directory = try Directory()
        let settings = CaptureSettings(directory: directory.url, openStore: { _ in recorder })
        let model = CaptureModel(settings: settings)
        // A request fixed long ago, as when a confirmation stays open: it must not be re-based on the clock.
        let request = ForgetRequest(target: .app("dev.example.a"), start: 1_000, end: 2_000)
        model.forget(request, sentence: "This removes…")
        await model.settleSaved()
        #expect(recorder.calls == [.app("dev.example.a", allSources: false, start: 1_000, end: 2_000)])
    }

    @MainActor @Test func aForgetShowsProgressAndKeepsTheAppOpenUntilItIsDone() async throws {
        let directory = try Directory()
        let model = CaptureModel(settings: CaptureSettings(directory: directory.url, openStore: { _ in StoreRecorder() }))
        model.forget(ForgetRequest(target: .everything, start: 0, end: 1), sentence: "This removes everything.")
        #expect(model.forgetStatus == .running("This removes everything."))
        #expect(model.isForgetting && model.pendingJobs == 1, "the app waits for this before it quits")
        await model.settleSaved()
        #expect(model.pendingJobs == 0 && !model.isForgetting)
        if case .finished = model.forgetStatus {} else { Issue.record("the outcome stays until it is dismissed") }
        model.dismissForgetStatus()
        #expect(model.forgetStatus == .idle)
    }

    @MainActor @Test func aFailedForgetIsAlwaysShownInPlainWords() async throws {
        let directory = try Directory()
        let model = CaptureModel(settings: CaptureSettings(directory: directory.url, openStore: { _ in
            throw MinniError.database("Store is held by MinniApp or another process")
        }))
        model.forget(ForgetRequest(target: .everything, start: 0, end: 1), sentence: "x")
        await model.settleSaved()
        guard case .failed(let text) = model.forgetStatus else { Issue.record("a failure must be visible"); return }
        #expect(text.hasPrefix("Forget did not finish."))
        #expect(!text.localizedCaseInsensitiveContains("minni"))
        model.dismissForgetStatus()
        #expect(model.forgetStatus == .idle)
    }

    /// The model is the app's, not the page's: the Capture page takes it from the environment, and the
    /// app creates it once.
    @Test func theModelOutlivesTheCapturePage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion")
        let page = try String(contentsOf: root.appendingPathComponent("Sections/CaptureView.swift"), encoding: .utf8)
        let app = try String(contentsOf: root.appendingPathComponent("RunirCompanionApp.swift"), encoding: .utf8)
        #expect(!page.contains("CaptureModel()") && page.contains("@Environment(CaptureModel.self)"))
        // Made once, by the launch, which gives the ordinary `CaptureModel()` unless a test run was asked for.
        let launch = try String(contentsOf: root.appendingPathComponent("TestRunWiring.swift"), encoding: .utf8)
        #expect(app.contains("Launch.captureModel(launch)") && app.contains("applicationShouldTerminate"))
        #expect(launch.contains("case .normal: CaptureModel()"))
    }
}

@Suite(.limited) struct SavingKeepsAbsentKeysAbsentTests {
    /// A settings file that leaves out keys the agent fills in from its environment, such as the
    /// protected vault folders. Writing the companion's own default for such a key would change the
    /// agent's behaviour.
    private static let sparse = """
    {"appDecisions": {}, "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": ["bank.example"], "ownerEmails": []}
    """

    @Test func savingNeverWritesDefaultsForAbsentKeys() throws {
        let directory = try Directory()
        try Data(Self.sparse.utf8).write(to: directory.url.appendingPathComponent("config.json"))
        let before = Set(directory.configJSON.keys)
        try directory.settings.setDecision(bundleID: "dev.example.one", name: "One", .allow)
        try directory.settings.addBlockedSite("wallet.example")
        try directory.settings.removeBlockedSite("bank.example")
        try directory.settings.resetDecision(bundleID: "dev.example.one")
        #expect(Set(directory.configJSON.keys) == before, "no key appeared that the file did not have")
        for absent in ["obsidianVaultRoots", "areasRoot", "snapshotKeep", "strictNonWebOCR"] {
            #expect(directory.configJSON[absent] == nil, "\(absent) stays absent")
        }
        #expect(directory.configJSON["excludedDomains"] as? [String] == ["wallet.example"])
    }

    @Test func aKeyTheChangeDidNotTouchKeepsItsValueExactly() throws {
        let directory = try Directory()
        let raw = #"{"appDecisions": {}, "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": [], "obsidianVaultRoots": ["/invented/vault"], "snapshotKeep": 5, "ownerEmails": ["me@example.test"]}"#
        try Data(raw.utf8).write(to: directory.url.appendingPathComponent("config.json"))
        try directory.settings.setDecision(bundleID: "dev.example.one", name: "One", .deny)
        #expect(directory.configJSON["obsidianVaultRoots"] as? [String] == ["/invented/vault"])
        #expect(directory.configJSON["snapshotKeep"] as? Int == 5)
        #expect(directory.configJSON["ownerEmails"] as? [String] == ["me@example.test"])
    }
}

@Suite(.limited) struct ErrorWordingTests {
    @Test func noInternalNameOrSystemTextReachesTheInterface() {
        let errors: [Error] = [
            MinniError.database("Store is held by MinniApp or another process"),
            MinniError.database("database is locked"),
            MinniError.database("Cannot open SQLite store"),
            MinniError.invalid("something internal"),
            CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: "/Users/someone/Library/Application Support/Minni/config.json"]),
            NSError(domain: "NSPOSIXErrorDomain", code: 13, userInfo: [NSLocalizedDescriptionKey: "Permission denied at /x/Application Support/Minni/config.json"]),
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The given data was not valid JSON at /x/config.json")),
            StoredActivityError.unreadable,
            CaptureSettingsError.viewOnly,
        ]
        for error in errors {
            let text = CaptureErrorText.message(for: error, action: "test")
            for forbidden in ["minni", "NSError", "NSCocoa", "Cocoa", "/", "Application Support", "config.json", "SQLite", "POSIX", "Permission denied"] {
                #expect(!text.localizedCaseInsensitiveContains(forbidden), "“\(text)” contains \(forbidden)")
            }
            #expect(!text.isEmpty)
        }
    }

    @Test func aBusyOrRestoringStoreGetsItsOwnWords() {
        #expect(CaptureErrorText.message(for: MinniError.database("database is locked"), action: "t") == CaptureErrorText.storeBusy)
        #expect(CaptureErrorText.message(for: MinniError.database("Store is held by x"), action: "t") == CaptureErrorText.storeRestoring)
    }

    @Test func unreadableSettingsShowFixedWordsAndNoPath() throws {
        let directory = try Directory()
        try Data("{ not json".utf8).write(to: directory.url.appendingPathComponent("config.json"))
        let snapshot = directory.settings.load()
        #expect(snapshot.configProblem == CaptureErrorText.settingsEmpty, "a file that is not settings at all reads as empty or cut short")
    }
}

@Suite(.limited) struct AskAgainTests {
    @MainActor @Test func anAppResetWithAskAgainStaysInTheWaitingListEvenWithNothingStored() async throws {
        let decision = AppDecision(decision: .allow, name: "One", decidedAt: 1, source: .prompt)
        let directory = try Directory(config: Directory.config(decisions: ["dev.example.one": decision]))
        let model = CaptureModel(settings: directory.settings)
        await model.reload()
        #expect(model.waitingApps().isEmpty)

        model.askAgain(bundleID: "dev.example.one", name: "One")
        await model.settleSaved()
        #expect(model.waitingApps().map(\.bundleID) == ["dev.example.one"], "the reset row stays so it can be chosen again")
        #expect(model.waitingApps(search: "zzz").isEmpty, "and search still filters it")

        model.choose(.deny, bundleID: "dev.example.one", name: "One")
        await model.settleSaved()
        #expect(model.waitingApps().isEmpty, "once chosen it is no longer waiting")
    }
}

@Suite(.limited) struct CoreWriterTests {
    /// Every settings change goes through the core library's `updateConfig`, which takes turns with
    /// other writers (this process or another) and applies each change to the latest file. Writers that
    /// each add their own entry must all survive.
    @Test func concurrentWritersAllKeepTheirChanges() throws {
        let directory = try Directory()
        let settings = directory.settings
        let failures = LockedCounter()
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            do { try settings.update { $0.excludedDomains.append("writer-\(index).example") } }
            catch { failures.increment() }
        }
        #expect(failures.value == 0)
        let saved = (directory.configJSON["excludedDomains"] as? [String]) ?? []
        #expect(Set(saved) == Set(["bank.example"] + (0..<24).map { "writer-\($0).example" }), "no writer's change was lost")
    }

    @Test func aChangeThatThrowsWritesNothing() throws {
        let directory = try Directory()
        let before = directory.configJSON as NSDictionary
        #expect(throws: CaptureSettingsError.alreadyBlocked("bank.example")) { try directory.settings.addBlockedSite("bank.example") }
        #expect(directory.configJSON as NSDictionary == before)
    }

    @Test func aMissingSettingsFileIsNotStartedAndCreatesNothing() throws {
        let directory = try Directory()
        try FileManager.default.removeItem(at: directory.url.appendingPathComponent("config.json"))
        #expect(throws: CaptureSettingsError.notStarted) { try directory.settings.setDecision(bundleID: "dev.example.one", name: "One", .allow) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path).isEmpty)
    }

    @Test func theCoresBusyAnswersAreMappedToPlainWords() {
        for detail in ["Another process is changing the settings; nothing was saved", "The settings kept changing; nothing was saved"] {
            #expect(CaptureErrorText.message(for: MinniError.database(detail), action: "t") == CaptureErrorText.settingsBusy)
        }
        for error: CaptureReadError in [.restoring, .openForWriting, .changedWhileReading, .uncertain("x"), .storeMissing, .database(code: 5)] {
            let text = CaptureErrorText.message(for: error, action: "t")
            #expect(!text.localizedCaseInsensitiveContains("minni") && !text.contains("/") && !text.isEmpty)
        }
    }
}

@Suite(.limited) struct QuitWhileBusyTests {
    @Test func closingTheWindowOnlyQuitsWhenNothingIsRunning() {
        #expect(QuitPolicy.quitsWithLastWindow(pendingJobs: 0))
        #expect(!QuitPolicy.quitsWithLastWindow(pendingJobs: 1))
    }

    @Test func theOwnerIsToldCaptureMayPauseAndTheWindowCanBeClosed() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RunirCompanion/Sections/Capture")
        let bar = try String(contentsOf: root.appendingPathComponent("CaptureStatusBar.swift"), encoding: .utf8)
        let model = try String(contentsOf: root.appendingPathComponent("CaptureModel.swift"), encoding: .utf8)
        #expect(bar.contains("capture of other apps may wait meanwhile") && bar.contains("Closing the window will not stop it"))
        #expect(model.contains("Capture may pause while this runs, longer on a large store"), "the confirmation, shared by the sheet and the offer, says so too")
        for promise in ["moment", "quick", "fast", "shortly", "in a second"] {
            #expect(!bar.localizedCaseInsensitiveContains(promise), "the progress text promises no speed: \(promise)")
        }
    }
}

@Suite(.limited) struct TighteningTests {
    private let now = Clock.milliseconds()

    /// Two apps and two sites with stored activity; the choice and the blocked site apply to one of each.
    private func store() throws -> Directory {
        let directory = try Directory(config: Directory.config(decisions: [
            "dev.example.chess": AppDecision(decision: .allow, name: "Chess Club", decidedAt: 1, source: .prompt),
        ]), store: true)
        for i in 0..<3 {
            try directory.event("Chess Club", "dev.example.chess", at: now - Int64(i) * 1_000 - 10)
            try directory.event("Sketchpad", "dev.example.sketchpad", at: now - Int64(i) * 1_000 - 20)
            try directory.event("Browser", "dev.example.browser", at: now - Int64(i) * 1_000 - 30, url: "https://shop.example/page\(i)")
        }
        try directory.event("Browser", "dev.example.browser", at: now - 40, url: "https://pay.shop.example/x")
        try directory.event("Browser", "dev.example.browser", at: now - 50, url: "https://other.example/x")
        return directory
    }

    @MainActor @Test func tighteningAnAppWithoutTheOptionLeavesWhatIsStored() async throws {
        let directory = try store()
        let before = directory.count()
        let model = CaptureModel(settings: directory.settings)
        model.choose(.deny, bundleID: "dev.example.chess", name: "Chess Club")
        await model.settleSaved()
        #expect(directory.count() == before, "Don't allow removes nothing")
        #expect(directory.count("bundle_id='dev.example.chess'") == 3)
        let offer = try #require(model.forgetOffers.first)
        #expect(offer.title == "Also forget what's already stored from Chess Club")
        #expect(offer.target == .app("dev.example.chess"))
        #expect(CaptureModel.ForgetOffer.rule.contains("stays until you forget it"))
        model.dismissOffer(offer)
        #expect(model.forgetOffers.isEmpty)
        #expect(directory.count() == before, "declining the offer changes nothing")
    }

    @MainActor @Test func tighteningAnAppWithTheOptionForgetsExactlyItsRows() async throws {
        let directory = try store()
        let before = directory.count()
        let model = CaptureModel(settings: directory.settings)
        model.choose(.deny, bundleID: "dev.example.chess", name: "Chess Club")
        await model.settleSaved()
        await model.planForget(try #require(model.forgetOffers.first))
        let plan = try #require(model.pendingPlan)
        #expect(plan.count == 3 && plan.request.target == .app("dev.example.chess"))
        #expect(directory.count() == before, "nothing goes until the owner confirms")
        model.confirmPlan(plan)
        await model.settleSaved()
        #expect(directory.count("bundle_id='dev.example.chess'") == 0)
        #expect(directory.count() == before - 3, "exactly the matching rows")
        #expect(model.forgetStatus == .finished("Removed 3 stored items from Chess Club. Copies already sent to readers can’t be taken back."))
    }

    @MainActor @Test func blockingASiteWithoutTheOptionLeavesWhatIsStored() async throws {
        let directory = try store()
        let before = directory.count()
        let model = CaptureModel(settings: directory.settings)
        model.newSite = "https://www.shop.example/"
        model.addSite()
        await model.settleSaved()
        #expect(directory.count() == before)
        let offer = try #require(model.forgetOffers.first)
        #expect(offer.target == .site("shop.example") && offer.title == "Also forget what's already stored from shop.example")
    }

    @MainActor @Test func blockingASiteWithTheOptionForgetsExactlyItsRows() async throws {
        let directory = try store()
        let before = directory.count()
        let model = CaptureModel(settings: directory.settings)
        model.newSite = "shop.example"
        model.addSite()
        await model.settleSaved()
        await model.planForget(try #require(model.forgetOffers.first))
        let sitePlan = try #require(model.pendingPlan)
        #expect(sitePlan.count == 4, "the site and its subdomain, not other sites")
        model.confirmPlan(sitePlan)
        await model.settleSaved()
        #expect(directory.count() == before - 4)
        #expect(directory.count("url LIKE '%shop.example%'") == 0)
        #expect(directory.count("url LIKE 'https://other.example/%'") == 1)
        #expect(directory.count("bundle_id IN ('dev.example.chess','dev.example.sketchpad')") == 6)
    }

    @MainActor @Test func allowingOrAFailedChangeOffersNothingAndANothingMatchedPlanRemovesNothing() async throws {
        let directory = try store()
        let model = CaptureModel(settings: directory.settings)
        model.choose(.allow, bundleID: "dev.example.chess", name: "Chess Club")
        await model.settleSaved()
        #expect(model.forgetOffers.isEmpty, "loosening is not tightening")

        model.choose(.deny, bundleID: "com.1password.1password", name: "Vault")   // refused: always blocked
        await model.settleSaved()
        #expect(model.forgetOffers.isEmpty && !model.failedChanges.isEmpty, "a refused change is shown, and offers nothing")
        model.dismissChange(.app("com.1password.1password"))

        model.choose(.deny, bundleID: "dev.example.chess", name: "Chess Club")
        await model.settleSaved()
        // Everything for this app is already gone before the owner confirms.
        let offer = try #require(model.forgetOffers.first)
        try directory.settings.forget(ForgetRequest(target: .app("dev.example.chess"), start: 0, end: now + 1_000))
        await model.planForget(offer)
        let emptyPlan = try #require(model.pendingPlan)
        #expect(emptyPlan.count == 0)
        let total = directory.count()
        model.confirmPlan(emptyPlan)
        await model.settleSaved()
        #expect(directory.count() == total && model.forgetStatus == .idle, "a plan that matches nothing is not run")
    }

    @MainActor @Test func theLatchedScreenOffersNoForget() async throws {
        let directory = try store()
        let recorder = StoreRecorder()
        let model = CaptureModel(settings: CaptureSettings(directory: directory.url, openStore: { _ in recorder }, realDirectory: directory.url, latched: true))
        model.choose(.deny, bundleID: "dev.example.chess", name: "Chess Club")
        await model.settleSaved()
        #expect(model.forgetOffers.isEmpty && recorder.calls.isEmpty)
    }
}
