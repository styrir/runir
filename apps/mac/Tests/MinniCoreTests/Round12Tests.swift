import CoreGraphics
import Foundation
import XCTest
@testable import MinniCore

private final class CountingSessionProbe: CaptureLockProbe, @unchecked Sendable {
    private(set) var calls = 0
    var isLockedOrScreenSaving: Bool { calls += 1; return false }
}

private struct FiftyNodeAX: AXElementSource {
    func role(_ element: Int) -> String { element == 0 ? "AXWindow" : "AXGroup" }
    func subrole(_ element: Int) -> String { "" }
    func value(_ element: Int, key: String) -> String? { nil }
    func childCount(_ element: Int) -> Int? { element == 0 ? 49 : 0 }
    func children(_ element: Int, limit: Int) -> [Int] { element == 0 ? Array(1...min(limit, 49)) : [] }
}

final class Round12Tests: XCTestCase {
    func testFiftyNodeWalkDoesNotCallDirectSessionProbePerRead() {
        let direct = CountingSessionProbe()
        let stop = CaptureStopSignal()
        XCTAssertFalse(direct.isLockedOrScreenSaving) // capture-tick boundary
        let budget = AXCaptureBudget(limits: .init(maxNodes: 60, maxSeconds: 1),
            uptime: { 0 }, shouldStop: { stop.stopped() })
        let result = AXCaptureTraversal.metadata(root: 0, source: FiftyNodeAX(), budget: budget)
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.nodesVisited, 50)
        XCTAssertEqual(direct.calls, 1)
        stop.update { $0.locked = true }
        XCTAssertFalse(budget.allowsRead, "a notification latch still interrupts a walk")
        XCTAssertEqual(direct.calls, 1)
    }

    func testFocusQueryHasSeparateFiftyMillisecondTimeout() {
        XCTAssertEqual(AXFocusCheck.focusedElementTimeoutSeconds, 0.05)
        XCTAssertEqual(AXFocusCheck.messagingTimeoutSeconds, 0.015)
        XCTAssertEqual(AXFocusCheck.budgetSeconds, 0.03)
    }

    func testCropMappingForWideTallAndRetinaWindows() throws {
        let cases: [(CGRect, CGFloat, CGRect, CGSize, CGRect)] = [
            (CGRect(x: 10, y: 20, width: 2560, height: 1000), 1,
             CGRect(x: 266, y: 180, width: 640, height: 320),
             CGSize(width: 1600, height: 625), CGRect(x: 162, y: 102, width: 396, height: 196)),
            (CGRect(x: 10, y: 20, width: 900, height: 1600), 1,
             CGRect(x: 110, y: 220, width: 400, height: 400),
             CGSize(width: 675, height: 1200), CGRect(x: 77, y: 152, width: 296, height: 296)),
            (CGRect(x: 10, y: 20, width: 2560, height: 1000), 2,
             CGRect(x: 266, y: 180, width: 640, height: 320),
             CGSize(width: 1600, height: 625), CGRect(x: 162, y: 102, width: 396, height: 196))
        ]
        for (window, backing, checked, imageSize, expected) in cases {
            let request = try XCTUnwrap(OCRCaptureSize.make(windowSize: window.size, backingScale: backing))
            XCTAssertEqual(request.imageSize, imageSize)
            XCTAssertEqual(OCRCropPolicy.rects(checkedFrames: [checked], windowFrame: window,
                request: request, imageSize: imageSize), [expected])
        }
    }

    func testImageSizeMismatchNeverCallsRecognizer() throws {
        let window = CGRect(x: 0, y: 0, width: 2560, height: 1000)
        let request = try XCTUnwrap(OCRCaptureSize.make(windowSize: window.size, backingScale: 1))
        var cropCalls = 0, recognizerCalls = 0
        let result = try OCRCropPipeline.recognizeChecked(image: 0,
            checkedFrames: [CGRect(x: 256, y: 160, width: 640, height: 320)],
            windowFrame: window, request: request, imageSize: CGSize(width: 1600, height: 1200),
            crop: { image, _ in cropCalls += 1; return image },
            recognize: { _ in recognizerCalls += 1; return "unwanted" })
        XCTAssertNil(result)
        XCTAssertEqual(cropCalls, 0)
        XCTAssertEqual(recognizerCalls, 0)
    }
}
