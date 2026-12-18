import Foundation
import XCTest
@testable import MinniCore

final class ConsentPromptStateTests: XCTestCase {
    private let editor = AppIdentity(bundleID: "dev.editor", name: "Editor")
    private let other = AppIdentity(bundleID: "dev.other", name: "Other")
    private func config(_ decisions: [String: AppDecision]? = [:]) -> MinniConfig {
        MinniConfig(excludedBundleIDs: [], excludedApps: [], appDecisions: decisions)
    }

    func testShowsOncePerAppPerLaunchAndHidesWhenFocusMoves() {
        var prompt = ConsentPromptState()
        XCTAssertEqual(prompt.front(editor, config: config()), .show(bundleID: "dev.editor", name: "Editor"))
        XCTAssertEqual(prompt.front(editor, config: config()), .none, "already showing")
        XCTAssertEqual(prompt.front(other, config: config()), .show(bundleID: "dev.other", name: "Other"), "next undecided app replaces it")
        XCTAssertEqual(prompt.front(editor, config: config()), .hide, "Editor was asked this launch")
        XCTAssertEqual(prompt.front(editor, config: config()), .none)
    }

    func testDecidedFloorAndPreMigrationAppsAreNeverAsked() {
        var prompt = ConsentPromptState()
        let decided = config(["dev.editor": AppDecision(decision: .allow, name: "Editor", decidedAt: 1, source: .prompt)])
        XCTAssertEqual(prompt.front(editor, config: decided), .none)
        XCTAssertEqual(prompt.front(AppIdentity(bundleID: "com.1password.1password", name: "1Password"), config: config()), .none)
        XCTAssertEqual(prompt.front(AppIdentity(bundleID: "md.obsidian", name: "Obsidian"), config: config()), .none)
        XCTAssertEqual(prompt.front(other, config: config(nil)), .none, "consent off until migration")
    }

    func testAnswerHidesAndDecisionElsewhereHides() {
        var prompt = ConsentPromptState()
        _ = prompt.front(editor, config: config())
        XCTAssertEqual(prompt.answered(), .hide)
        XCTAssertEqual(prompt.answered(), .none)
        _ = prompt.front(other, config: config())
        let denied = config(["dev.other": AppDecision(decision: .deny, name: "Other", decidedAt: 1, source: .menu)])
        XCTAssertEqual(prompt.front(other, config: denied), .hide, "answered from the menu")
    }

    func testRecoveryRelaunchCarriesOverOnlyRecentAsks() {
        let now = Date(timeIntervalSince1970: 100_000)
        let askedAt = ["dev.recent": now.addingTimeInterval(-600), "dev.old": now.addingTimeInterval(-4_000)]
        XCTAssertEqual(ConsentPromptState.carriedOver(askedAt: askedAt, lastRecoveryRelaunch: now.addingTimeInterval(-5), now: now), ["dev.recent"])
        XCTAssertEqual(ConsentPromptState.carriedOver(askedAt: askedAt, lastRecoveryRelaunch: now.addingTimeInterval(-3_000), now: now), [], "an ordinary launch asks again")
        XCTAssertEqual(ConsentPromptState.carriedOver(askedAt: askedAt, lastRecoveryRelaunch: nil, now: now), [])
        var prompt = ConsentPromptState(asked: ["dev.editor"])
        XCTAssertEqual(prompt.front(editor, config: config()), .none)
    }

    func testPendingAppShowsWaitingLine() {
        let state = MenuCaptureState.excluded(.consentPending, app: editor, window: WindowMetadata(title: ""))
        XCTAssertEqual(state, .waiting("Editor"))
        XCTAssertEqual(state.line, "Waiting for your answer · Editor")
        XCTAssertEqual(MenuCaptureState.excluded(.consentDenied, app: editor, window: WindowMetadata(title: "")), .excluded("Editor"))
    }
}
