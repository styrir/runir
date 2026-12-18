import Foundation
import XCTest
@testable import MinniCore

final class OCRSemanticRetentionTests: XCTestCase {
    private let base: Int64 = 2_000_000_000_000

    private func input(_ id: String, _ text: String, after: Int64 = 0) -> EventInput {
        EventInput(id: id, ts: base + after, app: "Synthetic Chat", bundleID: "dev.synthetic.chat",
                   windowTitle: "Synthetic OCR", kind: "ocr", text: text)
    }

    private func gated(_ input: EventInput) throws -> CapturedContent {
        let gate = CaptureGate(config: MinniConfig())
        let content = try gate.capture(
            app: AppIdentity(bundleID: input.bundleID, name: input.app),
            window: WindowMetadata(title: input.windowTitle, url: input.url),
            read: { _ in input.text }
        )
        return try XCTUnwrap(content)
    }

    private func put(_ store: EventStore, _ input: EventInput) throws -> CaptureInsertResult {
        try store.insertCapturedEventResult(input, content: gated(input))
    }

    func testGatedOCRRetainsHealthyUnhealthyNegationStatusPathFlagsAndExitDigits() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let healthyLines = [
            "synthetic chat session anchor remains unchanged for retention test",
            "build outcome report says the service is healthy after bounded validation run",
            "automatic retries are disabled for this bounded retention qualification run",
            "service status wording reads SUCCESS after the bounded synthetic validation run",
            "runner path is node scripts/qualify-chat-evidence.mjs with exact flags and logs",
            "command flags include --no-network and --no-color for the bounded run",
            "process exit report records code 0 after the successful synthetic validation",
            "stable context line remains available for the anchor chain"
        ]
        let unhealthyLines = [
            healthyLines[0],
            "build outcome report says the service is unhealthy after bounded validation run",
            "automatic retries are enabled for this bounded retention qualification run",
            "service status wording reads FAILURE after the bounded synthetic validation run",
            "runner path is node scripts/qualify-chat-evidence.js with exact flags and logs",
            "command flags include --network and --no-color for the bounded run",
            "process exit report records code 1 after the failed synthetic validation",
            healthyLines[7]
        ]
        let healthy = healthyLines.joined(separator: "\n")
        let unhealthy = unhealthyLines.joined(separator: "\n")

        XCTAssertEqual(try put(store, input("healthy-anchor", healthy)), .insertedKeyframe(chars: healthy.count))
        XCTAssertEqual(try put(store, input("unhealthy-ocr", unhealthy, after: 1_000)),
                       .insertedDelta(chars: unhealthyLines.dropFirst().dropLast().joined(separator: "\n").count))

        let anchor = try XCTUnwrap(store.event(id: "healthy-anchor"))
        let variant = try XCTUnwrap(store.event(id: "unhealthy-ocr"))
        XCTAssertNil(anchor.anchorId)
        XCTAssertEqual(anchor.text, healthy)
        XCTAssertEqual(variant.anchorId, "healthy-anchor")
        XCTAssertEqual(variant.text, unhealthyLines.dropFirst().dropLast().joined(separator: "\n"))
        for line in healthyLines {
            XCTAssertTrue(anchor.text.contains(line), "anchor row lost \(line)")
        }
        for line in unhealthyLines.dropFirst().dropLast() {
            XCTAssertTrue(variant.text.contains(line), "variant row lost \(line)")
        }

        for term in ["healthy", "disabled", "SUCCESS", "mjs", "no-network", "code 0"] {
            let hits = try store.search(term, includeRaw: true)
            XCTAssertTrue(hits.contains { $0.id == "healthy-anchor" }, "anchor missing for \(term)")
        }
        for term in ["unhealthy", "enabled", "FAILURE", "js", "--network", "code 1"] {
            let hits = try store.search(term, includeRaw: true)
            XCTAssertTrue(hits.contains { $0.id == "unhealthy-ocr" }, "variant missing for \(term)")
        }

        let timeline = try store.timeline(start: base, end: base + 1_000, includeRaw: true)
        XCTAssertEqual(Set(timeline.filter { $0.type == "event" }.map(\.id)),
                       Set(["healthy-anchor", "unhealthy-ocr"]))
        XCTAssertEqual(timeline.first { $0.id == "unhealthy-ocr" }?.anchorId, "healthy-anchor")
    }

    func testOCRNoiseIsRetainedWhileUnchangedCaptureIsSuppressed() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let first = "transaction total 120 received\nstable context line one\nstable context line two\nshortab"
        let noisy = first.replacingOccurrences(of: "received", with: "receivcd")

        XCTAssertEqual(try put(store, input("anchor", first)), .insertedKeyframe(chars: first.count))
        let noisyLine = "transaction total 120 receivcd"
        XCTAssertEqual(try put(store, input("noise", noisy, after: 1_000)), .insertedDelta(chars: noisyLine.count))
        XCTAssertEqual(try store.event(id: "noise")?.text, "transaction total 120 receivcd")
        XCTAssertEqual(try put(store, input("same-noise", noisy, after: 2_000)), .nearDuplicate)
        XCTAssertEqual(try store.count("events"), 2)
        XCTAssertEqual(try store.search("receivcd", includeRaw: true).first?.anchorId, "anchor")
    }

    func testOCRWhitespaceNormalizationRemainsTheOnlyEquivalence() throws {
        let store = try EventStore(directory: temporaryBeforeConsent(self))
        let first = "stable   context line\nstatus: SUCCESS\nanchor remains"
        let whitespaceOnly = "stable context line\nstatus: SUCCESS\nanchor remains"

        XCTAssertTrue(try put(store, input("anchor", first)).didInsert)
        XCTAssertEqual(try put(store, input("whitespace", whitespaceOnly, after: 1_000)), .nearDuplicate)
        XCTAssertEqual(try store.count("events"), 1)
    }
}
