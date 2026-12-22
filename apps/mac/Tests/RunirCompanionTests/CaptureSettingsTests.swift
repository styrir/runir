import Foundation
import MinniCore
import Testing
import TestSupport
@testable import RunirCompanion

/// Every test works in its own temporary directory and with invented apps and sites.
/// None of them can reach the real capture settings or store.
struct Sandbox {
    let directory: URL
    let settings: CaptureSettings
    let recorder: StoreRecorder

    var configURL: URL { directory.appendingPathComponent("config.json") }
    var rawConfig: Data { (try? Data(contentsOf: configURL)) ?? Data() }

    init(config: MinniConfig? = Sandbox.baseConfig(), rawJSON: String? = nil, recorder: StoreRecorder = StoreRecorder()) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("capture-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.recorder = recorder
        let recorder = recorder
        settings = CaptureSettings(directory: directory, openStore: { _ in recorder }, viewStore: { _ in recorder.storeView })
        if let rawJSON {
            try Data(rawJSON.utf8).write(to: configURL)
        } else if let config {
            try JSONEncoder().encode(config).write(to: configURL)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// Settings over this directory with the safety latch on. `real` stands in for the real data
    /// directory; by default it is this directory, so the latch applies.
    func latched(real: URL? = nil) -> CaptureSettings {
        let recorder = recorder
        return CaptureSettings(directory: directory, openStore: { _ in recorder }, viewStore: { _ in recorder.storeView }, realDirectory: real ?? directory, latched: true)
    }

    static func baseConfig(decisions: [String: AppDecision]? = [:]) -> MinniConfig {
        MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: ["bank.example"],
                    areasRoot: nil, ownerEmails: ["owner@example.test"], obsidianVaultRoots: [],
                    appDecisions: decisions)
    }

    func loaded() throws -> MinniConfig { try DataDirectory.loadConfig(at: directory) }
}

/// Stands in for the capture store: answers from fixed data and records every forget call.
final class StoreRecorder: CaptureStoreAccess, @unchecked Sendable {
    enum Call: Equatable {
        case finish
        case range(start: Int64, end: Int64, allSources: Bool)
        case app(String, allSources: Bool, start: Int64?, end: Int64?)
        case domain(String, allSources: Bool, start: Int64?, end: Int64?)
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var last: [String: Int64] = [:]
    var apps: [(bundleID: String, name: String)] = []

    var calls: [Call] { lock.withLock { recorded } }
    /// What the store would say about its apps, for the read path.
    var storeView: CaptureSettings.StoreView {
        CaptureSettings.StoreView(lastCaptured: last, seenApps: apps.map { SeenApp(bundleID: $0.bundleID, name: $0.name) })
    }

    func lastCapturedByApp() throws -> [String: Int64] { last }
    func capturedApps() throws -> [(bundleID: String, name: String)] { apps }
    func recentCaptureChoices(limit: Int) throws -> (apps: [String], domains: [String]) { (apps.map(\.name), []) }
    func tellingWhenRemoved<T>(_ whenRemoved: @escaping (Int) -> Void, _ work: () throws -> T) rethrows -> T { try work() }
    func finishForget(waiting: Bool) throws { lock.withLock { recorded.append(.finish) } }
    func forgetRange(start: Int64, end: Int64, allSources: Bool) throws -> Int {
        lock.withLock { recorded.append(.range(start: start, end: end, allSources: allSources)) }
        return 0
    }
    func forgetApp(_ value: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int {
        lock.withLock { recorded.append(.app(value, allSources: allSources, start: start, end: end)) }
        return 0
    }
    func forgetDomain(_ domain: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int {
        lock.withLock { recorded.append(.domain(domain, allSources: allSources, start: start, end: end)) }
        return 0
    }
}

@Suite(.limited) struct CaptureChoiceTests {
    @Test func aLockedAppCannotBeAllowed() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let before = box.rawConfig
        // A password manager by identifier, by name alone, and the protected notes app.
        for (bundle, name) in [("com.1password.1password", "Vault"), ("dev.example.other", "Bitwarden"), ("md.obsidian", "Notes")] {
            #expect(throws: CaptureSettingsError.locked(name)) {
                try box.settings.setDecision(bundleID: bundle, name: name, .allow)
            }
        }
        #expect(box.rawConfig == before, "a refused choice must not touch the file")
        #expect(try box.loaded().appDecision(bundleID: "com.1password.1password") == nil)
    }

