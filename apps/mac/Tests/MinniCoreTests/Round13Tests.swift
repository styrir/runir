import CoreGraphics
import XCTest
@testable import MinniCore

final class Round13Tests: XCTestCase {
    func testCappedRequestsAndCropsStayStrictlyInsideGatedFrames() throws {
        let cases: [(CGSize, CGFloat, CGSize)] = [
            (CGSize(width: 1728, height: 1117), 1, CGSize(width: 1600, height: 1034)),
            (CGSize(width: 1728, height: 1117), 2, CGSize(width: 1600, height: 1034)),
            (CGSize(width: 2560, height: 1440), 1, CGSize(width: 1600, height: 900)),
            (CGSize(width: 2560, height: 1440), 2, CGSize(width: 1600, height: 900)),
            (CGSize(width: 1512, height: 982), 1, CGSize(width: 1512, height: 982)),
            (CGSize(width: 1512, height: 982), 2, CGSize(width: 1600, height: 1039)),
            (CGSize(width: 1440, height: 900), 1, CGSize(width: 1440, height: 900)),
            (CGSize(width: 1440, height: 900), 2, CGSize(width: 1600, height: 1000)),
            (CGSize(width: 1601, height: 1199), 1, CGSize(width: 1600, height: 1198)),
            (CGSize(width: 1601, height: 1199), 2, CGSize(width: 1600, height: 1198)),
            (CGSize(width: 2999, height: 1001), 1, CGSize(width: 1600, height: 534)),
            (CGSize(width: 2999, height: 1001), 2, CGSize(width: 1600, height: 534))
        ]
        for (size, backingScale, expectedSize) in cases {
            let request = try XCTUnwrap(OCRCaptureSize.make(windowSize: size, backingScale: backingScale))
            XCTAssertEqual(request.imageSize, expectedSize, "\(size) at \(backingScale)x")

            let window = CGRect(origin: CGPoint(x: 11.25, y: 23.5), size: size)
            let checked = CGRect(x: window.minX + 113.3, y: window.minY + 97.7,
                                 width: size.width / 3, height: size.height / 3)
            let rect = try XCTUnwrap(OCRCropPolicy.rects(checkedFrames: [checked], windowFrame: window,
                request: request, imageSize: request.imageSize)?.first)
            let fx = request.imageSize.width / window.width
            let fy = request.imageSize.height / window.height
            XCTAssertGreaterThan(window.minX + rect.minX / fx, checked.minX)
            XCTAssertGreaterThan(window.minY + rect.minY / fy, checked.minY)
            XCTAssertLessThan(window.minX + rect.maxX / fx, checked.maxX)
            XCTAssertLessThan(window.minY + rect.maxY / fy, checked.maxY)
            XCTAssertGreaterThanOrEqual(rect.minX, 0)
            XCTAssertGreaterThanOrEqual(rect.minY, 0)
            XCTAssertLessThanOrEqual(rect.maxX, request.imageSize.width)
            XCTAssertLessThanOrEqual(rect.maxY, request.imageSize.height)
        }
    }

    func testEmptyInsetCropsAreDropped() throws {
        let window = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let request = try XCTUnwrap(OCRCaptureSize.make(windowSize: window.size, backingScale: 1))
        let tiny = CGRect(x: 100, y: 100, width: 1, height: 1)
        XCTAssertEqual(OCRCropPolicy.rects(checkedFrames: [tiny], windowFrame: window,
            request: request, imageSize: request.imageSize), [])
        var calls = 0
        let result = try OCRCropPipeline.recognizeChecked(image: 0, checkedFrames: [tiny],
            windowFrame: window, request: request, imageSize: request.imageSize,
            crop: { image, _ in calls += 1; return image },
            recognize: { _ in calls += 1; return "unwanted" })
        XCTAssertNil(result)
        XCTAssertEqual(calls, 0)
    }
}
