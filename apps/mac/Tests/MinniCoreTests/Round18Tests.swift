import Foundation
import XCTest
@testable import MinniCore

final class Round18Tests: XCTestCase {
    private func markerText(_ raw: String) throws -> String {
        let selection = AXWebTextPipeline.select(roots: [1], markerAllowed: true, walkAllowed: true,
            marker: { _ in .text(raw) }, walk: { XCTFail("marker text should not fall back"); return nil })
        XCTAssertEqual(selection.source, .textMarker)
        return try XCTUnwrap(selection.text)
    }

    func testMarkerObjectSeparatorsStoreAsSingleNewlines() throws {
        let text = try markerText("alpha\u{FFFC}\u{FFFC}  \n \u{FFFC}beta\u{FFFC}gamma")
        XCTAssertEqual(text, "alpha\nbeta\ngamma")
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let input = event("marker", ts: 2_000_000_000_000, text: text)
        XCTAssertEqual(try store.insertCapturedEventResult(input, content: captured(input)),
                       .insertedKeyframe(chars: text.count))
        XCTAssertEqual(try store.event(id: "marker")?.text, "alpha\nbeta\ngamma")
    }

    func testOneChangedSegmentOfLegacyMarkerPageIsDeltaAndSubset() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let oldSegments = (0..<99).map { "section \($0) stable" }
        let old = event("old", ts: 2_000_000_000_000,
                        text: oldSegments.joined(separator: "\u{FFFC}"))
        XCTAssertTrue(try store.insertCapturedEvent(old, content: captured(old)))

        var changedSegments = oldSegments
        changedSegments[42] = "section 42 updated"
        let text = try markerText(changedSegments.joined(separator: "\u{FFFC}"))
        let current = event("current", ts: old.ts + 1_000, text: text)
        XCTAssertEqual(try store.insertCapturedEventResult(current, content: captured(current)),
                       .insertedDelta(chars: changedSegments[42].count))

        let delta = try XCTUnwrap(store.event(id: "current"))
        XCTAssertEqual(delta.text, changedSegments[42])
        XCTAssertTrue(delta.flags.contains("delta"))
        let gatedLines = Set(text.split(separator: "\n").map(String.init))
        XCTAssertTrue(Set(delta.text.split(separator: "\n").map(String.init)).isSubset(of: gatedLines))
    }
}