    @Test func anAppExcludedByARuleCannotBeAllowed() throws {
        var config = Sandbox.baseConfig()
        config.excludedApps = ["Sketch Bank"]
        let box = try Sandbox(config: config)
        defer { box.remove() }
        #expect(throws: CaptureSettingsError.excluded("Sketch Bank")) {
            try box.settings.setDecision(bundleID: "dev.example.sketchbank", name: "Sketch Bank", .allow)
        }
    }

    @Test func aChoiceBeforePerAppChoicesStartIsRefused() throws {
        let box = try Sandbox(config: Sandbox.baseConfig(decisions: nil))
        defer { box.remove() }
        #expect(throws: CaptureSettingsError.notStarted) {
            try box.settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        }
    }

    @Test func aChoiceWrittenHereLoadsUnchangedInTheAgentsOwnLoader() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let existing = AppDecision(decision: .allow, name: "Calendar", decidedAt: 1_000, source: .prompt)
        try box.settings.update { $0.appDecisions?["dev.example.calendar"] = existing }

        let before = Clock.milliseconds()
        try box.settings.setDecision(bundleID: "Dev.Example.Sketchpad", name: "Sketchpad", .deny)
        let after = Clock.milliseconds()

        let loaded = try box.loaded()
        let decision = try #require(loaded.appDecision(bundleID: "dev.example.sketchpad"))
        #expect(decision.decision == .deny)
        #expect(decision.name == "Sketchpad")
        #expect(decision.source == .settings)
        #expect((before...after).contains(decision.decidedAt))
        #expect(loaded.appDecisions?["dev.example.sketchpad"] != nil, "keyed by the lowercased bundle identifier")
        #expect(loaded.appDecision(bundleID: "dev.example.calendar") == existing, "other choices are untouched")
        #expect(loaded.excludedDomains == ["bank.example"])
        #expect(loaded.ownerEmails == ["owner@example.test"])

        // The agent's gate agrees: denied apps are not captured.
        let gate = CaptureGate(config: loaded)
        #expect(gate.checkApp(AppIdentity(bundleID: "dev.example.sketchpad", name: "Sketchpad")) == .consentDenied)

        try box.settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        #expect(try box.loaded().appDecision(bundleID: "dev.example.sketchpad")?.decision == .allow)

        try box.settings.resetDecision(bundleID: "dev.example.sketchpad")
        let reset = try box.loaded()
        #expect(reset.appDecision(bundleID: "dev.example.sketchpad") == nil)
        #expect(CaptureGate(config: reset).checkApp(AppIdentity(bundleID: "dev.example.sketchpad", name: "Sketchpad")) == .consentPending)
        #expect(reset.appDecisions != nil, "asking again must not switch per-app choices off")
    }

    @Test func theFileIsWrittenAtMode0600() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: box.configURL.path)
        try box.settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        let mode = try FileManager.default.attributesOfItem(atPath: box.configURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    /// The agent writes its settings with a plain `JSONEncoder` (no sorted keys). Foundation emits object
    /// keys in dictionary order, which is seeded per process and differs between two dictionaries holding
    /// the same keys, so two encodings of the same settings are the same data in a different byte order.
    /// Byte equality therefore tests nothing real; what must hold is that no key or value is lost.
    @Test func settingsWithNothingExtraKeepEveryKeyAndValueTheAgentEncoderWrites() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        let written = box.rawConfig
        let decoded = try JSONDecoder().decode(MinniConfig.self, from: written)

        let onDisk = try #require(try JSONSerialization.jsonObject(with: written) as? NSDictionary)
        let reencoded = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? NSDictionary)
        #expect(onDisk == reencoded, "decoding and encoding again changes no key or value")

        // Not vacuous: the file carries every key the agent's encoder writes for these settings,
        // the new choice is in it, and nothing else is.
        let agentKeys = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Sandbox.baseConfig())) as? NSDictionary)
        #expect(Set(onDisk.allKeys.compactMap { $0 as? String }) == Set(agentKeys.allKeys.compactMap { $0 as? String }))
        let decisions = try #require(onDisk["appDecisions"] as? NSDictionary)
        #expect(decisions.allKeys as? [String] == ["dev.example.sketchpad"])
        let choice = try #require(decisions["dev.example.sketchpad"] as? NSDictionary)
        #expect(Set(choice.allKeys.compactMap { $0 as? String }) == ["decision", "name", "decidedAt", "source"])
        #expect(choice["decision"] as? String == "allow" && choice["name"] as? String == "Sketchpad")
    }
}

