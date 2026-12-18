import Foundation
import XCTest
@testable import MinniCore

/// A change the owner makes in the agent holds at once where it restricts capture, is tried until it is
/// saved, and allows nothing more before that.
final class AgentSettingsTests: XCTestCase {
    private let app = AppIdentity(bundleID: "dev.synthetic", name: "Editor")
    private let browser = AppIdentity(bundleID: "dev.browser", name: "Browser", webCapable: true)
    private let now = Clock.milliseconds()

    private func folder(_ decisions: [String: AppDecision]? = [:]) throws -> URL {
        let dir = try temporary(self)
        _ = try DataDirectory.loadConfig(at: dir)
        try DataDirectory.updateConfig(at: dir) { $0.appDecisions = decisions }
        return dir
    }
    private func allowed(_ name: String = "Editor") -> AppDecision { AppDecision(decision: .allow, name: name, decidedAt: 1, source: .prompt) }
    private func reason(_ settings: AgentSettings, _ app: AppIdentity? = nil) throws -> ExclusionReason? {
        CaptureGate(config: try settings.current()).checkApp(app ?? self.app)
    }
    private func decide(_ decision: AppConsent, at: Int64? = nil) -> SettingsChange {
        .decide(bundleID: app.bundleID, name: app.name, decision: decision, source: .menu, at: at ?? now)
    }
    /// Holds the settings turn, as a hung process would.
    private final class Turn {
        private var descriptor: Int32
        init(_ dir: URL) { descriptor = open(dir.path, O_RDONLY); XCTAssertEqual(fileLock(descriptor, LOCK_EX), 0) }
        func release() { if descriptor >= 0 { close(descriptor); descriptor = -1 } }
        deinit { release() }
    }
    private func wait(_ seconds: TimeInterval = 60, for condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if try condition() { return true }; usleep(20_000) }
        return false
    }

    func testDontAllowHoldsAtOnceAndIsSavedWhenTheTurnIsFree() throws {
        let dir = try folder(["dev.synthetic": allowed()]), settings = AgentSettings(directory: dir, retryDelay: 0.1), turn = Turn(dir)
        XCTAssertNil(try reason(settings))
        let saved = expectation(description: "saved"), early = expectation(description: "early")
        early.isInverted = true
        let start = Date()
        settings.change(decide(.deny)) { saved.fulfill(); early.fulfill() }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.9, "it does not wait the two seconds for its turn")
        XCTAssertEqual(try reason(settings), .consentDenied)
        XCTAssertTrue(wait { settings.problem != nil })
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecision(bundleID: app.bundleID)?.decision, .allow, "not in the file yet")
        wait(for: [early], timeout: 0.3)
        XCTAssertEqual(try reason(settings), .consentDenied, "a failed save changes nothing")
        turn.release()
        wait(for: [saved], timeout: 60)
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecision(bundleID: app.bundleID)?.decision, .deny)
        XCTAssertNil(settings.problem)
        XCTAssertFalse(settings.hasUnsavedChanges)
    }

    func testAllowTakesEffectOnlyOnceSaved() throws {
        let dir = try folder(), settings = AgentSettings(directory: dir, retryDelay: 0.1), turn = Turn(dir)
        settings.change(decide(.allow))
        XCTAssertEqual(try reason(settings), .consentPending)
        settings.change(.decide(bundleID: "dev.other", name: "Other", decision: .deny, source: .menu, at: now))
        settings.change(.decide(bundleID: "dev.other", name: "Other", decision: .allow, source: .menu, at: now))
        XCTAssertEqual(try reason(settings, AppIdentity(bundleID: "dev.other", name: "Other")), .consentDenied, "the stricter answer holds until both are saved")
        turn.release()
        XCTAssertTrue(try wait { try reason(settings) == nil && reason(settings, AppIdentity(bundleID: "dev.other", name: "Other")) == nil })
    }

    func testABlockedSiteAndAskAgainHoldAtOnce() throws {
        let dir = try folder(["dev.synthetic": allowed(), "dev.browser": allowed("Browser")]), settings = AgentSettings(directory: dir, retryDelay: 0.1), turn = Turn(dir)
        settings.change(.blockSite("news.example"))
        settings.change(.askAgain(bundleID: app.bundleID))
        XCTAssertEqual(CaptureGate(config: try settings.current()).checkWindow(WindowMetadata(title: "t", webAreaURLs: ["https://news.example/a"]), app: browser), .domain)
        XCTAssertEqual(try reason(settings), .consentPending)
        turn.release()
        XCTAssertTrue(settings.saveNow())
        let saved = try XCTUnwrap(DataDirectory.readConfig(at: dir))
        XCTAssertTrue(saved.excludedDomains.contains("news.example"))
        XCTAssertNil(saved.appDecision(bundleID: app.bundleID))
    }

    /// At launch, before per-app consent is saved, an app nobody was asked about is not captured.
    func testARefusedMoveToPerAppConsentDoesNotCaptureUndecidedApps() throws {
        let dir = try folder(nil), settings = AgentSettings(directory: dir, retryDelay: 0.1), turn = Turn(dir)
        XCTAssertNil(try reason(settings, AppIdentity(bundleID: "dev.new", name: "New")), "exclusion-only before the move")
        settings.change(.startPerAppConsent(captured: ["dev.synthetic": "Editor"], at: now))
        XCTAssertNil(try reason(settings), "captured before, so still allowed")
        XCTAssertEqual(try reason(settings, AppIdentity(bundleID: "dev.new", name: "New")), .consentPending)
        settings.change(decide(.deny))
        XCTAssertEqual(try reason(settings), .consentDenied)
        settings.change(.decide(bundleID: "dev.new", name: "New", decision: .allow, source: .prompt, at: now))
        XCTAssertEqual(try reason(settings, AppIdentity(bundleID: "dev.new", name: "New")), .consentPending)
        turn.release()
        XCTAssertTrue(settings.saveNow())
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecisions?.mapValues(\.decision), ["dev.synthetic": .deny, "dev.new": .allow])
    }

    func testUnsavedChangesOutliveARelaunch() throws {
        final class Memory: @unchecked Sendable { var changes: [SettingsChange] = [] }
        let dir = try folder(["dev.synthetic": allowed()]), memory = Memory(), turn = Turn(dir)
        do {
            let settings = AgentSettings(directory: dir, retryDelay: 60) { memory.changes = $0 }
            settings.change(decide(.deny))
            XCTAssertFalse(settings.saveNow())
        }
        XCTAssertEqual(memory.changes, [decide(.deny)])
        let coded = try JSONDecoder().decode([SettingsChange].self, from: JSONEncoder().encode(memory.changes))
        let next = AgentSettings(directory: dir, unsaved: coded, retryDelay: 0.1) { memory.changes = $0 }
        XCTAssertEqual(try reason(next), .consentDenied)
        turn.release()
        XCTAssertTrue(wait { !next.hasUnsavedChanges })
        XCTAssertEqual(memory.changes, [])
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecision(bundleID: app.bundleID)?.decision, .deny)
    }

    func testALaterDontAllowElsewhereBeatsAnOlderAllowButNothingBeatsDontAllow() throws {
        func result(_ change: SettingsChange, onto saved: AppDecision) -> AppConsent? {
            var config = MinniConfig(appDecisions: ["dev.synthetic": saved]); change.apply(to: &config)
            return config.appDecision(bundleID: app.bundleID)?.decision
        }
        let later = AppDecision(decision: .deny, name: "Editor", decidedAt: now - 10, source: .settings)
        XCTAssertEqual(result(decide(.allow, at: now - 20), onto: later), .deny)
        XCTAssertEqual(result(decide(.allow, at: now - 5), onto: later), .allow)
        XCTAssertEqual(result(decide(.deny, at: now - 20), onto: AppDecision(decision: .allow, name: "Editor", decidedAt: now - 10, source: .settings)), .deny)
        // Saved by a clock that was then set back by a day.
        XCTAssertEqual(result(decide(.allow), onto: AppDecision(decision: .deny, name: "Editor", decidedAt: now + 86_400_000, source: .settings)), .allow)
        XCTAssertEqual(result(decide(.deny), onto: AppDecision(decision: .allow, name: "Editor", decidedAt: now + 86_400_000, source: .settings)), .deny)
    }

    func testTheFirstLaunchAsksAboutEveryAppAndReportsNothing() throws {
        let dir = try temporary(self), settings = AgentSettings(directory: dir)
        XCTAssertEqual(try reason(settings), .consentPending)
        XCTAssertNil(settings.notice)
        XCTAssertNil(settings.unreadable)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("config.json"))
        XCTAssertEqual(try reason(settings), .consentPending)
        XCTAssertNotNil(settings.notice)
        settings.acknowledge()
        _ = try settings.current()
        XCTAssertNil(settings.notice)
    }

    func testUnreadableSettingsAllowNothingAndKeepTheChange() throws {
        let dir = try folder(), settings = AgentSettings(directory: dir, retryDelay: 0.1), url = dir.appendingPathComponent("config.json"), good = try Data(contentsOf: url)
        try Data("{ not json".utf8).write(to: url)
        settings.change(decide(.deny))
        XCTAssertThrowsError(try settings.current())
        XCTAssertFalse(settings.saveNow())
        XCTAssertNotNil(settings.problem)
        try good.write(to: url, options: .atomic)
        XCTAssertTrue(wait { !settings.hasUnsavedChanges })
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecision(bundleID: app.bundleID)?.decision, .deny)
    }
}
