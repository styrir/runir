import RunirHarness
import Testing
import TestSupport

// Nothing here knows any source. A new one is added in RunirHarness/Subject.swift
// and Corpora; see Sources/RunirHarness/README.md.

@Suite(.limited) struct SourceAcceptance {
    @Test(arguments: try Plan.everyChange(allSubjects, allChecks))
    func holds(_ item: PlanItem) throws {
        let outcome = try item.run()
        if !outcome.problems.isEmpty { Issue.record("\(item): \(outcome.summary)") }
    }

    @Test func theCorpusIsInventedAndAllOfItIsUsed() throws {
        let problems = try Corpus.standard.problems(allSubjects)
        #expect(problems == [])
    }
}