@Suite(.limited) struct CaptureSiteTests {
    @Test func addingAndRemovingASiteRoundTrips() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(try box.settings.addBlockedSite("  https://Wallet.Example/accounts?x=1 ") == "wallet.example")
        #expect(try box.settings.addBlockedSite("*.Payments.Example") == "*.payments.example")
        #expect(try box.loaded().excludedDomains == ["bank.example", "wallet.example", "*.payments.example"])

        // What the agent's gate does with the new entries.
        let gate = CaptureGate(config: try box.loaded())
        #expect(gate.excludedHost(in: WindowMetadata(title: "t", url: "https://pay.payments.example/x")) == "pay.payments.example")
        #expect(gate.excludedHost(in: WindowMetadata(title: "t", url: "https://wallet.example/")) == "wallet.example")

        try box.settings.removeBlockedSite("wallet.example")
        #expect(try box.loaded().excludedDomains == ["bank.example", "*.payments.example"])
        try box.settings.removeBlockedSite("*.PAYMENTS.example")
        try box.settings.removeBlockedSite("bank.example")
        #expect(try box.loaded().excludedDomains.isEmpty)
        #expect(try box.loaded().appDecisions != nil, "site edits leave app choices alone")
    }

    @Test func invalidAndDuplicateSitesAreRefused() throws {
        let box = try Sandbox()
        defer { box.remove() }
        for bad in ["", "   ", "not a site", "a..b", "-bad.example", "exa mple.com", "*."] {
            #expect(throws: CaptureSettingsError.invalidSite, "\(bad)") { try box.settings.addBlockedSite(bad) }
        }
        // "bank.example" already blocks its subdomains, so the wildcard form is the same entry.
        #expect(throws: CaptureSettingsError.alreadyBlocked("*.bank.example")) { try box.settings.addBlockedSite("*.bank.example") }
        #expect(throws: CaptureSettingsError.alreadyBlocked("bank.example")) { try box.settings.addBlockedSite("BANK.example") }
        #expect(try box.loaded().excludedDomains == ["bank.example"])
    }
}

@Suite(.limited) struct CaptureUnknownFieldsTests {
    private static let newer = """
    {
      "appDecisions": {
        "dev.example.calendar": {"decision": "allow", "name": "Calendar", "decidedAt": 5, "source": "prompt", "reviewedBy": "later-version"}
      },
      "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": ["bank.example"],
      "ownerEmails": [], "futureSetting": {"mode": "strict", "limits": [1, 2, 3]}, "anotherNewFlag": true
    }
    """

    @Test func fieldsFromANewerAgentSurviveASave() throws {
        let box = try Sandbox(rawJSON: Self.newer)
        defer { box.remove() }

        try box.settings.setDecision(bundleID: "dev.example.sketchpad", name: "Sketchpad", .allow)
        try box.settings.addBlockedSite("wallet.example")

        let object = try #require(try JSONSerialization.jsonObject(with: box.rawConfig) as? [String: Any])
        let future = try #require(object["futureSetting"] as? [String: Any])
        #expect(future["mode"] as? String == "strict")
        #expect(future["limits"] as? [Int] == [1, 2, 3])
        #expect(object["anotherNewFlag"] as? Bool == true)
        let decisions = try #require(object["appDecisions"] as? [String: [String: Any]])
        #expect(decisions["dev.example.calendar"]?["reviewedBy"] as? String == "later-version")
        #expect(decisions["dev.example.sketchpad"]?["source"] as? String == "settings")

        // And the agent's loader still reads it.
        let loaded = try box.loaded()
        #expect(loaded.appDecision(bundleID: "dev.example.sketchpad")?.decision == .allow)
        #expect(loaded.excludedDomains == ["bank.example", "wallet.example"])
    }

