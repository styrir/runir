import Foundation
@testable import RunirHarness
import Testing
import TestSupport

@Suite(.limited) struct AcceptTests {
    /// Copy the new file over the old one by hand if a change to it is right.
    @Test func itWritesTheOneFileThatWasNamed() throws {
        let copy = try CorpusCopy()
        let reviewed = (try? Data(contentsOf: copy.expected)) ?? Data()
        try? FileManager.default.removeItem(at: copy.expected)
        #expect(try !copy.accept().isEmpty)
        let written = try Data(contentsOf: copy.expected)
        #expect(written == reviewed, "\(String(decoding: written, as: UTF8.self))")
        #expect(try copy.accept() == [])
    }

    @Test func itRefusesWhileAnotherCheckFails() throws {
        let copy = try CorpusCopy(), before = try Data(contentsOf: copy.expected)
        let error = #expect(throws: CorpusError.self) { try copy.accept(Defect.hashesTheContent.subject) }
        #expect(error?.description.contains("twin-forgotten") == true)
        #expect(try Data(contentsOf: copy.expected) == before)
    }

    @Test func itRefusesExcludedTextUnlessThatIsAKnownFailure() throws {
        let copy = try CorpusCopy()
        try copy.replace("\"type\":\"note\"", with: "\"type\":\"owner\",\"id\":\"o9\",\"at\":1772445601000", in: "\(copy.scenario)/input/orchard/s1.jsonl")
        // Alone, so that nothing else refuses first.
        let checks = allChecks.filter { $0.name == "golden" || $0.name == "excluded-nowhere" }
        let error = #expect(throws: CorpusError.self) { try Accept.accept(copy.scenario, subjects: [healthy], checks: [.golden], corpus: copy.corpus) }
        #expect(error?.description.contains("out:note is in the output") == true)

        try copy.set("known", #"[{"check":"excluded-nowhere","at":["out:note"],"finding":"a test","contract":"vk-1","until":"2027-01-31"}]"#)
        #expect(try !Accept.accept(copy.scenario, subjects: [healthy], checks: checks, corpus: copy.corpus, today: Day("2026-12-16")!).isEmpty)
        #expect(try copy.corpus.problems([healthy]) == [])
        // Once it is fixed, the file may not say so any longer.
        try copy.set("known", "[]")
        let problems = try copy.corpus.problems([healthy])
        #expect(problems == ["\(copy.scenario)/expected.json: contains out:note, which must not be anywhere"])
    }

    @Test func itTakesOneScenarioByName() throws {
        let copy = try CorpusCopy()
        #expect(throws: CorpusError.self) { try Accept.accept("no-such-scenario", subjects: [healthy], corpus: copy.corpus) }
        try FileManager.default.copyItem(at: copy.url(copy.scenario), to: copy.url("reference/v1/another"))
        try FileManager.default.createDirectory(at: copy.url("reference/v2"), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: copy.url(copy.scenario), to: copy.url("reference/v2/another"))
        try copy.set("eras", #"{"v1":{"versions":"1","seenIn":"nothing"},"v2":{"versions":"2","seenIn":"nothing"}}"#)
        #expect(throws: CorpusError.self) { try Accept.accept("another", subjects: [healthy], corpus: copy.corpus) }
    }
}
