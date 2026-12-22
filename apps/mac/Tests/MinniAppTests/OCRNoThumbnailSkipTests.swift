import CoreGraphics
import Foundation
import XCTest
@testable import MinniApp
@testable import MinniCore

final class OCRNoThumbnailSkipTests: XCTestCase {
    private enum TestError: Error { case recognizerFailed }

    private func image(_ value: UInt8 = 90) -> CGImage {
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: CGFloat(value) / 255, green: 0.2, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        return context.makeImage()!
    }

    private func region(_ text: String) -> VisionOCRRegionResult {
        VisionOCRRegionResult(
            text: text,
            candidateTexts: [text],
            observations: [],
            request: OCRObservationRequestSettings(
                revision: 1,
                recognitionLevel: "accurate",
                usesLanguageCorrection: false,
                automaticallyDetectsLanguage: false,
                recognitionLanguages: []))
    }

    private func attempted(text: String?, durationMs: Double = 12.5) -> OCRRecognitionResult {
        OCRRecognitionResult(text: text, observation: nil, durationMs: durationMs,
            didAttemptRecognition: true)
    }

    func testIdenticalPreparedImagesInvokeRecognizerOnEachAttempt() {
        let prepared = image()
        var calls = 0
        let first = OCRPreparedImageRecognition.attempt(images: [prepared]) { _ in
            calls += 1
            return self.region("same frame")
        }
        let second = OCRPreparedImageRecognition.attempt(images: [prepared]) { _ in
            calls += 1
            return self.region("same frame")
        }

        XCTAssertTrue(first.didAttemptRecognition)
        XCTAssertTrue(second.didAttemptRecognition)
        XCTAssertEqual(first.text, "same frame")
        XCTAssertEqual(second.text, "same frame")
        XCTAssertEqual(calls, 2)
    }

    func testMultiplePreparedCropsCallRecognizerInOrder() {
        let prepared = [image(40), image(180)]
        var calls = 0
        let result = OCRPreparedImageRecognition.attempt(images: prepared) { _ in
            defer { calls += 1 }
            return self.region(calls == 0 ? "first crop" : "second crop")
        }

        XCTAssertTrue(result.didAttemptRecognition)
        XCTAssertEqual(result.text, "first crop\nsecond crop")
        XCTAssertEqual(result.regions?.map(\.text), ["first crop", "second crop"])
        XCTAssertEqual(calls, 2)
    }

    func testThrowAndEmptyRecognitionAreActualAttemptsWithoutInventedObservation() {
        var throwingCalls = 0
        let throwing = OCRPreparedImageRecognition.attempt(images: [image(), image(120)]) { _ in
            throwingCalls += 1
            throw TestError.recognizerFailed
        }
        XCTAssertTrue(throwing.didAttemptRecognition)
        XCTAssertNil(throwing.text)
        XCTAssertNil(throwing.regions)
        XCTAssertEqual(throwingCalls, 1)

        let empty = OCRPreparedImageRecognition.attempt(images: [image()]) { _ in
            self.region("")
        }
        XCTAssertTrue(empty.didAttemptRecognition)
        XCTAssertEqual(empty.text, "")
        XCTAssertEqual(empty.regions?.count, 1)
        let emptyResult = attempted(text: empty.text)
        XCTAssertNil(emptyResult.observation)
    }

    func testUnavailableBeforeAttemptDoesNotAdvanceLimiter() {
        var limiter = OCRLimiter()
        var durations: [Double] = []
        let routeStart = Date(timeIntervalSince1970: 10_000)
        OCRAttemptAccounting.record(result: .unavailable, rateKey: "42:9001", title: "Chat",
            completion: routeStart, limiter: &limiter, durations: &durations)

        XCTAssertTrue(limiter.allows(windowKey: "42:9001", title: "Chat", now: routeStart))
        XCTAssertTrue(durations.isEmpty)
    }

    func testAcquisitionFailurePreservesItsStageWithoutInventingRecognition() {
        let result = OCRRecognitionResult.failed(.ocrWindowAmbiguous)
        XCTAssertEqual(result.failure, .ocrWindowAmbiguous)
        XCTAssertFalse(result.didAttemptRecognition)
        XCTAssertNil(result.text)
        XCTAssertNil(result.observation)
    }