    @Test func removedChoicesTakeTheirExtraFieldsWithThem() throws {
        let box = try Sandbox(rawJSON: Self.newer)
        defer { box.remove() }
        try box.settings.resetDecision(bundleID: "dev.example.calendar")
        let object = try #require(try JSONSerialization.jsonObject(with: box.rawConfig) as? [String: Any])
        #expect((object["appDecisions"] as? [String: Any])?.isEmpty == true)
        #expect(object["futureSetting"] != nil)
    }

    /// The agent's own decoder and encoder keep them too, so a save by the agent does not lose them.
    @Test func theAgentsOwnEncoderKeepsThem() throws {
        let decoded = try JSONDecoder().decode(MinniConfig.self, from: Data(Self.newer.utf8))
        let rewritten = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect((rewritten["futureSetting"] as? [String: Any])?["limits"] as? [Int] == [1, 2, 3])
        #expect(rewritten["anotherNewFlag"] as? Bool == true)
        let decisions = try #require(rewritten["appDecisions"] as? [String: [String: Any]])
        #expect(decisions["dev.example.calendar"]?["reviewedBy"] as? String == "later-version")
    }
}

@Suite(.limited) struct CaptureForgetTests {
    @Test func forgetCallsReachTheStoreWithTheRightArguments() throws {
        let box = try Sandbox()
        defer { box.remove() }

        try box.settings.forget(ForgetRequest(target: .app("Sketchpad"), start: 100, end: 200))
        try box.settings.forget(ForgetRequest(target: .site("wallet.example"), start: 300, end: 400))
        try box.settings.forget(ForgetRequest(target: .everything, start: 500, end: 600))

        #expect(box.recorder.calls == [
            .app("Sketchpad", allSources: false, start: 100, end: 200),
            .domain("wallet.example", allSources: false, start: 300, end: 400),
            .range(start: 500, end: 600, allSources: false),
        ])
    }

    @Test func aBackwardsRangeNeverReachesTheStore() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(throws: CaptureSettingsError.invalidRange) {
            try box.settings.forget(ForgetRequest(target: .everything, start: 200, end: 100))
        }
        #expect(box.recorder.calls.isEmpty)
    }

    @Test func forgetLeavesTheSettingsAlone() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let before = box.rawConfig
        try box.settings.forget(ForgetRequest(target: .app("Sketchpad"), start: 0, end: 10))
        #expect(box.rawConfig == before)
    }

    @Test func rangesAndConfirmationsNameWhatIsRemoved() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hour = try #require(ForgetRange.lastHour.bounds(now: now))
        #expect(hour.end - hour.start == 3_600_000)
        let all = try #require(ForgetRange.everything.bounds(now: now))
        #expect(all.start == 0)
        #expect(ForgetRange.custom.bounds(now: now) == nil, "a custom range needs dates")

        let utc = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        let app = ForgetRequest(target: .app("dev.example.sketchpad"), start: hour.start, end: hour.end)
        #expect(app.summary(range: .lastHour, appName: "Sketchpad", format: utc)
                == "This removes stored activity from the app Sketchpad (dev.example.sketchpad) from 15 Jan 2027 at 7:00 to 15 Jan 2027 at 8:00 (last hour).")
        let site = ForgetRequest(target: .site("wallet.example"), start: all.start, end: all.end)
        #expect(site.summary(range: .everything).contains("wallet.example"))
        #expect(site.summary(range: .everything).contains("no time limit"))
        let sized = ForgetRequest(target: .everything, start: hour.start, end: hour.end)
        #expect(sized.summary(range: .lastHour, format: utc).contains("7:00") && sized.summary(range: .lastHour, format: utc).contains("8:00"),
                "every range but all stored activity shows both clock times")
    }

    @Test func customTimesAreCutToTheMinuteTheyShow() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000 + 37.9)    // :37.9 past a whole minute
        let end = Date(timeIntervalSince1970: 1_800_003_600 + 59.99)
        let bounds = try #require(ForgetRange.custom.bounds(custom: start...end))
        #expect(bounds.start % 60_000 == 0 && bounds.end % 60_000 == 0)
        #expect(bounds.start == 1_800_000_000_000 && bounds.end == 1_800_003_600_000)
    }
}

