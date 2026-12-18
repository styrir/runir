import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// Search times on 150,000 invented records, every one with text. Off by
/// default, because it measures and does not judge. From apps/mac:
/// RUNIR_BENCHMARK=1 swift test --disable-sandbox -c release -Xswiftc -enable-testing --filter RecollectionBenchmark
@Suite(.limited, .enabled(if: ProcessInfo.processInfo.environment["RUNIR_BENCHMARK"] == "1"))
struct RecollectionBenchmark {
    static let count = 150_000
    /// Four months, so a day holds about 1,250 records.
    static let spacing: Int64 = 69_120

    /// 60,000 invented words of two to four syllables. As in real text, a few
    /// words are common and most are rare, and many begin the same way.
    private static func word(_ number: Int) -> String {
        func syllable(_ n: Int) -> String {
            let first = Array("stcpmardbnflkghvwz"), vowel = Array("eaiou"), last = Array("nrstl")
            return String([first[n % 18], vowel[n / 18 % 5], last[n / 90 % 5]])
        }
        // The square favours low numbers: the commonest beginning has 1 in 21 words.
        let begins = (number &* 7_919) % 450
        return syllable(begins * begins / 450) + syllable(number % 450) + (number >= 450 ? syllable(number / 450) : "")
    }
    private static let vocabulary = (0..<60_000).map(word)

    private static func text(_ index: Int) -> String {
        let length = index % 50 == 0 ? 2_000 : 30 + index % 150
        return (0..<length).map { _ in vocabulary[Int(pow(60_000, Double.random(in: 0..<1)))  - 1] }.joined(separator: " ")
            + (index % 10_000 == 7 ? " heron c++" : "") + (index % 3 == 0 ? " c" : "")
    }

    static func fill(_ store: ActivityStore) throws {
        for id in 0..<20 { try store.save(Project(id: "p\(id)", name: "Project \(id)")) }
        for start in stride(from: 0, to: count, by: 5_000) {
            try store.ingest((start..<start + 5_000).map { index in
                try ActivityRecord(
                    source: ["claude-code", "codex", "pi", "capture"][index % 4], sourceReference: "item-\(index)", sessionID: "session-\(index / 500)",
                    kind: [.ownerTurn, .agentTurn, .agentTurn, .screenText][index % 4], startMs: Int64(index) * spacing,
                    workingFolder: "/work/\(index / 500 % 20)", text: text(index))
            })
        }
        for id in 0..<20 { try store.attribute(ProjectAttribution(projectID: "p\(id)", confidence: 1), toWorkingFolder: "/work/\(id)") }
    }

    @Test func oneHundredAndFiftyThousandRecords() throws {
        let sandbox = try Sandbox()
        let store = try sandbox.store()
        let filling = ContinuousClock.now
        try Self.fill(store)
        print("BENCH filled in \(ContinuousClock.now - filling)")
        let common = Self.vocabulary[0], next = Self.vocabulary[1]
        let size = try FileManager.default.attributesOfItem(atPath: store.file.path)[.size] as? Int ?? 0
        print("BENCH \(try store.count()) records, file \(size >> 20) MB")
        /// The middle and the longest of 15 runs, after one to warm up.
        func time(_ name: String, _ work: () throws -> Int) rethrows {
            let first = ContinuousClock.now
            _ = try work()
            let cold = (ContinuousClock.now - first) / .milliseconds(1)
            var found = 0
            let times = try (0..<15).map { _ in
                let start = ContinuousClock.now
                found = try work()
                return (ContinuousClock.now - start) / .milliseconds(1)
            }.sorted()
            print("BENCH \(name): first \(String(format: "%.1f", cold)), median \(String(format: "%.1f", times[7])), longest \(String(format: "%.1f", times[14])) ms, \(found) shown")
        }
        let end = Int64(Self.count) * Self.spacing, day: Int64 = 86_400_000
        let searches: [(String, String, ActivityFilter)] = [
            ("rare word", "heron", ActivityFilter()), ("no match", "pelican", ActivityFilter()),
            ("word in most records", common, ActivityFilter()), ("two common words", "\(common) \(next)", ActivityFilter()),
            ("common and rare", "\(common) heron", ActivityFilter()),
            ("c++, with a c in every third record", "c++", ActivityFilter()), ("common word with a question mark", common + "?", ActivityFilter()),
            ("commonest three letters", "sen", ActivityFilter()), ("three other letters", "gol", ActivityFilter()),
            ("two half-typed words", "sen ter", ActivityFilter()), ("a word but for its last letter", String(Self.vocabulary[300].dropLast()), ActivityFilter()),
            ("common word, last 7 days", common, ActivityFilter(timeMs: end - 7 * day..<end)),
            ("no match, last 7 days", "pelican", ActivityFilter(timeMs: end - 7 * day..<end)),
            ("common word, one source and kind", common, ActivityFilter(sources: ["codex"], kinds: [.agentTurn])),
            ("common word, one project", common, ActivityFilter(project: .project("p3"))),
            ("common word, filter that excludes everything", common, ActivityFilter(sources: ["pi"], kinds: [.screenText]))
        ]
        for (name, words, filter) in searches { try time(name) { try store.recollect(words, matching: filter).matches.count } }
        try time("coverage, any time") { try store.searchCoverage().sources.count }
        try time("coverage, last 7 days") { try store.searchCoverage(matching: ActivityFilter(timeMs: end - 7 * day..<end)).sources.count }
        try time("list of sources") { try store.recordedSources().count }
        let middle = ActivityRecord.id(source: "pi", sourceReference: "item-75002")
        try time("half an hour around a moment") { try store.moment(middle, words: common)?.nearby.count ?? -1 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let last = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(end) / 1000))
        let month = calendar.date(byAdding: .day, value: -30, to: last)!..<last
        try time("gaps of 30 days, nothing cached") {
            var builder = StretchBuilder(timeZone: .gmt)
            try builder.replace(range: month, with: store.timelineRecords(in: month))
            return (0..<30).reduce(0) { $0 + builder.day(containing: calendar.date(byAdding: .day, value: $1, to: month.lowerBound)!).gaps.count }
        }
        try time("existing search(), word in most records") { try store.search(common, limit: 50).count }
    }
}
