import CoreGraphics
import Foundation
import XCTest
@testable import MinniCore

private final class Round11AX: AXElementSource {
    struct Node {
        let role: String
        let url: String?
        let text: String?
        let document: String?
        let children: [Int]
    }
    let nodes: [Node]
    var contentReads: [Int] = []
    var childRequests: [Int] = []
    init(_ nodes: [Node]) { self.nodes = nodes }
    func role(_ element: Int) -> String { nodes[element].role }
    func subrole(_ element: Int) -> String { "" }
    func value(_ element: Int, key: String) -> String? {
        switch key {
        case "AXURL": return nodes[element].url
        case "AXDocument": return nodes[element].document
        default:
            contentReads.append(element)
            return nodes[element].text
        }
    }
    func children(_ element: Int, limit: Int) -> [Int] {
        childRequests.append(element)
        return Array(nodes[element].children.prefix(limit))
    }
    func childCount(_ element: Int) -> Int? { nodes[element].children.count }
    func frameSearch(_ element: Int) -> AXFrameSearch<Int> { .supported([]) }
}

final class Round11Tests: XCTestCase {
    private let browser = AppIdentity(bundleID: "test.browser", name: "Browser", webCapable: true)
    private func budget(_ nodes: Int = 400) -> AXCaptureBudget {
        AXCaptureBudget(limits: .init(maxNodes: nodes, maxSeconds: 0.15), uptime: { 0 }, shouldStop: { false })
    }
    private func window(_ result: AXMetadataResult) -> WindowMetadata {
        .init(title: "Window", url: result.primaryURL, webAreaURLs: result.urls,
              metadataComplete: result.complete, unreadableWebAreaURL: result.unreadableURL)
    }
    func testNoValueFocusFallsBackToTwoCheckedAreasAndConfinesAXText() {
        let fake = Round11AX([
            .init(role: "AXWindow", url: nil, text: "unchecked window", document: nil, children: [1, 3, 5]),
            .init(role: "AXWebArea", url: "https://example.org", text: nil, document: nil, children: [2]),
            .init(role: "AXStaticText", url: nil, text: "first page", document: nil, children: []),
            .init(role: "AXWebArea", url: "https://safe.org", text: nil, document: nil, children: [4]),
            .init(role: "AXStaticText", url: nil, text: "second page", document: nil, children: []),
            .init(role: "AXTextField", url: nil, text: "unchecked side panel", document: nil, children: [])
        ])
        let focusedElement: Int? = nil // AXFocusedUIElement returned noValue.
        XCTAssertNil(focusedElement)
        var roots: [Int] = []
        let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(),
            onTopLevelWebArea: { roots.append($0) })
        XCTAssertEqual(roots, [1, 3])
        XCTAssertNil(CaptureGate(config: MinniConfig()).checkWindow(window(result), app: browser))
        let text = roots.compactMap { AXCaptureTraversal.walk(root: $0, source: fake, budget: budget()) }.joined(separator: "\n")
        XCTAssertTrue(text.contains("first page"))
        XCTAssertTrue(text.contains("second page"))
        XCTAssertFalse(text.contains("unchecked"))
        XCTAssertFalse(fake.contentReads.contains(0))
        XCTAssertFalse(fake.contentReads.contains(5))
    }
    func testExcludedFallbackAreaDeniesAllAndIncompleteSkips() {
        let fake = Round11AX([
            .init(role: "AXWindow", url: nil, text: nil, document: nil, children: [1, 2]),
            .init(role: "AXWebArea", url: "https://example.org", text: "allowed", document: nil, children: []),
            .init(role: "AXWebArea", url: "https://paypal.com/pay", text: "denied", document: nil, children: [])
        ])
        let result = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget())
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(window(result), app: browser), .domain)
        XCTAssertTrue(fake.contentReads.isEmpty)
        let incomplete = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(2))
        XCTAssertFalse(incomplete.complete)
        XCTAssertEqual(CaptureGate(config: MinniConfig()).checkWindow(window(incomplete), app: browser), .incompleteMetadata)
    }
    func testOCRRectsAreSeparateAndExcludeSidePanel() {
        let window = CGRect(x: 100, y: 200, width: 800, height: 600)
        let checked = [CGRect(x: 120, y: 220, width: 200, height: 200),
                       CGRect(x: 600, y: 220, width: 200, height: 200)]
        let request = OCRCaptureSize.make(windowSize: window.size, backingScale: 1)!
        let rects = OCRCropPolicy.rects(checkedFrames: checked, windowFrame: window,
            request: request, imageSize: request.imageSize)
        XCTAssertEqual(rects, [CGRect(x: 22, y: 22, width: 196, height: 196),
                               CGRect(x: 502, y: 22, width: 196, height: 196)])
        let uncheckedPanel = CGPoint(x: 360, y: 120)
        XCTAssertFalse(rects?.contains(where: { $0.contains(uncheckedPanel) }) ?? true)
        var croppedRects: [CGRect] = []
        var recognizedImages: [Int] = []
        let recognized = try? OCRCropPipeline.recognize(image: 0, rects: rects ?? [],
            crop: { _, rect in croppedRects.append(rect); return croppedRects.count },
            recognize: { image in recognizedImages.append(image); return "page \(image)" })
        XCTAssertEqual(croppedRects, rects)
        XCTAssertEqual(recognizedImages, [1, 2])
        XCTAssertEqual(recognized, "page 1\npage 2")
        XCTAssertNil(OCRCropPolicy.rects(checkedFrames: checked + [CGRect(x: 900, y: 200, width: 50, height: 50)],
            windowFrame: window, request: request, imageSize: request.imageSize))
    }
    func testNonWebIncompleteAllowsOnlyOCRUnlessStrictOrProtectedDocument() {
        let app = AppIdentity(bundleID: "dev.terminal", name: "Terminal")
        let config = MinniConfig(areasRoot: "/tmp/minni-private")
        let gate = CaptureGate(config: config)
        let incomplete = WindowMetadata(title: "Terminal", metadataComplete: false)
        XCTAssertEqual(gate.checkWindow(incomplete, app: app), .incompleteMetadata)
        XCTAssertTrue(NonWebOCRPolicy.permits(window: incomplete, discoveredDocumentPaths: [],
            app: app, gate: gate, strict: false))
        XCTAssertFalse(NonWebOCRPolicy.permits(window: incomplete, discoveredDocumentPaths: [],
            app: app, gate: gate, strict: true))
        let decoded = try? JSONDecoder().decode(MinniConfig.self,
            from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded?.strictNonWebOCR, false)
        var oldConfig = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(config))) as? [String: Any]
        oldConfig?.removeValue(forKey: "strictNonWebOCR")
        if let oldConfig, let data = try? JSONSerialization.data(withJSONObject: oldConfig) {
            XCTAssertEqual(try? JSONDecoder().decode(MinniConfig.self, from: data).strictNonWebOCR, false)
        } else { XCTFail("Could not form prior config fixture") }
        let fake = Round11AX([
            .init(role: "AXWindow", url: nil, text: nil, document: nil, children: [1]),
            .init(role: "AXGroup", url: nil, text: nil, document: "/tmp/minni-private/note.md", children: [2]),
            .init(role: "AXGroup", url: nil, text: nil, document: nil, children: [])
        ])
        let walk = AXCaptureTraversal.metadata(root: 0, source: fake, budget: budget(3), collectDocuments: true)
        XCTAssertFalse(walk.complete)
        XCTAssertFalse(NonWebOCRPolicy.permits(window: incomplete, discoveredDocumentPaths: walk.documentPaths,
            app: app, gate: gate, strict: false))
        XCTAssertTrue(fake.contentReads.isEmpty)
    }
    func testEachExitHasOneContentFreeReasonInPerfAndSummary() throws {
        var exits = CaptureExitCounter()
        for reason: CaptureExitReason in [.incompleteMetadata, .ocrDeniedInventory, .inserted] { exits.record(reason) }
        let counts = exits.drain()
        XCTAssertEqual(counts.values.reduce(0, +), 3)
        XCTAssertTrue(exits.counts.isEmpty)
        let minute = PerfMinute(timestamp: Date(timeIntervalSince1970: 0), captures: 1,
            axDurationsMs: [], ocrDurationsMs: [], cpuSeconds: 0, exitReasons: counts)
        XCTAssertTrue(minute.line.contains("reason_incomplete_metadata=1"))
        XCTAssertTrue(minute.line.contains("reason_ocr_denied_inventory=1"))
        XCTAssertFalse(minute.line.contains("note.md"))
        XCTAssertFalse(minute.line.contains("https://"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try PerfLog.append(minute, directory: dir)
        XCTAssertTrue(PerfLog.summary(directory: dir).contains("incomplete_metadata 1"))
        XCTAssertFalse(PerfLog.summary(directory: dir).contains("note.md"))
    }
}
