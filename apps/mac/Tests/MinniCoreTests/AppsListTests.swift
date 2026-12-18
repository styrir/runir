import Foundation
import XCTest
@testable import MinniCore

final class AppsListTests: XCTestCase {
    private func config() -> MinniConfig {
        MinniConfig(excludedBundleIDs: [], excludedApps: [], appDecisions: [
            "dev.zed": AppDecision(decision: .allow, name: "Zed", decidedAt: 1, source: .migration),
            "dev.harbor.app": AppDecision(decision: .deny, name: "Harbor", decidedAt: 2, source: .prompt)])
    }

    func testRowsAreSortedSearchableAndCarryLastCapture() {
        let rows = AppsList.rows(config(), lastCaptured: ["dev.zed": 99])
        XCTAssertEqual(rows.map(\.name), ["Harbor", "Zed"])
        XCTAssertEqual(rows.last, AppsListRow(bundleID: "dev.zed", name: "Zed", decision: .allow, source: .migration, lastCaptured: 99))
        XCTAssertNil(rows.first?.lastCaptured)
        XCTAssertEqual(AppsList.rows(config(), lastCaptured: [:], search: "harb").map(\.name), ["Harbor"])
        XCTAssertEqual(AppsList.rows(config(), lastCaptured: [:], search: "DEV.ZED").map(\.name), ["Zed"], "searches bundle IDs")
        XCTAssertEqual(AppsList.rows(MinniConfig(), lastCaptured: [:]), [], "nothing before migration")
    }

    func testChangeAndResetTakeEffectAtTheGate() {
        var config = config()
        let harbor = AppIdentity(bundleID: "dev.harbor.app", name: "Harbor")
        XCTAssertEqual(CaptureGate(config: config).checkApp(harbor), .consentDenied)
        config.setDecision(bundleID: "DEV.HARBOR.APP", name: "Harbor", .allow, source: .settings, now: 5)
        XCTAssertNil(CaptureGate(config: config).checkApp(harbor))
        XCTAssertEqual(config.appDecision(bundleID: "dev.harbor.app"), AppDecision(decision: .allow, name: "Harbor", decidedAt: 5, source: .settings))
        config.resetDecision(bundleID: "dev.harbor.app")
        XCTAssertEqual(CaptureGate(config: config).checkApp(harbor), .consentPending, "reset asks again")
    }

    func testLockedAppsAndPreMigrationIgnoreEdits() {
        var config = config()
        config.setDecision(bundleID: "com.1password.1password", name: "1Password", .allow, source: .settings, now: 5)
        config.setDecision(bundleID: "md.obsidian", name: "Obsidian", .allow, source: .settings, now: 5)
        XCTAssertNil(config.appDecision(bundleID: "com.1password.1password"))
        XCTAssertNil(config.appDecision(bundleID: "md.obsidian"))
        var old = MinniConfig()
        old.setDecision(bundleID: "dev.zed", name: "Zed", .deny, source: .menu, now: 5)
        XCTAssertNil(old.appDecisions, "menu edits never switch consent on by themselves")
    }

    func testLastCapturedByAppIgnoresPiecesAndCase() throws {
        let store = try EventStore(directory: try temporaryBeforeConsent(self))
        let now = Clock.milliseconds()
        for (id, ts, bundle) in [("a", now - 3_000, "Dev.Zed"), ("b", now - 1_000, "dev.zed")] {
            let input = event(id, ts: ts, text: id, app: "Zed", bundle: bundle)
            try store.insertCapturedEvent(input, content: captured(input))
        }
        try store.insertImportedEvent(event("p", ts: now, text: "p", source: "pieces-import", bundle: "dev.zed"))
        XCTAssertEqual(try store.lastCapturedByApp(), ["dev.zed": now - 1_000])
    }
}
