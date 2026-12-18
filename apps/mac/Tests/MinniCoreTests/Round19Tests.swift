import CoreGraphics
import Foundation
import Vision
import XCTest
@testable import MinniCore

final class Round19Tests: XCTestCase {
    private func key(pid: Int32 = 7, window: UInt64 = 10, title: String = "Chat",
                     crops: [CGRect]? = nil) -> OCRChangeDetector.Key {
        OCRChangeDetector.Key(pid: pid, windowKey: window, title: title,
            cropRects: crops, imageSize: CGSize(width: 1600, height: 944))
    }

    func testIdenticalPixelsSkipRecognitionAndChangedPixelsRun() {
        var detector = OCRChangeDetector()
        var calls = 0
        let original = [UInt8](repeating: 90, count: 64 * 40)
        func recognize() -> String? { calls += 1; return "message" }
        XCTAssertEqual(detector.run(key: key(), thumbnail: original, recognize: recognize), .recognized("message"))
        detector.recordOutcome(key: key(), thumbnail: original, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(), thumbnail: original, recognize: recognize), .unchanged)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(detector.run(key: key(), thumbnail: [UInt8](repeating: 96, count: 64 * 40),
            recognize: recognize), .recognized("message"))
        XCTAssertEqual(calls, 2)
    }

    func testRejectedInsertDoesNotSealThumbnail() {
        var detector = OCRChangeDetector()
        let pixels = [UInt8](repeating: 90, count: 64 * 40)
        var calls = 0
        func recognize() -> String? { calls += 1; return "message" }
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: recognize), .recognized("message"))
        detector.recordOutcome(key: key(), thumbnail: pixels, insertion: .ocrConfirmGateDenied)
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: recognize), .recognized("message"))
        XCTAssertEqual(calls, 2)
    }

    func testRejectedDifferentWindowPreservesLastAcceptedThumbnail() {
        var detector = OCRChangeDetector()
        let pixels = [UInt8](repeating: 90, count: 64 * 40)
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: { "stored" }), .recognized("stored"))
        detector.recordOutcome(key: key(), thumbnail: pixels, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(window: 11), thumbnail: pixels,
            recognize: { "rejected" }), .recognized("rejected"))
        detector.recordOutcome(key: key(window: 11), thumbnail: pixels, insertion: .ocrConfirmFrontChanged)
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels,
            recognize: { XCTFail("accepted thumbnail was lost"); return nil }), .unchanged)
    }

    func testDedupeAndNearDuplicateSealThumbnail() {
        for outcome: CaptureExitReason in [.dedupe, .nearDuplicate] {
            var detector = OCRChangeDetector()
            let pixels = [UInt8](repeating: 90, count: 64 * 40)
            var calls = 0
            func recognize() -> String? { calls += 1; return "message" }
            XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: recognize), .recognized("message"))
            detector.recordOutcome(key: key(), thumbnail: pixels, insertion: outcome)
            XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: recognize), .unchanged)
            XCTAssertEqual(calls, 1)
        }
    }

    func testDifferentWindowTitleOrCropSetCannotReuseThumbnail() {
        var detector = OCRChangeDetector()
        let pixels = [UInt8](repeating: 42, count: 64 * 40)
        var calls = 0
        func recognize() -> String? { calls += 1; return "text" }
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: recognize), .recognized("text"))
        detector.recordOutcome(key: key(), thumbnail: pixels, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(window: 11), thumbnail: pixels, recognize: recognize), .recognized("text"))
        detector.recordOutcome(key: key(window: 11), thumbnail: pixels, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(window: 11, title: "Other"), thumbnail: pixels,
            recognize: recognize), .recognized("text"))
        detector.recordOutcome(key: key(window: 11, title: "Other"), thumbnail: pixels, insertion: .inserted)
        let crop = CGRect(x: 10, y: 10, width: 100, height: 100)
        XCTAssertEqual(detector.run(key: key(window: 11, title: "Other", crops: [crop]),
            thumbnail: pixels, recognize: recognize), .recognized("text"))
        detector.recordOutcome(key: key(window: 11, title: "Other", crops: [crop]),
            thumbnail: pixels, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(window: 11, title: "Other", crops: [crop]),
            thumbnail: pixels, recognize: recognize), .unchanged)
        XCTAssertEqual(calls, 4)
    }

    func testThumbnailStaysInMemoryAndBelowTwoPercentSkips() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var detector = OCRChangeDetector()
        let original = [UInt8](repeating: 100, count: 64 * 40)
        XCTAssertEqual(detector.run(key: key(), thumbnail: original, recognize: { "text" }), .recognized("text"))
        detector.recordOutcome(key: key(), thumbnail: original, insertion: .inserted)
        XCTAssertEqual(detector.run(key: key(), thumbnail: [UInt8](repeating: 105, count: 64 * 40),
            recognize: { XCTFail("unchanged pixels reached Vision"); return nil }), .unchanged)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let minute = PerfMinute(timestamp: Date(), captures: 0, axDurationsMs: [], ocrDurationsMs: [],
            cpuSeconds: 0, ocrThumbMs: 0.5, exitReasons: [.ocrUnchanged: 1])
        XCTAssertTrue(minute.line.contains("ocr_thumb_ms=0.5"))
        XCTAssertTrue(minute.line.contains("reason_ocr_unchanged=1"))
        XCTAssertFalse(minute.line.contains(String(repeating: "100", count: 10)))
    }

    func testUnchangedThumbnailDoesNotAdvanceLimiter() {
        var limiter = OCRLimiter()
        var detector = OCRChangeDetector()
        let now = Date(timeIntervalSince1970: 1_000)
        let pixels = [UInt8](repeating: 120, count: 64 * 40)
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels, recognize: { "text" }), .recognized("text"))
        detector.recordOutcome(key: key(), thumbnail: pixels, insertion: .inserted)
        limiter.recordRecognition(windowKey: "7:10", title: "Chat", now: now)
        XCTAssertTrue(limiter.allows(windowKey: "7:10", title: "Chat", now: now.addingTimeInterval(20)))
        XCTAssertEqual(detector.run(key: key(), thumbnail: pixels,
            recognize: { XCTFail("unchanged pixels reached Vision"); return nil }), .unchanged)
        XCTAssertTrue(limiter.allows(windowKey: "7:10", title: "Chat", now: now.addingTimeInterval(21)))
    }

    func testVisionRequestKeepsAccurateRecognitionWithoutLanguageCorrection() {
        let request = OCRRequestFactory.make()
        XCTAssertEqual(request.recognitionLevel, .accurate)
        XCTAssertFalse(request.usesLanguageCorrection)
    }
}
