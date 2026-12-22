import Foundation
import RunirHarness
import Testing
import TestSupport

/// Invented files of the source that exists only here.
let referenceCorpus = Corpus(root: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Corpora", isDirectory: true))

/// Is each check able to fail, and does it fail for its own reason?
@Suite(.limited) struct SaboteurTests {
    @Test(arguments: try Plan.everyChange([healthy], allChecks, corpus: referenceCorpus))
    func aHealthyAdapterPasses(_ item: PlanItem) throws {
        let outcome = try item.run()
        #expect(outcome.summary == "")
    }

    @Test(arguments: Defect.allCases, allChecks)
    func aDefectFailsItsOwnCheckAndNoOther(_ defect: Defect, _ check: Check) throws {
        for item in try Plan.everyChange([defect.subject], [check], corpus: referenceCorpus) {
            let outcome = try item.run()
            if defect.failing.contains(check.name) {
                #expect(!outcome.problems.isEmpty, "\(check) did not notice an adapter that \(defect)")
            } else {
                #expect(outcome.summary == "", "\(check) is not about an adapter that \(defect)")
            }
        }
    }

    @Test func everyCheckHasASaboteur() {
        let proven = Defect.allCases.reduce(into: Set<String>()) { $0.formUnion($1.failing) }
        #expect(proven == Set(allChecks.map(\.name)))
        // All but two fail exactly one check.
        #expect(Defect.allCases.filter { $0.failing.count > 1 } == [.opensAnything, .putsTextInTheLabel])
    }
}
