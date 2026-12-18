import Foundation
import XCTest
@testable import MinniCore

final class Round16Tests: XCTestCase {
    private func checked(_ complete: Bool = true, support: [AXPredicateSupport: Int] = [.supported: 1]) -> AXMetadataResult {
        AXMetadataResult(urls: ["https://example.org", "https://frame.example.org"], complete: complete,
            predicateCounts: support)
    }

    func testMarkerTextInsertsWithoutWalkOrOCR() throws {
        let permission = AXWebTextPipeline.permissions(metadata: checked(), rootCount: 1)
        XCTAssertTrue(permission.marker)
        var markerCalls = 0, walkCalls = 0, ocrCalls = 0
        let result = AXWebTextPipeline.select(roots: [1], markerAllowed: permission.marker,
            walkAllowed: permission.walk, marker: { _ in markerCalls += 1; return .text("Visible page text") },
            walk: { walkCalls += 1; return "walk text" })
        if result.needsOCR { ocrCalls += 1 }
        XCTAssertEqual(markerCalls, 1)
        XCTAssertEqual(walkCalls, 0)
        XCTAssertEqual(ocrCalls, 0)
        XCTAssertEqual(result.source, .textMarker)
        let dir = try temporaryBeforeConsent(self)
        let store = try EventStore(directory: dir)
        let gate = CaptureGate(config: try DataDirectory.loadConfig(at: dir))
        let app = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)
        let window = WindowMetadata(title: "Window", url: "https://example.org",
            webAreaURLs: checked().urls)
        let safe = TextMask.credentials(try XCTUnwrap(result.text))
        let content = try XCTUnwrap(gate.capture(app: app, window: window, read: { _ in safe }))
        let input = EventInput(ts: 1_000, app: app.name, bundleID: app.bundleID,
            windowTitle: window.title, url: window.url, kind: "ax", text: safe)
        XCTAssertTrue(try store.insertCapturedEvent(input, content: content))
        XCTAssertEqual(try store.item(id: input.id)?.text, "Visible page text")
    }

    func testMarkerErrorFallsBackToConfinedWalk() {
        var walks = 0
        let result = AXWebTextPipeline.select(roots: [1], markerAllowed: true, walkAllowed: true,
            marker: { _ in .error }, walk: { walks += 1; return "Walked page text" })
        XCTAssertEqual(result.text, "Walked page text")
        XCTAssertEqual(result.source, .walk)
        XCTAssertEqual(result.markerErrors, 1)
        XCTAssertEqual(walks, 1)
        XCTAssertFalse(result.needsOCR)
    }

    func testBothAXReadsShortAllowOCRAtTwentySecondsOrTitleChange() {
        let result = AXWebTextPipeline.select(roots: [1], markerAllowed: true, walkAllowed: true,
            marker: { _ in .text("") }, walk: { "ab" })
        XCTAssertTrue(result.needsOCR)
        var limiter = OCRLimiter()
        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(limiter.allows(windowKey: "window", title: "Page", now: now))
        limiter.recordRecognition(windowKey: "window", title: "Page", now: now)
        XCTAssertFalse(limiter.allows(windowKey: "window", title: "Page", now: now.addingTimeInterval(19)))
        XCTAssertTrue(limiter.allows(windowKey: "window", title: "Page", now: now.addingTimeInterval(20)))
        XCTAssertTrue(limiter.allows(windowKey: "window", title: "New page", now: now.addingTimeInterval(1)))
    }

    func testIncompleteOrFailedFrameSearchNeverReadsMarker() {
        for metadata in [checked(false), checked(true, support: [.error: 1]),
                         checked(true, support: [:])] {
            let permission = AXWebTextPipeline.permissions(metadata: metadata, rootCount: 1)
            XCTAssertFalse(permission.marker)
            var markerCalls = 0
            let result = AXWebTextPipeline.select(roots: [1], markerAllowed: permission.marker,
                walkAllowed: permission.walk, marker: { _ in markerCalls += 1; return .text("unapproved") },
                walk: { permission.walk ? "Gated walk text" : nil })
            XCTAssertEqual(markerCalls, 0)
            XCTAssertFalse(result.text?.contains("unapproved") ?? false)
        }
    }

    func testBulletRunsAreFixedLengthMaskedBeforeInsert() {
        XCTAssertEqual(TextMask.credentials("a •• b ••••• c ●●● d •●• e"),
            "a •• b [masked] c [masked] d [masked] e")
        XCTAssertEqual(TextMask.credentials("password=secret\n••••"),
            "[masked:secret-value]\n[masked]")
    }

    func testMarkerStringTruncatesAtSixtyThousandCharacters() {
        let result = AXWebTextPipeline.select(roots: [1], markerAllowed: true, walkAllowed: true,
            marker: { _ in .text(String(repeating: "a", count: 60_001)) },
            walk: { XCTFail("walk should not run"); return nil })
        XCTAssertEqual(result.text?.count, 60_000)
        XCTAssertEqual(result.markerTruncated, 1)
    }

    func testPerfFieldsContainOnlyCounters() {
        let minute = PerfMinute(timestamp: Date(timeIntervalSince1970: 0), captures: 1,
            axDurationsMs: [3], ocrDurationsMs: [], cpuSeconds: 0.1,
            textMarkerMs: 2.8, textMarkerErrors: 1, textMarkerTruncated: 1,
            exitReasons: [.textMarker: 1])
        for field in ["reason_ax_textmarker=1", "textmarker_ms=2.8", "textmarker_errors=1",
                      "textmarker_truncated=1", "ocr_ms=0.0", "cpu_s=0.100"] {
            XCTAssertTrue(minute.line.contains(field), field)
        }
        for secret in ["Visible page text", "https://example.org", "password"] {
            XCTAssertFalse(minute.line.contains(secret))
        }
    }
}
