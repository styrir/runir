import Foundation
import TestSupport
import XCTest
@testable import MinniApp
@testable import MinniCore

/// The agent's own menu, prompt and insert code on an invented data directory. Nothing is captured:
/// the menu app is never started, and the capture service is never started either.
@MainActor final class AgentSavePathTests: XCTestCase {
    private struct Unlocked: CaptureLockProbe { let isLockedOrScreenSaving = false }
    private var dir: URL!
    private var defaults = MemoryDefaults()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("minni-app-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = MemoryDefaults()
        try Data("""
        {"appDecisions": {"dev.synthetic": {"decision": "allow", "name": "Editor", "decidedAt": 5, "source": "prompt", "reviewedBy": "later"}},
         "excludedBundleIDs": [], "excludedApps": [], "excludedDomains": ["bank.example"], "ownerEmails": [], "futureSetting": {"mode": "strict"}}
        """.utf8).write(to: dir.appendingPathComponent("config.json"))
    }
    override func tearDown() async throws {
        // A save that is still writing can put a file into the folder while it is being removed.
        // Removal is tried again; tests that start background saves also wait for them first.
        for attempt in 0..<40 {
            do { try FileManager.default.removeItem(at: dir); return }
            catch { if attempt == 39 { throw error }; try? await Task.sleep(nanoseconds: 50_000_000) }
        }
    }
    private func makeApp() throws -> MinniApplication {
        let app = MinniApplication()
        app.directory = dir
        app.defaults = defaults
        app.frontApp = AppIdentity(bundleID: "dev.synthetic", name: "Editor")
        return app
    }
    private func file() throws -> [String: Any] { try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("config.json"))) as? [String: Any]) }
    private func saved(_ bundleID: String = "dev.synthetic") throws -> [String: Any]? { (try file()["appDecisions"] as? [String: [String: Any]])?[bundleID] }
    private func eventually(_ condition: () throws -> Bool) async rethrows -> Bool {
        for _ in 0..<3_000 { if try condition() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        return false
    }

    /// "Never capture" while another process changes the same file.
    func testTheMenuKeepsWhatOthersSavedAndWhatItDoesNotKnow() async throws {
        let app = try makeApp(), dir = dir!
        _ = try app.settings.current()
        let turn = open(dir.path, O_RDONLY)
        XCTAssertEqual(fileLock(turn, LOCK_EX), 0)
        app.excludeApp()
        // The holder of the turn saves a site, as `updateConfig` in another process would.
        try await Task.sleep(nanoseconds: 200_000_000)
        var other = try file(); other["excludedDomains"] = ["bank.example", "theirs.example"]
        try JSONSerialization.data(withJSONObject: other).write(to: dir.appendingPathComponent("config.json"), options: .atomic)
        XCTAssertEqual(try saved()?["decision"] as? String, "allow", "the menu waits for its turn")
        close(turn)
        let isSaved = try await eventually { try self.saved()?["decision"] as? String == "deny" }
        XCTAssertTrue(isSaved)
        XCTAssertEqual(try saved()?["source"] as? String, "menu")
        XCTAssertEqual(try saved()?["reviewedBy"] as? String, "later")
        XCTAssertEqual(try file()["excludedDomains"] as? [String], ["bank.example", "theirs.example"])
        XCTAssertEqual((try file()["futureSetting"] as? [String: String])?["mode"], "strict")
        XCTAssertNil(try file()["obsidianVaultRoots"], "a key the file lacks is not added")
    }

    func testThePromptStaysUntilTheAnswerIsSavedAndTheDenialHoldsMeanwhile() async throws {
        let app = try makeApp(), new = AppIdentity(bundleID: "dev.new", name: "New"), turn = open(dir.path, O_RDONLY)
        app.frontApp = new
        app.updatePrompt(for: new)
        XCTAssertEqual(app.promptState.showing, "dev.new")
        XCTAssertEqual(fileLock(turn, LOCK_EX), 0)
        app.decide(bundleID: new.bundleID, name: new.name, allow: false, source: .prompt)
        XCTAssertEqual(CaptureGate(config: try app.settings.current()).checkApp(new), .consentDenied)
        let failed = await eventually { app.settings.problem != nil }
        XCTAssertTrue(failed)
        app.updatePrompt(for: new)
        XCTAssertEqual(app.promptState.showing, "dev.new", "an unsaved answer is no answer")
        close(turn)
        let answered = await eventually { app.promptState.showing == nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(try saved("dev.new")?["decision"] as? String, "deny")
        XCTAssertNil(app.settings.problem)
    }

    func testARefusedSaveAtLaunchDoesNotCaptureUndecidedApps() async throws {
        try FileManager.default.removeItem(at: dir.appendingPathComponent("config.json"))
        let app = try makeApp(), store = try EventStore(directory: dir), turn = open(dir.path, O_RDONLY)
        XCTAssertEqual(fileLock(turn, LOCK_EX), 0)
        try app.startPerAppConsent(store)
        XCTAssertEqual(CaptureGate(config: try app.settings.current()).checkApp(AppIdentity(bundleID: "dev.new", name: "New")), .consentPending)
        close(turn)
        let moved = try await eventually { try DataDirectory.readConfig(at: self.dir)?.appDecisions != nil }
        XCTAssertTrue(moved)
    }

    func testAnUnsavedDenialOutlivesARelaunch() async throws {
        let turn = open(dir.path, O_RDONLY)
        XCTAssertEqual(fileLock(turn, LOCK_EX), 0)
        // Both holders stay alive until the end: each keeps saving in the background, and the folder must not
        // be deleted while either is still writing (that was the intermittent failure of the teardown).
        let first = try makeApp(); first.excludeApp(); XCTAssertTrue(first.settings.hasUnsavedChanges)
        let next = try makeApp()
        XCTAssertEqual(CaptureGate(config: try next.settings.current()).checkApp(AppIdentity(bundleID: "dev.synthetic", name: "Editor")), .consentDenied)
        close(turn)
        let isSaved = try await eventually { try self.saved()?["decision"] as? String == "deny" }
        XCTAssertTrue(isSaved)
        XCTAssertTrue(first.settings.saveNow() && next.settings.saveNow(), "nothing is left writing")
    }

    func testForgetAllAppsAndSitesKeepsImportedHistory() throws {
        let store = try EventStore(directory: dir)
        let service = CaptureService(store: store, settings: try makeApp().settings, sessionProbe: Unlocked())
        XCTAssertEqual(insert(service, AppIdentity(bundleID: "dev.synthetic", name: "Editor")), .inserted)
        let end = Clock.milliseconds()
        XCTAssertTrue(try store.insertImportedEvent(EventInput(
            id: "import", ts: end, app: "Editor", bundleID: "dev.synthetic",
            windowTitle: "Imported", kind: "ocr", text: "example", source: "pieces-import"
        )))
        XCTAssertEqual(try store.capturedCount(start: 0, end: end), 1)
        try ForgetSheet.apply((0, 0, end), apps: [], domains: [], to: store)
        XCTAssertEqual(try store.capturedCount(start: 0, end: end), 0)
        XCTAssertNotNil(try store.item(id: "import"))
    }

    // MARK: Settings that go missing or cannot be read

    private let denied = AppIdentity(bundleID: "dev.denied", name: "Denied"), new = AppIdentity(bundleID: "dev.new", name: "New")
    private func insert(_ service: CaptureService, _ app: AppIdentity) -> CaptureExitReason {
        service.insert(text: "words of \(app.name)", kind: "clipboard", app: app, window: WindowMetadata(title: "Window"), state: CaptureState())
    }

    /// The owner's choices are gone with the file. Nothing may be captured on the strength of that.
    func testADeletedSettingsFileAllowsNothingNowOrAfterARelaunch() async throws {
        let url = dir.appendingPathComponent("config.json"), store = try EventStore(directory: dir)
        do {
            let app = try makeApp(), service = CaptureService(store: store, settings: app.settings, sessionProbe: Unlocked())
            app.change(.decide(bundleID: denied.bundleID, name: denied.name, decision: .deny, source: .menu, at: 1))
            XCTAssertTrue(app.settings.saveNow())
            XCTAssertEqual(insert(service, AppIdentity(bundleID: "dev.synthetic", name: "Editor")), .inserted)
            XCTAssertNil(app.settings.notice)
            try FileManager.default.removeItem(at: url)
            for one in [denied, new, AppIdentity(bundleID: "dev.synthetic", name: "Editor")] { XCTAssertNotEqual(insert(service, one), .inserted, one.name) }
            XCTAssertEqual(try store.count("events"), 1)
            XCTAssertNotNil(app.settings.notice, "the owner is told")
        }
        try FileManager.default.removeItem(at: url)
        let next = try makeApp()
        try next.startPerAppConsent(store)
        XCTAssertNotNil(next.settings.notice)
        XCTAssertFalse(next.settings.hasUnsavedChanges, "no carry-over of what was captured")
        XCTAssertEqual(try DataDirectory.readConfig(at: dir)?.appDecisions, [:])
        for one in [denied, new] { XCTAssertEqual(CaptureGate(config: try next.settings.current()).checkApp(one), .consentPending) }
    }

    func testSettingsThatCannotBeReadStopCaptureAndSaySo() throws {
        let url = dir.appendingPathComponent("config.json"), good = try Data(contentsOf: url), store = try EventStore(directory: dir), app = try makeApp()
        let service = CaptureService(store: store, settings: app.settings, sessionProbe: Unlocked()), editor = AppIdentity(bundleID: "dev.synthetic", name: "Editor")
        let unknown = Data(String(decoding: good, as: UTF8.self).replacingOccurrences(of: "\"allow\"", with: "\"askEachTime\"").utf8)
        for (what, bytes) in [("empty", Data()), ("cut short", good.prefix(good.count / 2)), ("no settings in it", Data("{}".utf8)), ("a decision of a newer build", unknown)] {
            try bytes.write(to: url)
            XCTAssertEqual(insert(service, editor), .configUnavailable, what)
            XCTAssertEqual(insert(service, new), .configUnavailable, what)
            XCTAssertNotNil(app.settings.unreadable, what)
            XCTAssertEqual(try Data(contentsOf: url), bytes, "left for the owner to repair")
        }
        XCTAssertTrue(app.settings.unreadable?.contains("decision") == true, app.settings.unreadable ?? "")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertEqual(insert(service, editor), .configUnavailable, "a folder in its place")
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        XCTAssertEqual(insert(service, editor), .configUnavailable, "a pipe in its place must not hang")
        XCTAssertEqual(try store.count("events"), 0)
        try FileManager.default.removeItem(at: url); try good.write(to: url)
        XCTAssertEqual(insert(service, editor), .inserted)
        XCTAssertNil(app.settings.unreadable)
        XCTAssertEqual(MenuCaptureState.settingsUnreadable.line, "Not capturing · the settings cannot be read")
    }

    /// A file from before per-app consent, put back while the agent runs, must not switch consent off.
    func testAnOlderFilePutBackWhileRunningDoesNotSwitchConsentOff() throws {
        let app = try makeApp(), url = dir.appendingPathComponent("config.json")
        _ = try app.settings.current()
        var old = try file(); old["appDecisions"] = nil
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        XCTAssertEqual(CaptureGate(config: try app.settings.current()).checkApp(new), .consentPending)
        XCTAssertNotNil(app.settings.notice)
    }

    /// `CaptureService.insert` while another connection holds the write lock.
    func testTheAgentsInsertHonoursADenialAndAPauseDuringTheWait() throws {
        let store = try EventStore(directory: dir), writer = try EventStore(directory: dir), settings = AgentSettings(directory: dir, retryDelay: 0.1)
        let app = AppIdentity(bundleID: "dev.synthetic", name: "Editor")
        final class Outcome: @unchecked Sendable { var value: CaptureExitReason? }
        var turns: [Int32] = []
        for pause in [false, true] {
            settings.change(.decide(bundleID: app.bundleID, name: app.name, decision: .allow, source: .menu, at: Clock.milliseconds()))
            XCTAssertTrue(settings.saveNow())
            let service = CaptureService(store: store, settings: settings, sessionProbe: Unlocked()), outcome = Outcome(), done = expectation(description: "insert")
            try writer.importBatch {
                DispatchQueue.global().async {
                    outcome.value = service.insert(text: "copied", kind: "clipboard", app: app, window: WindowMetadata(title: "Window"), state: CaptureState())
                    done.fulfill()
                }
                usleep(200_000)
                XCTAssertNil(outcome.value)
                // The settings cannot be saved either, so only what the agent holds in memory says no.
                let turn = open(dir.path, O_RDONLY)
                XCTAssertEqual(fileLock(turn, LOCK_EX), 0)
                turns.append(turn)
                let start = Date()
                if pause { service.setPaused(until: .distantFuture) }
                else { settings.change(.decide(bundleID: app.bundleID, name: app.name, decision: .deny, source: .menu, at: Clock.milliseconds())) }
                XCTAssertNil(outcome.value, "the insert still waits, so this did not wait for it")
                XCTAssertLessThan(Date().timeIntervalSince(start), 5)
                print(String(format: "MEASURED agent %@ during the wait %.4f s", pause ? "Pause" : "deny", Date().timeIntervalSince(start)))
            }
            wait(for: [done], timeout: 60)
            turns.forEach { close($0) }; turns = []
            XCTAssertEqual(outcome.value, pause ? .stopped : .insertFailed)
            XCTAssertEqual(try store.count("events"), 0)
        }
    }
}