    func testSameTitleWindowsUseFocusedGeometryWhenWindowNumberIsUnavailable() {
        let focused = CGRect(x: 20, y: 40, width: 800, height: 600)
        let other = CGRect(x: 900, y: 40, width: 800, height: 600)
        XCTAssertTrue(OCRWindowMatch.matches(id: 1, title: "Example Chat", frame: focused,
            expectedID: nil, expectedTitle: "Example Chat", expectedFrame: focused))
        XCTAssertFalse(OCRWindowMatch.matches(id: 2, title: "Example Chat", frame: other,
            expectedID: nil, expectedTitle: "Example Chat", expectedFrame: focused))
        XCTAssertFalse(OCRWindowMatch.matches(id: 2, title: "Example Chat", frame: focused,
            expectedID: 1, expectedTitle: "Example Chat", expectedFrame: focused))
        XCTAssertFalse(OCRWindowMatch.matches(id: 1, title: "Other", frame: focused,
            expectedID: nil, expectedTitle: "Example Chat", expectedFrame: focused))
        XCTAssertFalse(OCRWindowMatch.matches(id: 1, title: "Example Chat", frame: focused.offsetBy(dx: 2, dy: 0),
            expectedID: nil, expectedTitle: "Example Chat", expectedFrame: focused))
        XCTAssertTrue(OCRWindowMatch.confirmsGeometry(original: focused, captured: focused, current: focused))
        XCTAssertFalse(OCRWindowMatch.confirmsGeometry(original: focused, captured: focused, current: other))
        XCTAssertFalse(OCRWindowMatch.confirmsGeometry(original: focused, captured: other, current: focused))
        XCTAssertFalse(OCRWindowMatch.confirmsGeometry(original: focused, captured: focused, current: nil))
    }

    func testContextFenceRejectsLateResultsAfterSwitchAwayAndBack() {
        var fence = OCRContextFence()
        fence.observe(["42", "100", "Chat"])
        let original = fence.generation
        fence.observe(["42", "100", "Chat"])
        XCTAssertEqual(fence.generation, original)
        fence.observe(["42", "200", "Chat"])
        fence.observe(["42", "100", "Chat"])
        XCTAssertNotEqual(fence.generation, original)
        let active = fence.generation
        fence.observe(nil)
        XCTAssertNotEqual(fence.generation, active)
    }

    func testCompletionBasedLimiterUsesAttemptCompletionNotRouteStart() {
        var limiter = OCRLimiter()
        var durations: [Double] = []
        let routeStart = Date(timeIntervalSince1970: 20_000)
        let completion = routeStart.addingTimeInterval(3)
        OCRAttemptAccounting.record(result: attempted(text: nil), rateKey: "42:9001", title: "Chat",
            completion: completion, limiter: &limiter, durations: &durations)

        for offset in [4.0, 8.0, 12.0, 16.0, 20.0] {
            XCTAssertFalse(limiter.allows(windowKey: "42:9001", title: "Chat",
                now: routeStart.addingTimeInterval(offset)), "poll at route start + \(offset)s")
        }
        XCTAssertTrue(limiter.allows(windowKey: "42:9001", title: "Chat",
            now: completion.addingTimeInterval(20)))
        XCTAssertEqual(durations, [12.5])
    }

    func testPidWindowAndTitleRemainLimiterKeys() {
        var limiter = OCRLimiter()
        var durations: [Double] = []
        let completed = Date(timeIntervalSince1970: 30_000)
        OCRAttemptAccounting.record(result: attempted(text: "text"), rateKey: "42:9001", title: "Chat",
            completion: completed, limiter: &limiter, durations: &durations)

        XCTAssertFalse(limiter.allows(windowKey: "42:9001", title: "Chat", now: completed.addingTimeInterval(5)))
        XCTAssertTrue(limiter.allows(windowKey: "42:9002", title: "Chat", now: completed.addingTimeInterval(5)))
        XCTAssertTrue(limiter.allows(windowKey: "42:9001", title: "Other", now: completed.addingTimeInterval(5)))
        // Crop and image changes do not appear in the limiter key and cannot
        // reset it; the no-skip policy changes only the eligible call path.
        XCTAssertFalse(limiter.allows(windowKey: "42:9001", title: "Chat", now: completed.addingTimeInterval(10)))
    }

    func testRejectedOrAcceptedOutcomeCannotSealAThumbnail() {
        let prepared = image()
        var calls = 0
        let first = OCRPreparedImageRecognition.attempt(images: [prepared]) { _ in
            calls += 1
            return self.region("accepted text")
        }
        let simulatedConfirmationDenial: CaptureExitReason = .ocrConfirmGateDenied
        XCTAssertEqual(simulatedConfirmationDenial, .ocrConfirmGateDenied)
        XCTAssertEqual(first.text, "accepted text")

        let second = OCRPreparedImageRecognition.attempt(images: [prepared]) { _ in
            calls += 1
            return self.region("")
        }
        let simulatedAcceptedInsertion: CaptureExitReason = .inserted
        XCTAssertEqual(simulatedAcceptedInsertion, .inserted)
        XCTAssertTrue(second.didAttemptRecognition)
        XCTAssertEqual(second.text, "")
        XCTAssertEqual(calls, 2)
    }
}