@Suite(.limited) struct CaptureSnapshotTests {
    @Test func missingSettingsCreateNothing() throws {
        let box = try Sandbox(config: nil)
        defer { box.remove() }
        let snapshot = box.settings.load()
        #expect(snapshot.config == nil)
        #expect(snapshot.configProblem == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.directory.path).isEmpty)
        #expect(throws: CaptureSettingsError.notStarted) { try box.settings.addBlockedSite("wallet.example") }
    }

    @Test func unreadableSettingsAreReportedAndNeverOverwritten() throws {
        let box = try Sandbox(rawJSON: "{ not json")
        defer { box.remove() }
        #expect(box.settings.load().configProblem != nil)
        #expect(throws: (any Error).self) { try box.settings.addBlockedSite("wallet.example") }
        #expect(String(decoding: box.rawConfig, as: UTF8.self) == "{ not json")
    }

    @Test func waitingAppsAreStoredAppsWithNoChoiceThatAreNotBlocked() throws {
        let decided = ["dev.example.calendar": AppDecision(decision: .allow, name: "Calendar", decidedAt: 1, source: .prompt),
                       "dev.example.chess": AppDecision(decision: .deny, name: "Chess", decidedAt: 1, source: .menu)]
        let recorder = StoreRecorder()
        recorder.apps = [(bundleID: "dev.example.calendar", name: "Calendar"),
                         (bundleID: "dev.example.sketchpad", name: "Sketchpad"),
                         (bundleID: "com.1password.1password", name: "Vault"),
                         (bundleID: "dev.example.abacus", name: "Abacus")]
        recorder.last = ["dev.example.calendar": 5_000, "dev.example.sketchpad": 9_000]
        let box = try Sandbox(config: Sandbox.baseConfig(decisions: decided), recorder: recorder)
        defer { box.remove() }

        let snapshot = box.settings.load()
        #expect(snapshot.waitingApps().map(\.name) == ["Abacus", "Sketchpad"])
        #expect(snapshot.waitingApps(search: "sketch").map(\.bundleID) == ["dev.example.sketchpad"])
        let apps = snapshot.decidedApps()
        #expect(apps.choosable.map(\.name) == ["Calendar", "Chess"])
        #expect(apps.choosable.first?.lastCaptured == 5_000)
        #expect(apps.blocked.isEmpty)
        #expect(snapshot.alwaysBlockedNames() == AppsList.lockedNames)
    }

    @Test func aDecidedAppThatARuleBlocksIsListedAsBlockedWithNoChoice() throws {
        var config = Sandbox.baseConfig(decisions: ["dev.example.sketchbank": AppDecision(decision: .allow, name: "Sketch Bank", decidedAt: 1, source: .migration)])
        config.excludedApps = ["Sketch Bank"]
        let box = try Sandbox(config: config)
        defer { box.remove() }
        let snapshot = box.settings.load()
        #expect(snapshot.decidedApps().choosable.isEmpty)
        #expect(snapshot.decidedApps().blocked.map(\.name) == ["Sketch Bank"])
        #expect(snapshot.alwaysBlockedNames().contains("Sketch Bank"))
    }

    @Test func choicesNotStartedListNothingAndSayNoAppIsWaiting() throws {
        let recorder = StoreRecorder()
        recorder.apps = [(bundleID: "dev.example.sketchpad", name: "Sketchpad")]
        let box = try Sandbox(config: Sandbox.baseConfig(decisions: nil), recorder: recorder)
        defer { box.remove() }
        let snapshot = box.settings.load()
        #expect(!snapshot.perAppChoicesStarted)
        #expect(snapshot.waitingApps().isEmpty)
        #expect(snapshot.decidedApps().choosable.isEmpty)
    }
}
