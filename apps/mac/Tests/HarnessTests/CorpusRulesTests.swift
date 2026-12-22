import Foundation
@testable import RunirHarness
import Testing
import TestSupport

@Suite(.limited) struct CorpusRulesTests {
    // Put together here, so that no file holds anything that looks real.
    private static let real: [(line: String, rule: String)] = [
        ("in /Users" + "/someone/code", "a path outside /work"),
        ("\"/etc" + "/hosts\"", "a path outside /work"),
        ("~" + "/notes.txt", "a path outside /work"),
        ("-Users" + "-someone-code", "a path outside /work"),
        ("mail someone" + "@gmail.com", "a mail address outside example.*"),
        ("https:" + "//github.com/x", "a host outside example.*"),
        ("ssh to build.corp" + ".internal", "a host outside example.*"),
        ("at 10.0" + ".0.7", "a host outside example.*"),
        ("8f14e45f-ceea-467f" + "-a0e6-1f4b6c1f2b3a", "an id that does not start with 00000000-"),
        ("toolu" + "_01A09q90qw90lq917835lq9", "a long id, hash or encoded value"),
        ("2025-11" + "-02T10:00:00Z", "a time outside March 2026"),
        ("\"at\":17648" + "00000000", "a time outside March 2026"),
        ("by jdoe" + " himself", "this Mac's user name")
    ]
    private static let identity = ["this Mac's user name": "jdoe"]

    @Test(arguments: real.indices) func whatLooksRealIsRefused(_ index: Int) throws {
        let (line, rule) = Self.real[index]
        #expect(Corpus.looksReal(line, isActivity: true, Self.identity).contains(rule))

        // And it is found in a file, without being repeated.
        let copy = try CorpusCopy()
        let path = "\(copy.scenario)/input/orchard/s2.jsonl"
        try copy.replace("Plums", with: line.replacingOccurrences(of: "\"", with: ""), in: path)
        let found = try copy.corpus.problems([healthy], identity: Self.identity)
        #expect(found.contains("\(path):2: has \(rule)"))
        #expect(!found.joined().contains(line))
    }

    @Test(arguments: [
        "/work/orchard and/or <b>this</b>", "https://example.com/a/b?c=d", "someone@mail.example.org", "00000000-0000-0000-0000-000000000001",
        "2026-03-02T10:00:00.000Z 1772445600000", "version 2.1.300 of notes.md", "custom_tool_call_output", "{{out:tool-input}}/x", "jdoes"
    ]) func whatIsInventedPasses(_ line: String) {
        #expect(Corpus.looksReal(line, isActivity: true, Self.identity) == [])
    }

    @Test func filesNobodyUsesAreFound() throws {
        let copy = try CorpusCopy()
        #expect(try copy.corpus.problems([healthy]) == [])
        for path in ["reference/v1/two-sessions/notes.txt", "reference/v1/expected.json"] { try Data().write(to: copy.url(path)) }
        try FileManager.default.createDirectory(at: copy.url("unregistered"), withIntermediateDirectories: false)
        #expect(try Set(copy.corpus.problems([healthy])) == [
            "unregistered: no such source", "reference/v1/expected.json: nobody reads this file",
            "reference/v1/two-sessions/notes.txt: nobody reads this file"
        ])
    }

    @Test func anExpectedFileIsShortAndHoldsNothingExcluded() throws {
        let copy = try CorpusCopy()
        try copy.replace("Plums", with: "{{out:note}}", in: "\(copy.scenario)/expected.json")
        try Data(contentsOf: copy.expected).appending(Data(repeating: 0x0A, count: 300)).write(to: copy.expected)
        let found = try copy.corpus.problems([healthy])
        #expect(found.count == 2)
        #expect(found.contains { $0.contains("longer than 300 lines") } && found.contains { $0.contains("out:note") })
    }

    @Test(arguments: [
        ("\"ingest\"", "\"ingets\""), ("\"protects\"", "\"portects\""), ("out:hidden-three", "out:not-there")
    ]) func aMistakeInAScenarioIsRefused(_ right: String, _ wrong: String) throws {
        let copy = try CorpusCopy()
        try copy.replace(right, with: wrong, in: "\(copy.scenario)/scenario.json")
        #expect(throws: CorpusError.self) { try copy.corpus.scenarios(of: healthy) }
    }
}

extension Data {
    fileprivate func appending(_ other: Data) -> Data { self + other }
}
