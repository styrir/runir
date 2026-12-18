import Foundation
import XCTest
@testable import MinniCore

final class LocalClientApprovalTests: XCTestCase {
    private func add(_ registry: ConsumerRegistry, _ client: String, _ provider: String, local: Bool = false) throws -> Consumer {
        try registry.add(client: client, provider: provider, tiers: ["summaries", "raw"], local: local,
            termsNote: "Synthetic reviewed terms", reviewBy: Clock.iso(Clock.milliseconds() + 86_400_000)).0
    }

    func testOnlyClientsInTheLocalFileAreAdded() throws {
        let directory = try temporary(self), registry = try ConsumerRegistry(directory: directory)
        XCTAssertThrowsError(try add(registry, "example-recall", "on-device", local: true), "no file approves nothing")
        XCTAssertThrowsError(try add(registry, "example-assistant", "openai"), "no file approves nothing")

        try approveExampleClients(in: directory)
        XCTAssertTrue(try add(registry, "example-recall", "on-device", local: true).canReadRaw)
        XCTAssertTrue(try add(registry, "example-assistant", "openai").canReadRaw)
        XCTAssertThrowsError(try add(registry, "example-assistant", "anthropic"), "another provider")
        XCTAssertThrowsError(try add(registry, "example-assistant", "on-device", local: true), "cloud entry is not a local approval")
        XCTAssertThrowsError(try add(registry, "example-recall", "openai"), "local entry is not a cloud approval")
        XCTAssertThrowsError(try add(registry, "example-recall", "openai", local: true), "local still needs an on-device provider")
    }

    func testLocalFileCannotWidenPublishedClientsAndFailsClosed() throws {
        let directory = try temporary(self), registry = try ConsumerRegistry(directory: directory)
        let file = directory.appendingPathComponent("approved-clients.json")
        try Data(#"[{"client":"pi","provider":"google","local":false}]"#.utf8).write(to: file)
        XCTAssertThrowsError(try add(registry, "pi", "google"), "raw stays closed for this pair")
        try Data("not json".utf8).write(to: file)
        XCTAssertThrowsError(try add(registry, "example-recall", "on-device", local: true))
        XCTAssertTrue(try registry.list().isEmpty)
    }
}
