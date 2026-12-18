import Foundation
import XCTest
@testable import MinniCore

final class Round21Tests: XCTestCase {
    func testMenuStateFollowsReadableOutcomes() {
        for outcome: CaptureExitReason in [.inserted, .insertedKeyframe, .insertedDelta,
                                           .dedupe, .nearDuplicate, .textMarker,
                                           .ocrUnchanged, .ocrInserted] {
            XCTAssertEqual(MenuCaptureState.afterRead(outcome, appName: "Editor"), .capturing("Editor"), "\(outcome)")
        }
        XCTAssertEqual(MenuCaptureState.afterRead(.noText, appName: "Editor"), .noContent)
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrEmpty, appName: "Editor"), .noContent)
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrDeniedInventory, appName: "Editor"), .captureUnavailable)
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrNoPermission, appName: "Editor"), .screenRecordingPermission)
        XCTAssertEqual(MenuCaptureState.afterRead(.noText, appName: "Editor", textObtained: true), .capturing("Editor"))
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrEmpty, appName: "Editor", textObtained: true), .capturing("Editor"))
        for outcome: CaptureExitReason in [.excludedApp, .privateWindow, .excludedDomain,
                                           .secureField, .axPermission, .stopped, .insertFailed] {
            XCTAssertNil(MenuCaptureState.afterRead(outcome, appName: "Editor"), "\(outcome)")
        }
    }

    func testPendingOCRPreservesTheCompletedOutcome() {
        let firstPoll = MenuCaptureState.afterRead(.ocrScheduled, appName: "Chat")
        XCTAssertEqual(firstPoll, .checking("Chat"))
        let nextPoll = MenuCaptureState.afterRead(.ocrRateLimited, appName: "Chat", textObtained: false)
        XCTAssertEqual(nextPoll, .checking("Chat"))
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrUnchanged, appName: "Chat"), .capturing("Chat"))
        var state = MenuCaptureState.captureUnavailable
        for outcome: CaptureExitReason in [.ocrScheduled, .ocrRateLimited] {
            if case .checking(let name) = MenuCaptureState.afterRead(outcome, appName: "Chat") {
                state = state.pendingRead(appName: name)
            }
            XCTAssertEqual(state, .captureUnavailable)
        }
        for protected: MenuCaptureState in [.stopped, .paused(Date()), .permission, .passwordField, .excluded("Chat")] {
            XCTAssertEqual(protected.pendingRead(appName: "Chat"), .checking("Chat"))
        }
        XCTAssertEqual(MenuCaptureState.capturing("Chat").pendingRead(appName: "Chat"), .capturing("Chat"))
        XCTAssertEqual(MenuCaptureState.capturing("Other").pendingRead(appName: "Chat"), .checking("Chat"))
    }

    func testAcquisitionFailuresDoNotClaimEmptyRecognition() {
        for outcome: CaptureExitReason in [.ocrWindowMissing, .ocrWindowAmbiguous, .ocrScaleUnavailable,
                                           .ocrImageSizeMismatch, .ocrCropMismatch, .ocrCaptureFailed] {
            XCTAssertEqual(MenuCaptureState.afterRead(outcome, appName: "Chat"), .captureUnavailable)
        }
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrRecognitionFailed, appName: "Chat"), .recognitionFailed)
        XCTAssertEqual(MenuCaptureState.afterRead(.ocrEmpty, appName: "Chat"), .noContent)
    }

    func testFrontAppChangeClearsPriorAppsStatus() {
        XCTAssertEqual(MenuCaptureState.capturing("Editor").frontChanged(to: "Chat"), .checking("Chat"))
        XCTAssertEqual(MenuCaptureState.excluded("Editor").frontChanged(to: "Chat"), .checking("Chat"))
        XCTAssertEqual(MenuCaptureState.checking("Chat").line, "Checking · Chat")
        XCTAssertEqual(MenuCaptureState.passwordField.frontChanged(to: "Chat"), .checking("Chat"))
        XCTAssertEqual(MenuCaptureState.permission.frontChanged(to: "Chat"), .permission)
    }

    func testSiteExclusionOnlyForDeclaredBrowserWithHost() throws {
        func bundle(_ name: String, http: Bool, html: Bool, engine: Bool = false) throws -> URL {
            let url = try temporary(self).appendingPathComponent("\(name).app")
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            var info: [String: Any] = [:]
            if http { info["CFBundleURLTypes"] = [["CFBundleURLSchemes": ["https"]]] }
            if html { info["CFBundleDocumentTypes"] = [["LSItemContentTypes": ["public.html"]]] }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            if engine {
                try FileManager.default.createDirectory(at: contents.appendingPathComponent("Frameworks/Electron Framework.framework"), withIntermediateDirectories: true)
            }
            return url
        }
        let browser = WebCapability.classify(bundle: try bundle("Browser", http: true, html: true))
        XCTAssertTrue(browser.browserDocumentHandler)
        let browserApp = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: browser.webCapable,
                                     browserDocumentHandler: browser.browserDocumentHandler)
        XCTAssertTrue(MenuSiteExclusion.showsSiteItem(app: browserApp, host: "example.test"))
        XCTAssertFalse(MenuSiteExclusion.showsSiteItem(app: browserApp, host: nil))

        let desktop = WebCapability.classify(bundle: try bundle("Desktop", http: false, html: false, engine: true))
        XCTAssertTrue(desktop.webCapable)
        XCTAssertFalse(desktop.browserDocumentHandler)
        let desktopApp = AppIdentity(bundleID: "test.desktop", name: "Desktop", webCapable: desktop.webCapable,
                                     browserDocumentHandler: desktop.browserDocumentHandler)
        XCTAssertFalse(MenuSiteExclusion.showsSiteItem(app: desktopApp, host: "example.test"))

        let handlerOnly = WebCapability.classify(bundle: try bundle("Handler", http: true, html: false))
        XCTAssertFalse(handlerOnly.browserDocumentHandler)
        XCTAssertFalse(MenuSiteExclusion.showsSiteItem(app: AppIdentity(bundleID: "test.handler", name: "Handler",
            webCapable: true, browserDocumentHandler: handlerOnly.browserDocumentHandler), host: "example.test"))
    }

    func testLatestLookupUsesAccessTimestampForEachConsumer() throws {
        let store = try EventStore(directory: temporary(self))
        XCTAssertTrue(try store.latestAccessTimes(consumerIDs: ["agent-a", "agent-b"]).isEmpty)
        let before = Clock.milliseconds()
        try store.log(consumer: "agent-a", tool: "timeline", start: nil, end: nil, count: 0, withheld: 0)
        try store.log(consumer: "agent-b", tool: "search", start: nil, end: nil, count: 0, withheld: 0)
        try store.log(consumer: "agent-a", tool: "search", start: nil, end: nil, count: 0, withheld: 0)
        let latest = try store.latestAccessTimes(consumerIDs: ["agent-a", "agent-b"])
        XCTAssertEqual(latest.count, 2)
        XCTAssertNotNil(latest["agent-a"])
        XCTAssertNotNil(latest["agent-b"])
        XCTAssertGreaterThanOrEqual(latest["agent-a"] ?? 0, latest["agent-b"] ?? 0)
        XCTAssertGreaterThanOrEqual(latest["agent-b"] ?? 0, before)
        XCTAssertLessThanOrEqual(latest["agent-a"] ?? .max, Clock.milliseconds())
    }

    func testAgentsMenuCapsRecentRowsAndExcludesTokenValues() throws {
        let directory = try temporary(self)
        let registry = try ConsumerRegistry(directory: directory)
        let (consumer, token) = try registry.add(client: "codex", provider: "openai",
            tiers: ["summaries", "raw"], local: false, termsNote: "synthetic test approval",
            reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000))
        let store = try EventStore(directory: directory)
        for index in 0..<7 {
            try store.log(consumer: consumer.id, tool: "lookup-\(index)", start: nil, end: nil,
                          count: index, withheld: 0)
        }
        let registered = MenuAgentRows.registrations(try registry.list(), latest: try store.latestAccessTimes(consumerIDs: [consumer.id]),
                                                      time: { _ in "12:34" })
        let recent = MenuAgentRows.recent(try store.recentAccessRecords(limit: 20),
                                          names: [consumer.id: consumer.client], time: { _ in "12:34" })
        XCTAssertEqual(registered, ["codex · summaries + raw · last lookup 12:34"])
        XCTAssertEqual(recent.count, 5)
        XCTAssertTrue(recent.first?.contains("lookup-6") == true)
        XCTAssertTrue(recent.last?.contains("lookup-2") == true)
        XCTAssertFalse((registered + recent).contains { $0.contains(token) || $0.contains(consumer.tokenHash) })
    }
}
