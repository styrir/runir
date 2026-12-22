import Foundation
@testable import MinniCore
import RunirCaptureSource
import RunirSources
import Testing
import TestSupport

@Suite(.limited) struct GateTests {
    let sandbox: CaptureSandbox
    init() throws { sandbox = try CaptureSandbox() }

    @Test func eventsTheGateWouldRefuseTodayAreLeftOut() throws {
        // Everything was allowed when it was captured.
        try sandbox.allow("example.editor", "example.denied", "example.undecided", "com.apple.Safari")
        try sandbox.capture("allowed")
        try sandbox.capture("denied", app: "Denied", bundle: "example.denied")
        try sandbox.capture("undecided", app: "Undecided", bundle: "example.undecided")
        try sandbox.capture("site", app: "Safari", bundle: "com.apple.Safari", title: "Bank", address: "https://www.bank.example/")
        try sandbox.capture("other-site", app: "Safari", bundle: "com.apple.Safari", title: "Birds", address: "https://birds.example/")
        try sandbox.capture("protected", title: "Diary", address: "file:///invented/protected/diary.html")
        try sandbox.importEvent("locked", app: "1Password", bundle: "com.1password.1password")
        try sandbox.importEvent("private", title: "Birds (Private Browsing)")
        try sandbox.importEvent("imported-denied", app: "Denied", bundle: "example.denied")
        // The agent's gate lets imports from undecided apps through.
        try sandbox.importEvent("imported-undecided", app: "Undecided", bundle: "example.undecided")

        try sandbox.allow("example.editor", "com.apple.Safari") {
            $0.setDecision(bundleID: "example.denied", name: "Denied", .deny, source: .settings, now: 2)
            $0.excludedDomains = ["bank.example"]
            $0.areasRoot = "/invented/protected"
        }
        let report = try sandbox.ingest()
        #expect(report.skipped == 7 && report.failed == 0)
        #expect(try sandbox.events() == ["allowed", "other-site", "imported-undecided"])
    }

    @Test func importsComeThroughTheAgentsOwnImporterAndGate() throws {
        func event(_ id: String, app: String = "Old Browser", bundle: String = "example.old", urls: [String] = []) -> [String: Any] {
            ["id": id, "kind": "native_ocr", "app": app, "bundle_id": bundle, "window_title": "Birds", "urls": urls,
             "text": "older words", "created": "2026-01-01T10:00:00Z"]
        }
        try sandbox.allow("example.editor") { $0.excludedDomains = ["bank.example"] }
        let imported = try sandbox.runImporter([
            event("page", urls: ["birds.example/a", "https://birds.example/b"]),
            event("second-address", urls: ["https://birds.example", "https://bank.example"]),
            event("locked", app: "1Password", bundle: "com.1password.1password")
        ])
        #expect(imported.events == 1)
        try sandbox.ingest()
        #expect(try sandbox.events() == ["page"])
    }

    /// The row does not say that the app may show pages of its own scheme.
    @Test func anAppsOwnAddressSchemeIsNotAssumedToBeAllowed() throws {
        try sandbox.allow("example.workbench")
        let address = "vscode-file://vscode-app/invented/workbench.html"
        try sandbox.capture(
            "workbench", app: AppIdentity(bundleID: "example.workbench", name: "Workbench", webCapable: true, allowsAppSchemes: true),
            window: WindowMetadata(title: "Draft", url: address, webAreaURLs: [address]))
        #expect(try sandbox.ingest().skipped == 1)
        #expect(try sandbox.events().isEmpty)
    }

    /// The agent's gate itself knows these pages by app and address, which are
    /// both stored.
    @Test func pagesTheGateKnowsByAppAndAddressAreLetIn() throws {
        try sandbox.allow("com.openai.codex", "com.t3tools.t3code")
        try sandbox.capture("bundled", app: "Codex", bundle: "com.openai.codex", address: "app://-/index.html")
        try sandbox.capture("bundled-too", app: "T3 Code", bundle: "com.t3tools.t3code", address: "t3code://app/")
        // The gate checks an import's address as a site, as the importer does.
        try sandbox.importEvent("import", address: "app://private/index.html")
        try sandbox.ingest()
        #expect(try sandbox.events() == ["bundled", "bundled-too", "import"])
    }

