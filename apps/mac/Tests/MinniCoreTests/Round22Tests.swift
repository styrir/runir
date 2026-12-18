import Foundation
import XCTest
@testable import MinniCore

final class Round22Tests: XCTestCase {
    private func add(_ registry: ConsumerRegistry, client: String, provider: String,
                     tiers: [String]) throws -> Consumer {
        let (consumer, _) = try registry.add(client: client, provider: provider,
            tiers: tiers, local: false, termsNote: "Synthetic reviewed terms",
            reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000))
        return consumer
    }

    func testPiRawApprovedForThreeProviders() throws {
        let registry = try ConsumerRegistry(directory: temporary(self))
        for provider in ["openai", "xai", "anthropic", "XAI"] {
            let consumer = try add(registry, client: "pi", provider: provider,
                tiers: ["summaries", "raw"])
            XCTAssertTrue(consumer.canReadRaw, provider)
        }
    }

    func testPiOtherCloudProviderIsSummariesOnly() throws {
        let registry = try ConsumerRegistry(directory: temporary(self))
        XCTAssertThrowsError(try add(registry, client: "pi", provider: "google",
            tiers: ["summaries", "raw"]))
        let consumer = try add(registry, client: "pi", provider: "google",
            tiers: ["summaries"])
        XCTAssertFalse(consumer.canReadRaw)
    }

    func testGrokXaiAndCursorGetRawButOtherPairsDoNot() throws {
        let registry = try ConsumerRegistry(directory: temporary(self))
        XCTAssertTrue(try add(registry, client: "grok", provider: "xai", tiers: ["summaries", "raw"]).canReadRaw)
        XCTAssertTrue(try add(registry, client: "cursor", provider: "cursor", tiers: ["summaries", "raw"]).canReadRaw)
        XCTAssertThrowsError(try add(registry, client: "grok", provider: "openai", tiers: ["summaries"]))
        XCTAssertThrowsError(try add(registry, client: "cursor", provider: "anthropic", tiers: ["summaries"]))
        XCTAssertThrowsError(try add(registry, client: "hermes", provider: "mistral", tiers: ["summaries", "raw"]))
    }
}
