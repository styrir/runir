import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct RecollectionTests {
    let sandbox: Sandbox
    let store: ActivityStore
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
    }

    private func found(_ words: String, _ filter: ActivityFilter = ActivityFilter(), limit: Int = 50) throws -> [String] {
        try store.recollect(words, matching: filter, limit: limit).matches.map(\.item.reference)
    }

    /// The words side by side, then the words anywhere, then words that only
    /// begin that way; the newest first within each.
    @Test func plainWordMatchesComeBeforePartsOfWordsAndNewerBeforeOlder() throws {
        try store.ingest([
            record("phrase old", at: 1_000, text: "Use a retry jitter of two seconds"),
            record("words old", at: 2_000, text: "The jitter applies to every retry"),
            record("beginning", at: 9_000, text: "Retrying with jittered waits"),
            record("words new", at: 8_000, text: "jitter first, retry later"),
            record("phrase new", at: 3_000, text: "Retry, jitter and stop"),
            record("one word only", at: 9_500, text: "retry at once")
        ])
        let results = try store.recollect("retry jitter")
        #expect(results.matches.map(\.item.reference) == ["phrase new", "phrase old", "words new", "words old", "beginning"])
        #expect(results.matches.map(\.precision) == [.phrase, .phrase, .words, .words, .beginnings])
        #expect(!results.hasMore)
        #expect(try found("retry jitter", limit: 3) == ["phrase new", "phrase old", "words new"])
        #expect(try store.recollect("retry jitter", limit: 3).hasMore)
    }

    /// What a result shows: the matched words as they are written, where they
    /// were, when, in which app and for which project, and how sure that is.
    @Test func aMatchShowsTheWordsWhereTheyAreAndWhoseWorkItWas() throws {
        try store.ingest([
            ActivityRecord(source: "capture", sourceReference: "page", kind: .screenText, startMs: 5_000, endMs: 6_000, appName: "Browser",
                           windowTitle: "Café jitter notes", address: "https://docs.example/jitter", text: "Nothing to see"),
            record("reply", kind: .agentTurn, at: 4_000, text: "Add Jitter: full jitter, not equal jitter.")
        ])
        try store.save(Project(id: "p", name: "Keel"))
        try store.attribute(ProjectAttribution(projectID: "p", confidence: 0.5), toWorkingFolder: "/work/one")
        let matches = try store.recollect("JITTER").matches
        try #require(matches.map(\.item.reference) == ["page", "reply"])
        let page = matches[0].item, reply = matches[1].item
        #expect(page.places == [.title, .address])
        #expect(page.title?.runs == [.init("Café ", false), .init("jitter", true), .init(" notes", false)])
        #expect(page.address?.matched == ["jitter"])
        #expect(page.text.plain == "Nothing to see" && page.text.matched == [])
        #expect(page.appName == "Browser" && page.source == "capture" && page.kind == .screenText && page.startMs == 5_000)
        #expect(page.project == nil && page.projectName == nil)
        #expect(reply.places == [.text] && reply.title == nil && reply.address == nil)
        #expect(reply.text.matched == ["Jitter", "jitter", "jitter"])
        #expect(reply.project?.confidence == 0.5 && reply.projectName == "Keel")

        // Nothing recorded ends up in a log, however a result is printed.
        for printed in ["\(matches)", String(reflecting: matches), "\(page.text)"] {
            #expect(!printed.lowercased().contains("jitter") && !printed.contains("Nothing"))
        }

        // A long text is cut to the part that matched, and only whole words of
        // a phrase's own are marked for a part of a word.
        try store.ingest([record("long", at: 9_000, text: String(repeating: "filler ", count: 5_000) + "the heron stood " + String(repeating: "more ", count: 5_000))])
        let long = try #require(try store.recollect("hero").matches.first)
        #expect(long.precision == .beginnings && long.item.text.matched == ["heron"])
        #expect(long.item.text.plain.count < 600 && long.item.text.plain.hasPrefix("…") && long.item.text.plain.hasSuffix("…"))
    }

    @Test func eachFilterNarrowsWhatIsFound() throws {
        try store.ingest([
            record("prompt", source: "codex", kind: .ownerTurn, at: 1_000, text: "heron"),
            record("reply", source: "codex", kind: .agentTurn, at: 2_000, text: "heron"),
            // Ran into the time asked for.
            record("screen", source: "capture", kind: .screenText, at: 2_500, until: 3_500, folder: nil, text: "heron"),
            record("other", source: "pi", kind: .agentTurn, at: 4_000, folder: "/work/two", text: "heron")
        ])
        try store.save(Project(id: "p", name: "Keel"))
        try store.attribute(ProjectAttribution(projectID: "p", confidence: 1), toWorkingFolder: "/work/one")
        #expect(try found("heron") == ["other", "screen", "reply", "prompt"])
        #expect(try found("heron", ActivityFilter(timeMs: 2_000..<4_000)) == ["screen", "reply"])
        #expect(try found("heron", ActivityFilter(timeMs: 3_000..<4_000)) == ["screen"])
        #expect(try found("heron", ActivityFilter(sources: ["codex"])) == ["reply", "prompt"])
        #expect(try found("heron", ActivityFilter(kinds: [.agentTurn])) == ["other", "reply"])
        #expect(try found("heron", ActivityFilter(project: .project("p"))) == ["reply", "prompt"])
        #expect(try found("heron", ActivityFilter(project: .unattributed)) == ["other", "screen"])
        #expect(try found("heron", ActivityFilter(timeMs: 0..<3_000, sources: ["codex"], kinds: [.agentTurn], project: .project("p"))) == ["reply"])
        #expect(try found("heron", ActivityFilter(sources: ["claude-code"])) == [])

        // T3 Code is a name for some of Codex's records, and not a source with records of its own.
        func codex(_ name: String, from program: String, in folder: String, at ms: Int64) throws -> ActivityRecord {
            try ActivityRecord(source: "codex", sourceReference: name, sessionID: name, kind: .ownerTurn, startMs: ms, workingFolder: folder,
                               startedFrom: program, text: "heron")
        }
        try store.ingest([codex("marked", from: "T3 Code", in: "/work/two", at: 5_000),
                          codex("only its folder", from: "Codex Desktop", in: "/work/.t3/worktrees/one", at: 6_000)])
        #expect(try found("heron", ActivityFilter(sources: ["t3-code"])) == ["marked"])
        #expect(try found("heron", ActivityFilter(sources: ["codex"])) == ["only its folder", "marked", "reply", "prompt"])
        let both = ActivityFilter(sources: ["t3-code", "codex"])
        #expect(try found("heron", both) == ["only its folder", "marked", "reply", "prompt"] && store.count(matching: both) == 4)
        #expect(try found("heron", ActivityFilter(timeMs: 0..<5_000, sources: ["t3-code"])) == [])
        // What was searched counts it once too, and Codex still runs from its first record to its last.
        let coverage = try store.searchCoverage(matching: both).sources
        #expect(coverage.filter { $0.searched > 0 } == [
            .init(source: "codex", searched: 3, withoutWords: 0, recordedMs: 1_000..<6_000),
            .init(source: "t3-code", searched: 1, withoutWords: 0, recordedMs: 5_000..<5_000)
        ])
        #expect(try store.recordedSources() == ["capture", "codex", "pi"])
    }

    /// Whatever is typed is taken as words, never as a query, and case and accents do not matter.
    @Test func wordsAreTakenLiterally() throws {
        try store.ingest([
            record("code", at: 2_000, text: "edit src/main.swift, \"quoted\" AND more"),
            record("accent", at: 1_000, text: "the CAFÉ is shut")
        ])
        #expect(try found("main.sw") == ["code"])
        #expect(try found("\"quoted\" and") == ["code"])
        #expect(try found("cafe") == ["accent"] && found("café") == ["accent"])
        // Two letters begin too much to be worth showing.
        #expect(try found("ca") == [] && found("caf") == ["accent"])
        for odd in ["", "  ", "\"", "*", "text:", "NEAR(", "\0", "--", "a + b", "caf*", "(((", "\"\u{301}\"", "cafe\0\"\u{301}", "^cafe", "-cafe"] {
            _ = try store.recollect(odd)
        }
        #expect(try found("heron") == [])
    }

    /// A search the owner has typed past stops where it is, and leaves the next
    /// one nothing to trip over.
    @Test func aStaleSearchStopsMidway() throws {
        try store.ingest((0..<3_000).map { try record("r\($0)", at: Int64($0), text: "common words \($0)") })
        #expect(throws: CancellationError.self) { try store.recollect("common", isCancelled: { true }) }
        var asked = 0
        #expect(throws: CancellationError.self) {
            try store.recollect("common", isCancelled: { asked += 1; return asked > 5 })
        }
        #expect(asked == 6)
        #expect(try found("common", limit: 2) == ["r2999", "r2998"])
    }

    /// A quarter of an hour on either side, with the moment in its place.
    @Test func aMomentComesWithHalfAnHourAroundIt() throws {
        try store.ingest([
            record("too early", at: 9_099_999), record("first", at: 9_100_000, text: "first of them"),
            record("runs into it", at: 5_000_000, until: 9_200_000), record("ended before", at: 5_000_000, until: 9_099_000),
            record("moment", kind: .ownerTurn, at: 10_000_000, title: "Notes", text: "Where is the heron?\nBy the lake."),
            record("last", at: 10_899_999), record("too late", at: 10_900_000),
            record("tool 1", kind: .toolCall, at: 10_000_001, text: ""), record("tool 2", kind: .subagentWork, at: 10_000_002, text: ""),
            record("log", source: "capture", kind: .gap, at: 10_000_000, text: ""), record("awake", source: "capture", kind: .presence, at: 10_060_000, text: "")
        ])
        let id = ActivityRecord.id(source: "alpha", sourceReference: "moment")
        let moment = try #require(try store.moment(id, words: "HERON lake"))
        #expect(moment.range == 9_100_000..<10_900_000)
        #expect(moment.item.text.plain == "Where is the heron?\nBy the lake." && moment.item.text.matched == ["heron", "lake"])
        #expect(moment.nearby.map(\.reference) == ["runs into it", "first", "moment", "last"])
        #expect(moment.nearby[1].text.plain == "first of them")
        #expect(moment.agentSteps == 2 && moment.omitted == 0)
        // Opened from the list around another moment, where the words need not be.
        let other = try #require(try store.moment(ActivityRecord.id(source: "alpha", sourceReference: "first"), words: "heron"))
        #expect(other.item.text.plain == "first of them" && other.item.text.matched == [])
        #expect(try store.moment("no such record", words: "") == nil)

        // In a crowd, those nearest in time are shown, and the rest counted.
        try store.ingest((0..<300).map { try record("crowd \($0)", at: 10_000_100 + Int64($0)) })
        let crowded = try #require(try store.moment(id, words: ""))
        #expect(crowded.nearby.count == 200 && crowded.omitted == 104)
        #expect(crowded.nearby.contains { $0.id == id } && crowded.nearby.contains { $0.reference == "crowd 0" })
        #expect(!crowded.nearby.contains { $0.reference == "crowd 299" })
    }

    /// A text can be 256 KB. A screen first shows the part around the words.
    @Test func aLongTextIsCutAroundItsFirstMatchAndCanBeShownLineByLine() throws {
        let text = String(repeating: "a", count: 1_000) + "\nthe heron\nstood" + String(repeating: "b", count: 1_000)
        try store.ingest([record("long", text: text), record("short", text: "the heron\n\nstood")])
        let long = try #require(try store.moment(ActivityRecord.id(source: "alpha", sourceReference: "long"), words: "heron")).item.text
        let cut = long.cut(to: 100)
        #expect(!cut.isWhole && cut.text.matched == ["heron"])
        #expect(cut.text.plain == "…" + String(repeating: "a", count: 20) + "\nthe heron\nstood" + String(repeating: "b", count: 64) + "…")
        let short = try #require(try store.moment(ActivityRecord.id(source: "alpha", sourceReference: "short"), words: "heron")).item.text
        #expect(short.cut(to: 100).isWhole && short.cut(to: 100).text == short)
        #expect(short.oneLine.plain == "the heron stood" && short.oneLine.matched == ["heron"])
        #expect(short.pieces(atMost: 100) == [short], "a short text is one piece")
        // Divided between lines where it can be, else after a word, else where it must be. Only the line breaks it
        // was divided at are left out, and the marks stay.
        let lines = short.pieces(atMost: 12)
        #expect(lines.map(\.plain) == ["the heron\n", "stood"] && lines[0].matched == ["heron"])
        #expect(short.pieces(atMost: 6).map(\.plain) == ["the ", "heron\n", "stood"])
        let pieces = long.pieces(atMost: 300)
        #expect(pieces.allSatisfy { $0.plain.count <= 300 } && pieces.flatMap(\.matched) == ["heron"])
        #expect(pieces.map(\.plain).joined().filter { !$0.isNewline } == text.filter { !$0.isNewline })
        #expect(MarkedText(plain: "").pieces(atMost: 10).isEmpty)
    }

    /// SQLite's own marking stops at a zero byte. None of the text may go
    /// missing without a word, in the moment or in a list.
    @Test func aTextWithControlCharactersIsShownWhole() throws {
        try store.ingest([
            record("zero", at: 1_000, title: "a\0title heron", text: "heron opens,\0 the middle \u{1B}[1m heron\0 and\tthe\nlast words"),
            record("starts with zero", at: 2_000, text: "\0then words")
        ])
        let whole = "heron opens,  the middle  [1m heron  and\tthe\nlast words"
        let id = ActivityRecord.id(source: "alpha", sourceReference: "zero")
        for (words, marked) in [("heron", ["heron", "heron"]), ("middle", ["middle"]), ("her", ["heron", "heron"]), ("", []), ("last heron", ["heron", "heron", "last"])] {
            let moment = try #require(try store.moment(id, words: words))
            #expect(moment.item.text.plain == whole && moment.item.text.matched == marked, "\(words)")
            #expect(moment.item.title?.plain == "a title heron")
            #expect(moment.nearby.map(\.text.plain) == [whole, " then words"])
        }
        let match = try #require(try store.recollect("middle").matches.first)
        #expect(match.item.text.plain == whole && match.item.text.matched == ["middle"])
    }

    /// The index keeps letters and digits only. What else was typed is looked
    /// for in the text itself, and never quietly left off.
    @Test func symbolsInAWordAreMatchedOrSaidToBeLeftOut() throws {
        try store.ingest([
            record("cpp", at: 1_000, text: "Vitamin c, and then: port it to C++ first"), record("letter", at: 2_000, text: "vitamin c"),
            record("word", at: 3_000, text: "cold coffee"), record("sharp", at: 4_000, text: "written in C#."),
            record("path", at: 5_000, text: "see src/main.swift"), record("apart", at: 6_000, text: "src main swift"),
            record("question", at: 7_000, text: "a retry? yes"), record("retry", at: 8_000, text: "retry at once"), record("curly", at: 9_000, text: "it’s here")
        ])
        #expect(try found("c++") == ["cpp"])
        #expect(try store.recollect("c++").matches.first?.item.text.matched == ["C++"])
        #expect(try found("C#") == ["sharp"])
        #expect(try found("c*") == [] && found("c+") == ["cpp"])
        #expect(try found("it's") == ["curly"])
        // With enough letters left, the word without its symbols comes after, and says so.
        let retry = try store.recollect("retry?").matches
        #expect(retry.map(\.item.reference) == ["question", "retry"] && retry.map(\.precision) == [.words, .wordsWithoutSymbols])
        #expect(retry.map(\.item.text.matched) == [["retry?"], ["retry"]])
        #expect(try found("src/main.swift") == ["path", "apart"])
        // Unfinished, but nothing is dropped from its end.
        #expect(try store.recollect("src/main.sw").matches.map(\.precision) == [.beginnings, .beginnings])
        #expect(try found("retr?") == [])

        // Symbols on their own are in no index. They are named, not ignored.
        #expect(try store.recollect("retry 🎉 --").leftOut == ["🎉", "--"] && found("retry 🎉 --") == ["retry", "question"])
        #expect(try store.recollect("🎉") == RecollectionResults(matches: [], hasMore: false, leftOut: ["🎉"]))
        #expect(try store.recollect("retry").leftOut == [])
        // Filters and the limit still hold.
        #expect(try found("c++", ActivityFilter(timeMs: 2_000..<9_000)) == [])
        #expect(try store.recollect("retry?", limit: 1).hasMore)
    }

    /// One long word, such as a key, must not put a whole record in a list.
    @Test func anExcerptIsShortHoweverLongItsWords() throws {
        try store.ingest([record("dump", text: String(repeating: "a1b2", count: 20_000) + " heron " + String(repeating: "c3d4", count: 20_000))])
        let text = try #require(try store.recollect("heron").matches.first).item.text
        #expect(text.matched == ["heron"] && text.plain.count <= 402)
    }

    /// What a search went through, so that finding nothing can be put in its place.
    @Test func coverageSaysWhatWasSearchedAndWhatHoldsNoWords() throws {
        #expect(try store.searchCoverage() == SearchCoverage(sources: [], hasForgotten: false))
        #expect(try store.recordedSources() == [])
        try store.ingest([
            record("early", source: "codex", kind: .ownerTurn, at: 1_000, text: "words"),
            record("late", source: "codex", kind: .agentTurn, at: 5_000, until: 7_000, text: "words"),
            // A message whose words were held back is there, but cannot be found.
            record("held back", source: "codex", kind: .ownerTurn, at: 5_500, text: ""),
            record("tool", source: "codex", kind: .toolCall, at: 5_600, text: ""),
            record("title only", source: "capture", kind: .screenText, at: 6_000, title: "A title", text: ""),
            record("log", source: "capture", kind: .gap, at: 9_000, text: "")
        ])
        #expect(try store.recordedSources() == ["capture", "codex"])
        #expect(try store.searchCoverage() == SearchCoverage(sources: [
            .init(source: "capture", searched: 1, withoutWords: 0, recordedMs: 6_000..<9_000),
            .init(source: "codex", searched: 2, withoutWords: 1, recordedMs: 1_000..<7_000)
        ], hasForgotten: false))
        // A filter changes what was searched, and not what there is.
        #expect(try store.searchCoverage(matching: ActivityFilter(timeMs: 5_000..<6_000, kinds: [.ownerTurn])) == SearchCoverage(sources: [
            .init(source: "capture", searched: 0, withoutWords: 0, recordedMs: 6_000..<9_000),
            .init(source: "codex", searched: 0, withoutWords: 1, recordedMs: 1_000..<7_000)
        ], hasForgotten: false))
        try store.forget(.source("capture"))
        #expect(try store.searchCoverage().hasForgotten)
    }
}
