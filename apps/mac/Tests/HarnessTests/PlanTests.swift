import Foundation
@testable import RunirHarness
import RunirSources
import Testing
import TestSupport

/// What `source.json` can and cannot excuse.
@Suite(.limited) struct PlanTests {
    private func known(_ check: String, _ places: String, until: String = "2027-01-31") -> String {
        "[{\"check\":\"\(check)\",\"at\":[\(places)],\"finding\":\"a test\",\"contract\":\"vk-1\",\"until\":\"\(until)\"}]"
    }
    private func problems(_ copy: CorpusCopy, _ subject: Subject, _ check: String, today: String = "2026-12-16") throws -> [String] {
        try copy.plan(subject, check, today: today).flatMap { try $0.run().problems.map { "\($0.at): \($0.found)" } }
    }
    /// Fails `rewritten` in these places and no other.
    private let broken = Defect.trustsThePosition.subject
    private let places = #""early change","middle change","cut and regrown","other content","header change""#

    @Test func aKnownFailureIsAccepted() throws {
        let copy = try CorpusCopy()
        let unexcused = try problems(copy, broken, "rewritten")
        #expect(unexcused.count == 5)
        try copy.set("known", known("rewritten", places))
        let excused = try problems(copy, broken, "rewritten"), onTheLastDay = try problems(copy, broken, "rewritten", today: "2027-01-31")
        #expect(excused == [] && onTheLastDay == [])
    }

    @Test func aKnownFailureThatIsGoneIsNot() throws {
        let copy = try CorpusCopy()
        try copy.set("known", known("rewritten", places))
        let found = try problems(copy, healthy, "rewritten")
        #expect(found.count == 5)
        #expect(found.allSatisfy { $0.contains("it no longer does") })
    }

    @Test func halfAFixAndANewFailureBothShow() throws {
        let copy = try CorpusCopy()
        try copy.set("known", known("rewritten", #""early change","shorter","cut and regrown","other content","header change""#))
        let found = try problems(copy, broken, "rewritten")
        #expect(found.count == 2)
        #expect(found.contains { $0.hasPrefix("middle change") } && found.contains { $0.hasPrefix("known: shorter") })
    }

    @Test func aKnownFailureRunsOut() throws {
        let copy = try CorpusCopy()
        try copy.set("known", known("rewritten", places))
        let found = try problems(copy, broken, "rewritten", today: "2027-02-01")
        #expect(found.count == 1 && found[0].hasSuffix("the date has passed"))
    }

    /// Healthy, but it also has an input that no record comes from. Forget takes
    /// the cursors of the inputs its records came from, so this one stays, and
    /// it keeps a session's branch.
    private struct KeepsTheBranch: SourceAdapter {
        let base: ReferenceAdapter
        var source: SourceID { base.source }
        func inputs() throws -> [SourceInput] { try base.inputs() + [SourceInput(id: "branch")] }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            guard input.id == "branch" else { return try base.read(input, after: cursor) }
            let branch = try base.inputs().first.flatMap { try base.read($0, after: nil).records.lazy.compactMap(\.branch).first }
            return SourceBatch(records: [], next: SourceCursor(position: 1, state: branch))
        }
    }

    @Test func metadataMayStayOnlyWhereThatIsSaid() throws {
        let copy = try CorpusCopy()
        let subject = Subject("reference") { KeepsTheBranch(base: ReferenceAdapter(folder: $0, defect: nil)) }
        for check in ["forgotten-everywhere", "twin-forgotten"] {
            let found = try problems(copy, subject, check)
            #expect(!found.isEmpty && found.allSatisfy { $0.contains("cursors.state") })
        }
        try copy.set("stays", #"[{"where":"cursors.state","why":"a test"}]"#)
        for check in ["forgotten-everywhere", "twin-forgotten"] {
            let found = try problems(copy, subject, check)
            #expect(found == [])
            // It excuses nothing but metadata.
            #expect(try check == "forgotten-everywhere" || !problems(copy, Defect.hashesTheContent.subject, check).isEmpty)
        }
    }

    @Test(arguments: allChecks) func onlySomeChecksAcceptAnExemption(_ check: Check) throws {
        let copy = try CorpusCopy()
        try copy.set("exempt", "{\"\(check)\": \"does not apply here\"}")
        let excusable = ["any-order", "cut-anywhere", "oversized-line"]
        if excusable.contains(check.name) {
            let planned = try Plan.everyChange([healthy], allChecks, corpus: copy.corpus).map(\.check.name)
            #expect(planned == allChecks.map(\.name).filter { $0 != check.name })
        } else {
            #expect(throws: CorpusError.self) { try Plan.everyChange([healthy], allChecks, corpus: copy.corpus) }
        }
    }

    @Test(arguments: [
        ("exempt", #"{"any-odrer": "misspelt"}"#), ("exempt", #"{"any-order": ""}"#), ("exmept", "{}"),
        ("known", #"[{"check":"rewriten","at":["x"],"finding":"f","contract":"vk-1","until":"2027-01-31"}]"#),
        ("known", #"[{"check":"rewritten","at":[],"finding":"f","contract":"vk-1","until":"2027-01-31"}]"#),
        ("known", #"[{"check":"rewritten","at":["x"],"finding":"f","contract":"soon","until":"2027-01-31"}]"#),
        ("known", #"[{"check":"rewritten","at":["x"],"finding":"f","contract":"vk-1","until":"2027-02-30"}]"#)
    ]) func aMistakeInTheSettingsIsRefused(_ key: String, _ value: String) throws {
        let copy = try CorpusCopy()
        try copy.set(key, value)
        #expect(throws: CorpusError.self) { try Plan.everyChange([healthy], allChecks, corpus: copy.corpus) }
    }

    @Test func aSourceWithoutACorpusFails() {
        #expect(throws: (any Error).self) { try Plan.everyChange([Subject("unheard-of") { _ in throw CocoaError(.featureUnsupported) }], allChecks) }
    }

    /// An adapter that waits for a pipe is named and let go, so the suite ends.
    @Test func whoeverWaitsIsNamed() throws {
        let copy = try CorpusCopy()
        let found = try problems(copy, Defect.opensAnything.subject, "swapped")
        #expect(found.contains { $0.hasPrefix("pipe, in the adapter") })
    }

    // MARK: The targets

    private static let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func noAppTargetLinksTheHarness() throws {
        let manifest = try String(contentsOf: Self.package.appendingPathComponent("Package.swift"), encoding: .utf8)
        let users = manifest.split(separator: "\n").filter { $0.contains("\"RunirHarness\"") }.compactMap { $0.firstMatch(of: /name: "([^"]+)"/)?.1 }
        #expect(Set(users) == ["RunirHarness", "runir-harness", "HarnessTests", "SourceAcceptanceTests"])
    }

    @Test func theSuiteNamesNoSource() throws {
        let folder = Self.package.appendingPathComponent("Tests/SourceAcceptanceTests")
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8).lowercased()
            for subject in allSubjects { #expect(!text.contains(subject.description.prefix { $0 != "-" }), "\(name) is about \(subject)") }
        }
    }
}
