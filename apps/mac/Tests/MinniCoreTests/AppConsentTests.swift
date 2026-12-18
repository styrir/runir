import Foundation
import XCTest
@testable import MinniCore

final class AppConsentTests: XCTestCase {
    private let window = WindowMetadata(title: "Window")
    private func app(_ bundle: String, _ name: String = "Editor") -> AppIdentity { AppIdentity(bundleID: bundle, name: name) }
    private func decision(_ choice: AppConsent, _ name: String = "Editor") -> AppDecision {
        AppDecision(decision: choice, name: name, decidedAt: 1, source: .prompt)
    }
    private func consentConfig(_ decisions: [String: AppDecision]) -> MinniConfig {
        MinniConfig(excludedBundleIDs: [], excludedApps: ["Example Bank"], appDecisions: decisions)
    }

    func testOldConfigLoadsWithConsentOffAndRoundTripsDecisions() throws {
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(MinniConfig())) as! [String: Any]
        legacy.removeValue(forKey: "appDecisions")
        let old = try JSONDecoder().decode(MinniConfig.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.appDecisions)
        XCTAssertNil(CaptureGate(config: old).checkApp(app("dev.unknown")), "no decisions yet: exclusion-only, as today")

        let config = consentConfig(["dev.allowed": AppDecision(decision: .allow, name: "Allowed", decidedAt: 42, source: .migration)])
        let decoded = try JSONDecoder().decode(MinniConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.appDecisions, config.appDecisions)
    }

    func testGateOrderFloorExclusionDenyAllowPending() {
        let gate = CaptureGate(config: consentConfig([
            "dev.allowed": decision(.allow), "dev.denied": decision(.deny),
            "com.1password.1password": decision(.allow, "1Password"), "md.obsidian": decision(.allow, "Obsidian"),
            "dev.bank": decision(.allow, "Example Bank")]))
        XCTAssertNil(gate.checkApp(app("dev.allowed")))
        XCTAssertNil(gate.checkApp(app("DEV.ALLOWED")), "bundle IDs match case-insensitively")
        XCTAssertEqual(gate.checkApp(app("dev.denied")), .consentDenied)
        XCTAssertEqual(gate.checkApp(app("dev.new")), .consentPending)
        XCTAssertEqual(gate.checkApp(app("com.1password.1password", "1Password")), .app, "credential floor beats allow")
        XCTAssertEqual(gate.checkApp(app("md.obsidian", "Obsidian")), .personalAreasApp, "Obsidian beats allow")
        XCTAssertEqual(gate.checkApp(app("", "")), .app, "no identity is always denied")
        XCTAssertEqual(gate.checkApp(app("dev.bank", "Example Bank")), .app, "name exclusion beats allow")
    }

    func testPendingAndDeniedAppsReachNoReadPath() throws {
        let gate = CaptureGate(config: consentConfig(["dev.denied": decision(.deny)]))
        for bundle in ["dev.new", "dev.denied"] {
            XCTAssertNotNil(reason(gate.authorize(app: app(bundle), window: window)))
            XCTAssertNotNil(reason(gate.authorizeClipboard(app: app(bundle), window: window, pasteboardTypes: ["public.utf8-plain-text"])))
            var read = false
            XCTAssertNil(try gate.capture(app: app(bundle), window: window) { _ in read = true; return "text" })
            XCTAssertFalse(read, "\(bundle) must not be read")
        }
        let decision = CaptureDecision(gate: gate, lock: CaptureStopSignal())
        XCTAssertEqual(decision.beforeMetadata(app: app("dev.new")), .consentPending)
    }

    func testImportKeepsUndecidedAppsButDropsDenied() {
        let gate = CaptureGate(config: consentConfig(["dev.denied": decision(.deny)]))
        XCTAssertNil(reason(gate.authorize(app: app("dev.new"), window: window, allowUndecided: true)))
        XCTAssertEqual(reason(gate.authorize(app: app("dev.denied"), window: window, allowUndecided: true)), .consentDenied)
        XCTAssertEqual(reason(gate.authorize(app: app("dev.bank", "Example Bank"), window: window, allowUndecided: true)), .app)
    }

    func testPiecesImportRunsUndecidedAppsThroughUnderConsent() throws {
        let dir = try temporaryBeforeConsent(self), source = dir.appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let rows: [[String: Any]] = [
            ["id": "new", "created": "2026-09-20T01:00:00Z", "kind": "native_ocr", "app": "Editor", "bundle_id": "dev.new", "window_title": "W", "urls": [], "text": "synthetic"],
            ["id": "denied", "created": "2026-09-20T01:00:01Z", "kind": "native_ocr", "app": "Editor", "bundle_id": "dev.denied", "window_title": "W", "urls": [], "text": "synthetic"]]
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try lines.write(to: source.appendingPathComponent("workstream_events.jsonl"), atomically: true, encoding: .utf8)
        try "".write(to: source.appendingPathComponent("workstream_summaries.jsonl"), atomically: true, encoding: .utf8)
        try Data("[]".utf8).write(to: source.appendingPathComponent("conversations.json"))
        let report = try PiecesImporter.run(directory: source, store: try EventStore(directory: dir),
                                            config: consentConfig(["dev.denied": decision(.deny)]))
        XCTAssertEqual(report.events, 1)
        XCTAssertEqual(report.droppedEventKinds["native_ocr"]?["consentDenied"], 1)
    }

    func testMigrationAllowsCapturedAppsAndMovesBundleExclusionsToDeny() {
        var config = MinniConfig(excludedBundleIDs: ["com.1password.1password", "dev.excluded", "DEV.Both"],
                                 excludedApps: ["Example Bank"], excludedDomains: ["paypal.com"])
        let captured: [(bundleID: String, name: String)] = [
            ("dev.editor", "Editor"), ("dev.both", "Both"), ("md.obsidian", "Obsidian"),
            ("com.1password.1password", "1Password"), ("", "Nameless")]
        XCTAssertTrue(AppDecisionMigration.run(&config, capturedApps: captured, now: 7))
        let decisions = config.appDecisions ?? [:]
        XCTAssertEqual(decisions["dev.editor"], AppDecision(decision: .allow, name: "Editor", decidedAt: 7, source: .migration))
        XCTAssertEqual(decisions["dev.excluded"]?.decision, .deny)
        XCTAssertEqual(decisions["dev.both"], AppDecision(decision: .deny, name: "Both", decidedAt: 7, source: .migration), "deny wins")
        XCTAssertNil(decisions["md.obsidian"]); XCTAssertNil(decisions["com.1password.1password"]); XCTAssertNil(decisions[""])
        XCTAssertEqual(config.excludedBundleIDs, [])
        XCTAssertEqual(config.excludedApps, ["Example Bank"]); XCTAssertEqual(config.excludedDomains, ["paypal.com"])

        let before = config.appDecisions
        XCTAssertFalse(AppDecisionMigration.run(&config, capturedApps: [("dev.later", "Later")], now: 8), "runs once")
        XCTAssertEqual(config.appDecisions, before)
    }

    func testCapturedAppsListsOnlyMinniCapturesAndDeletesNothing() throws {
        let store = try EventStore(directory: try temporaryBeforeConsent(self))
        let now = Clock.milliseconds()
        try store.insertCapturedEvent(event("a", ts: now - 2_000, text: "one", app: "Old Name", bundle: "dev.editor"),
                                      content: captured(event("a", ts: now - 2_000, text: "one", app: "Old Name", bundle: "dev.editor")))
        try store.insertCapturedEvent(event("b", ts: now - 1_000, text: "two", app: "New Name", bundle: "dev.editor"),
                                      content: captured(event("b", ts: now - 1_000, text: "two", app: "New Name", bundle: "dev.editor")))
        try store.insertImportedEvent(event("p", ts: now - 500, text: "pieces", source: "pieces-import", app: "Pieces App", bundle: "dev.pieces"))
        let apps = try store.capturedApps()
        XCTAssertEqual(apps.map(\.bundleID), ["dev.editor"])
        XCTAssertEqual(apps.first?.name, "New Name")
        XCTAssertEqual(try store.count("events"), 3)
    }
}