    /// Masking an address can leave nothing to check it by.
    @Test func anAddressThatCannotBeReadIsRefused() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("masked")
        try agent.run("UPDATE events SET url='[masked:bearer]'")
        #expect(try sandbox.ingest().skipped == 1)
    }

    // MARK: Changes of settings

    /// Only the app concerned is read again.
    @Test func eventsOfAnAppThatIsAllowedLaterAreAdded() throws {
        try sandbox.allow("example.editor", "example.chat")
        try sandbox.capture("note")
        try sandbox.capture("chat", app: "Chat", bundle: "example.chat")
        try sandbox.allow("example.editor")
        let before = try sandbox.ingest()
        #expect(before.inserted == 1 && before.skipped == 1)

        try sandbox.allow("example.editor", "example.chat")
        let after = try sandbox.ingest()
        #expect(after.inserted == 1 && after.unchanged == 0 && after.skipped == 0)
        #expect(try sandbox.events() == ["note", "chat"])
    }

    @Test func settingsTheGateDoesNotUseHereChangeNothing() throws {
        try sandbox.capture("note")
        try sandbox.ingest()
        try sandbox.allow("example.editor", "com.apple.Safari", "example.other") {
            $0.ownerEmails = ["someone@birds.example"]
            $0.strictNonWebOCR = true
            $0.snapshotKeep = 5
        }
        #expect(try sandbox.ingest() == IngestReport())
    }

    /// Nothing read under other rules than those listed is kept, and the event
    /// is not passed over either.
    @Test func settingsThatChangeBetweenListingAndReadingAreNoticed() throws {
        try sandbox.capture("note")
        sandbox.quit()
        var reads = 0
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: {
            reads += 1
            try sandbox.allow("example.editor") { $0.excludedDomains = ["site\(reads).example"] }
        }))
        // Tried four times over about a second, then left for the next ingest.
        #expect(reads == 4)
        #expect(report.failedInputs.count == 1 && report.inserted + report.skipped == 0)
        #expect(report.refusals == ["The capture store or its settings changed while being read"])
        try sandbox.allow("example.editor")
        #expect(try sandbox.ingest().inserted == 1)
    }

    @Test func settingsThatChangeDuringALongReadStopIt() throws {
        try sandbox.store().importBatch { for index in 0..<2_500 { try sandbox.importEvent("old-\(index)") } }
        sandbox.quit()
        var batches = 0
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, afterRead: {
            batches += 1
            try sandbox.allow { $0.setDecision(bundleID: "example.old", name: "Old", .deny, source: .settings, now: 2) }
        }))
        // It stops at once, lists the app again, and finds all of it refused.
        #expect(report.inserted == 1_000 && report.skipped == 2_500 && report.failedInputs.isEmpty && batches == 4)
        #expect(report.refusals.count == 1)
        #expect(try sandbox.activity.count() == 1_000)
    }

    /// One that settles in time costs nothing but a moment.
    @Test func settingsThatSettleAreReadAgainInTheSameIngest() throws {
        try sandbox.capture("note")
        sandbox.quit()
        var reads = 0
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: {
            reads += 1
            if reads <= 2 { try sandbox.allow("example.editor") { $0.excludedDomains = ["site\(reads).example"] } }
        }))
        #expect(reads == 3 && report.inserted == 1 && report.failedInputs.isEmpty)
    }

    /// Nor does a decision about another app, made during the read.
    @Test func aDecisionAboutAnotherAppDoesNotDisturbARead() throws {
        try sandbox.capture("note")
        sandbox.quit()
        let report = try sandbox.activity.ingest(from: Interrupted(
            base: sandbox.adapter, beforeRead: { try sandbox.allow("example.editor", "com.apple.Safari", "example.other") }))
        #expect(report.inserted == 1 && report.refusals.isEmpty)
    }
}

/// The owner's decision: tightening a rule stops new capture, and activity that
/// is already stored stays until the owner forgets it.
@Suite(.limited) struct TightenedRuleTests {
    let sandbox: CaptureSandbox
    init() throws { sandbox = try CaptureSandbox() }

    /// Captures the window, tightens the settings, and checks that the agent
    /// would now refuse the window for `reason` but the stored event stays.
    /// `isProven`: whether what the capture store keeps of it shows the reason.
    /// Then an activity store that never had the event does not take it either.
    private func expectKept(
        app: AppIdentity, _ window: WindowMetadata, refusedFor reason: ExclusionReason, isProven: Bool,
        before: (inout MinniConfig) -> Void = { _ in }, after: (inout MinniConfig) -> Void
    ) throws {
        try sandbox.allow(app.bundleID, change: before)
        try sandbox.capture("seen", app: app, window: window)
        #expect(try sandbox.ingest().inserted == 1)

        try sandbox.allow(app.bundleID, change: after)
        let gate = CaptureGate(config: try DataDirectory.loadConfig(at: sandbox.folder))
        guard case .excluded(reason) = gate.authorize(app: app, window: window) else {
            Issue.record("the agent would not refuse this window")
            return
        }
        let again = try sandbox.ingest()
        #expect(again.removed == 0 && again.skipped == (isProven ? 1 : 0) && again.failedInputs.isEmpty)
        #expect(try sandbox.events() == ["seen"])

        let fresh = try ActivityStore(directory: sandbox.root.appendingPathComponent("fresh"))
        #expect(try fresh.ingest(from: sandbox.adapter).inserted == (isProven ? 0 : 1))

        // Forget in the capture agent is what removes it.
        try sandbox.store().forgetApp(app.bundleID)
        #expect(try sandbox.ingest().removed == 1)
        #expect(try sandbox.activity.count() == 0)
    }
    private let editor = AppIdentity(bundleID: "example.editor", name: "Editor")
    private let safari = AppIdentity(bundleID: "com.apple.Safari", name: "Safari")

    // MARK: What a stored event can show

    @Test func anAppDeniedLater() throws {
        try expectKept(app: editor, WindowMetadata(title: "Draft"), refusedFor: .consentDenied, isProven: true, after: {
            $0.setDecision(bundleID: "example.editor", name: "Editor", .deny, source: .settings, now: 2)
        })
    }

    @Test func aSiteBlockedLater() throws {
        let page = "https://www.bank.example/"
        try expectKept(
            app: safari, WindowMetadata(title: "Bank", url: page, webAreaURLs: [page]), refusedFor: .domain, isProven: true,
            after: { $0.excludedDomains = ["bank.example"] })
    }

    // MARK: What it cannot show, because it was not stored

    @Test func aDocumentInAFolderProtectedLater() throws {
        try expectKept(
            app: editor, WindowMetadata(title: "Diary", documentPath: "/invented/protected/diary.txt"),
            refusedFor: .areas, isProven: false, after: { $0.areasRoot = "/invented/protected" })
    }

    @Test func aFrameFromASiteBlockedLater() throws {
        let page = "https://birds.example/"
        try expectKept(
            app: safari, WindowMetadata(title: "Birds", url: page, webAreaURLs: [page, "https://bank.example/frame"]),
            refusedFor: .domain, isProven: false, after: { $0.excludedDomains = ["bank.example"] })
    }

    @Test func aWebAppWhoseExceptionWasRemoved() throws {
        // The agent found out from the app itself that it can show web pages.
        try expectKept(
            app: AppIdentity(bundleID: "example.web", name: "Web App", webCapable: true), WindowMetadata(title: "Draft"),
            refusedFor: .pageNotReadable, isProven: false,
            before: { $0.notWebCapableBundleIDs = ["example.web"] }, after: { _ in })
    }
}
