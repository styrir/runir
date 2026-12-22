import Foundation
import MinniCore
import Testing
import TestSupport
@testable import RunirCompanion
@testable import RunirSources

/// An invented day, 14 December 2026 in UTC, and a clock that stands at its noon.
private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    calendar.locale = Locale(identifier: "en_GB")
    return calendar
}()
private func at(_ hour: Int, _ minute: Int = 0, day: Int = 14) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}
private func item(_ reference: String, _ source: SourceID, _ kind: ActivityKind, _ time: Date, until end: Date? = nil,
                  detail: String? = nil, text: String = "") throws -> ActivityRecord {
    try ActivityRecord(source: source, sourceReference: reference, sessionID: "one", kind: kind, detail: detail,
                       startMs: time.milliseconds, endMs: end?.milliseconds, workingFolder: source == "capture" ? nil : "/work/example", text: text)
}

@Suite(.limited) struct RecollectionFilterTests {
    @Test func timeChoicesAreWholeLocalDaysUpToTheEndOfToday() {
        func range(_ time: RecollectionFilters.Time) -> Range<Date>? { time.range(now: at(12), calendar: calendar) }
        #expect(range(.any) == nil)
        #expect(range(.today) == at(0)..<at(0, day: 15))
        #expect(range(.yesterday) == at(0, day: 13)..<at(0))
        #expect(range(.last7Days) == at(0, day: 8)..<at(0, day: 15))
        #expect(range(.last30Days)?.upperBound == at(0, day: 15))
        // Both days are included, in whichever order they are given.
        #expect(range(.days(at(9, day: 3), at(8, day: 5))) == at(0, day: 3)..<at(0, day: 6))
        #expect(range(.days(at(9, day: 5), at(8, day: 3))) == at(0, day: 3)..<at(0, day: 6))
    }
}

/// What the screen says when nothing is found.
@Suite(.limited) struct RecollectionMissTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: ActivityStore
    init() throws { store = try ActivityStore(directory: directory) }

    private func explain(_ words: String, _ filters: RecollectionFilters = .init(time: .today), capture: CaptureKnowledge, now: Date = at(12),
                         reading: String? = nil, problem: String? = nil, leftOut: [String] = []) throws -> RecollectionMiss {
        let range = filters.time.range(now: now, calendar: calendar)
        var days: [TimelineDay] = []
        if let range {
            var builder = StretchBuilder(timeZone: calendar.timeZone)
            try builder.replace(range: range, with: store.timelineRecords(in: range))
            var date = range.lowerBound
            while date < range.upperBound { days.append(builder.day(containing: date, asOf: now)); date = days.last!.extent.upperBound }
        }
        return RecollectionMiss(
            words: words, filters: filters, coverage: try store.searchCoverage(matching: filters.activityFilter(now: now, calendar: calendar)),
            days: range == nil ? nil : days, capture: capture, reading: reading, problem: problem, leftOut: leftOut, foundOutsideFilters: false, now: now, calendar: calendar)
    }

    @Test func itNamesWhatWasSearchedAndTheGapsAndRulesThatCouldExplainAMiss() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var records = [
            try item("prompt", "codex", .ownerTurn, at(8), text: "words"), try item("reply", "codex", .agentTurn, at(8, 1), until: at(9), text: "words"),
            try item("held back", "codex", .ownerTurn, at(9), text: ""), try item("screen", "capture", .screenText, at(8, 30), text: "words")
        ]
        // Locked from 09:00 to 09:40, then a site that is not captured for 35 minutes.
        for minute in 0..<40 { records.append(try item("l\(minute)", "capture", .gap, at(9, minute), detail: "Locked, asleep or paused")) }
        for minute in 0..<35 { records.append(try item("e\(minute)", "capture", .gap, at(10, minute), detail: "Excluded from capture")) }
        try store.ingest(records)
        let config = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: ["bank.example", "*.mail.example"], areasRoot: nil, ownerEmails: [],
                                 obsidianVaultRoots: [], appDecisions: [
            "dev.example.mahjong": AppDecision(decision: .deny, name: "Mahjong", decidedAt: at(7).milliseconds, source: .settings),
            "dev.example.chess": AppDecision(decision: .deny, name: "Chess", decidedAt: at(10, 52).milliseconds, source: .settings),
            "dev.example.later": AppDecision(decision: .deny, name: "Later", decidedAt: at(9, day: 16).milliseconds, source: .settings),
            "dev.example.notes": AppDecision(decision: .allow, name: "Notes", decidedAt: 0, source: .settings)
        ])
        let miss = try explain("chess opening", capture: .rules(config))
        #expect(miss.searched == "Searched 2 items from Codex and 1 from Capture, 14 Dec, for “chess opening”.")
        #expect(miss.captureGaps == ["14 Dec 09:00–09:40 · Locked, asleep or paused", "14 Dec 10:00–10:35 · Excluded from capture"])
        #expect(miss.quietTimes == ["14 Dec 00:00–08:00", "14 Dec 09:01–12:00"])
        // The app the words name comes first. A choice made after the time asked for explains nothing.
        #expect(miss.rules.first == "Chess: not allowed since 14 Dec 10:52")
        #expect(miss.rules.contains("Mahjong: not allowed since 14 Dec 07:00"))
        #expect(!miss.rules.contains { $0.contains("Later") || $0.contains("Notes") })
        #expect(miss.rules.contains("Blocked websites: bank.example, mail.example"))
        #expect(miss.rules.contains { $0.contains("without a choice") })
        #expect(miss.limits.contains("1 message or capture from this time holds no searchable words."))
        #expect(miss.limits.contains { $0.contains("tool output") })
        #expect(!miss.limits.contains { $0.contains("Forget") })

        try store.forget(.source("capture"))
        #expect(try explain("chess", capture: .rules(config)).limits.contains { $0.contains("Forget") })
    }

    /// With the capture agent's data on hold nothing is known of its rules, and
    /// a filter that leaves capture out makes them beside the point.
    @Test func itSaysWhenScreenCaptureWasNotSearched() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.ingest([item("prompt", "codex", .ownerTurn, at(8), text: "words"), item("pi", "pi", .ownerTurn, at(8, day: 2), text: "words")])
        let held = try explain("chess", capture: .notRead)
        #expect(held.limits.first == "Screen capture isn’t being read, so anything you only saw on screen or copied can’t be found here.")
        #expect(held.rules.isEmpty && held.captureGaps.isEmpty)
        #expect(held.limits.contains("Nothing from Pi is stored for this time. What there is runs from 2 Dec to 2 Dec."))

        var filters = RecollectionFilters(time: .today)
        filters.source = "codex"
        let config = MinniConfig(excludedDomains: ["bank.example"], appDecisions: [:])
        let sessions = try explain("chess", filters, capture: .rules(config))
        #expect(sessions.searched == "Searched 1 item from Codex, 14 Dec, for “chess”.")
        #expect(sessions.rules.isEmpty && sessions.limits.contains("Screen capture was left out by your filters."))
        #expect(!sessions.limits.contains { $0.contains("Pi") })
        #expect(try explain("chess", capture: .unreadable).limits.contains("The capture settings couldn’t be read, so the rules that apply are unknown."))
    }

    /// What is said of screen capture follows from what the store holds, not from the build.
    @Test func whatWasCapturedEarlierIsSearchedAndSaidToBe() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.ingest([item("prompt", "codex", .ownerTurn, at(8), text: "words"), item("screen", "capture", .screenText, at(8, 30), text: "words")])
        let miss = try explain("chess", capture: .notRead)
        #expect(miss.searched == "Searched 1 item from Capture and 1 from Codex, 14 Dec, for “chess”.")
        #expect(miss.limits.first == "Screen capture isn’t being read now. What was read before was searched, but anything you only saw or copied since then can’t be found here.")
        #expect(!miss.limits.contains { $0.contains("on screen or copied can’t") })
    }

    /// What cannot be looked for is named.
    @Test func itNamesWordsThatCannotBeLookedFor() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try explain("chess 🎉 --", capture: .notRead, leftOut: ["🎉", "--"]).limits.contains("“🎉” and “--” were left out: symbols on their own can’t be searched."))
        let unspaced = "Text written without spaces between words, such as Chinese, Japanese or Thai, is found only by how a stretch of it begins. A word further in can’t be found."
        for words in ["東京", "会議 notes", "カメラ", "กรุงเทพ"] { #expect(try explain(words, capture: .notRead).limits.contains(unspaced), "\(words)") }
        for words in ["café", "서울", "Москва"] { #expect(try !explain(words, capture: .notRead).limits.contains(unspaced), "\(words)") }
    }

    @Test func itSaysWhenThereIsNothingToSearchOrReadingIsNotDoneOrTheTimeIsTooLong() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let empty = try explain("chess", capture: .notRead, reading: "Reading Codex · 2 of 9")
        #expect(empty.searched == "There was nothing to search, 14 Dec, for “chess”.")
        #expect(empty.limits.first == "Rúnir is still reading, so more may turn up: Reading Codex · 2 of 9.")
        try store.ingest([item("old", "codex", .ownerTurn, at(8, day: 1), text: "words")])
        let any = try explain("chess", .init(), capture: .notRead)
        #expect(any.searched == "Searched 1 item from Codex, any time, for “chess”.")
        let failed = try explain("chess", .init(), capture: .notRead, problem: "Codex · Couldn’t read 2 inputs")
        #expect(failed.limits.first == "The last update had problems, so something may be missing: Codex · Couldn’t read 2 inputs.")
        #expect(any.gapNote == "Gaps aren’t listed for more than 31 days at once. Choose a shorter time to see them.")
    }
}

/// The search behind the section and the quick panel.
@Suite(.limited) @MainActor
struct RecollectionModelTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: ActivityStore
    init() throws { store = try ActivityStore(directory: directory) }

    /// Gives one prompt per pass, the first "heron 1".
    private func feed(list: @escaping @Sendable () -> Void = {}) -> CoordinatorFeed {
        CoordinatorFeed(source: "codex", list: list, readBatch: { cursor in
            let number = (cursor?.position ?? 0) + 1
            guard number <= 2 else { return SourceBatch(records: [], next: cursor!) }
            return SourceBatch(records: [try item("prompt \(number)", "codex", .ownerTurn, at(8, Int(number)), text: "heron \(number)")],
                               next: SourceCursor(position: number))
        })
    }

    private func texts(_ model: RecollectionModel) -> [String]? {
        guard case .found(let results) = model.outcome else { return nil }
        return results.matches.map(\.item.text.plain)
    }

    @Test func resultsFollowNewDataAndGoAtOnceWithAForget() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The fourth pass is the one a Forget ends with, after it has deleted.
        let gate = IngestGate(), passes = LockedCounter()
        let coordinator = IngestCoordinator(store: store, adapters: [feed { passes.increment(); if passes.value == 4 { gate.pause() } }])
        let model = RecollectionModel(ingest: coordinator)
        #expect(model.outcome == .nothingAsked)
        await model.run()
        #expect(model.scope == "Nothing has been read yet, so there is nothing to search.")
        await coordinator.run()
        model.words = "heron"
        await model.run()
        #expect(texts(model) == ["heron 1"])
        #expect(model.sources == ["codex"])
        // Neither before a search nor beside its results is capture passed over.
        let noCapture = "Screen capture isn’t being read, so anything you only saw on screen or copied can’t be found here."
        #expect(model.scope == "Searches your prompts and agents’ replies from Codex, on this Mac only. " + noCapture)
        #expect(model.notes == [noCapture])
        model.filters.source = "codex"
        #expect(model.notes == [])
        model.filters.source = nil
        model.words = "heron 🎉"
        await model.run()
        #expect(model.notes == [noCapture, "“🎉” was left out: symbols on their own can’t be searched."])
        model.words = "🎉"
        await model.run()
        #expect(model.outcome == .unsearchable)
        model.words = "heron"
        await model.run()
        let first = try #require({ if case .found(let results) = model.outcome { results.matches.first } else { nil } }())
        #expect(first.why == "Exact words · Prompt")

        // New data asks for the search to be run again. What is shown stays meanwhile.
        let before = model.request
        await coordinator.run()
        #expect(model.request != before && texts(model) == ["heron 1"])
        await model.run()
        #expect(texts(model) == ["heron 2", "heron 1"])
        await model.open(first.id)
        #expect(model.moment?.nearby.count == 2)

        // While it is at work nothing is shown, whether or not the view has run the search again.
        let removing = Task { try await coordinator.forget(.timeMs(at(8, 1).milliseconds..<at(8, 2).milliseconds)) }
        await gate.wait()
        #expect(model.outcome == .removing)
        await model.run()
        #expect(model.moment == nil && model.outcome == .removing)
        gate.release.signal()
        #expect(try await removing.value.removed == 1)
        #expect(model.request != before && !coordinator.isRemoving)
        await model.run()
        #expect(texts(model) == ["heron 2"])
        #expect(model.moment == nil && model.momentProblem == "That moment has been removed.")
    }

    @Test func aMissIsExplainedWithTheRulesOfTheFolderInUse() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let sandbox = try Sandbox(config: MinniConfig(excludedDomains: ["bank.example"], appDecisions: [
            "dev.example.chess": AppDecision(decision: .deny, name: "Chess", decidedAt: 0, source: .settings)]))
        defer { sandbox.remove() }
        let coordinator = IngestCoordinator(store: store, adapters: [feed()], capture: sandbox.settings)
        await coordinator.run()
        let model = RecollectionModel(ingest: coordinator)
        model.words = "chess"
        await model.run()
        guard case .missed(let miss?) = model.outcome else { Issue.record("not a miss"); return }
        #expect(miss.rules.first == "Chess: not allowed")
        #expect(!miss.foundOutsideFilters)

        // Something a filter hides is said to be there.
        model.words = "heron"
        model.filters.source = "pi"
        await model.run()
        guard case .missed(let filtered?) = model.outcome else { Issue.record("not a miss"); return }
        #expect(filtered.foundOutsideFilters && filtered.searched.hasPrefix("There was nothing to search"))
    }
}

/// Three items, and then whatever `gone` says is gone at the source.
private struct ShrinkingFeed: SourceAdapter {
    let source: SourceID = "codex"
    let gone: LockedCounter
    let failsAfterwards: Bool
    var reconcilesFirst: Bool { true }

    func inputs() throws -> [SourceInput] {
        if failsAfterwards, gone.value > 0 { throw SourceRefusal(reason: "Fixture unavailable") }
        return [SourceInput(id: "one")]
    }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        if let cursor { return SourceBatch(records: [], next: cursor) }
        return SourceBatch(records: [
            try item("secret", source, .ownerTurn, at(8, 1), text: "heron secret"), try item("kept", source, .ownerTurn, at(8, 2), text: "heron kept"),
            try item("near", source, .agentTurn, at(8, 1), text: "neighbour secret")
        ], next: SourceCursor(position: 1))
    }
    func deletedReferences(among references: [String]) throws -> Set<String> {
        gone.value > 0 ? Set(references).intersection(["secret", "near"]) : []
    }
}

/// Between the end of a removal and the next search, what was found before it
/// must not be drawn from memory.
@Suite(.limited) @MainActor
struct RecollectionAfterRemovalTests {
    enum Removal: CaseIterable { case forget, deletedAtTheSource, deletedAtTheSourceThenFailed }

    @Test(arguments: Removal.allCases) func nothingFoundBeforeARemovalIsDrawnAfterIt(_ removal: Removal) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ActivityStore(directory: directory), gone = LockedCounter()
        let coordinator = IngestCoordinator(store: store, adapters: [ShrinkingFeed(gone: gone, failsAfterwards: removal == .deletedAtTheSourceThenFailed)])
        await coordinator.run()
        let quickSearch = QuickSearch(ingest: coordinator, register: { _, _ in .failure(.heldByAnotherApp) }) { _, _ in }
        let section = RecollectionModel(ingest: coordinator), panel = quickSearch.model, reading = RecollectionModel(ingest: coordinator)
        func drawn(_ model: RecollectionModel) -> [String] {
            var texts = model.moment.map { [$0.item.text.plain] + $0.nearby.map(\.text.plain) } ?? []
            if case .found(let results) = model.outcome { texts += results.matches.map(\.item.text.plain) }
            return texts
        }
        for model in [section, panel, reading] { model.words = "heron"; await model.run() }
        await reading.open(ActivityRecord.id(source: "codex", sourceReference: "kept"))
        #expect(drawn(section) == ["heron kept", "heron secret"] && drawn(panel) == drawn(section))
        #expect(Set(drawn(reading)) == ["heron kept", "heron secret", "neighbour secret"])

        if removal == .forget {
            #expect(try await coordinator.forget(.timeMs(at(8, 1).milliseconds..<at(8, 2).milliseconds)).removed == 2)
        } else {
            gone.increment()
            await coordinator.run()
        }
        #expect(try store.count() == 1)
        // Nothing has run the searches again: this is the first frame drawn.
        for model in [section, panel, reading] {
            #expect(drawn(model) == [], "\(removal)")
            #expect(model.outcome == .outdated && model.request.revision == coordinator.timeline.revision)
        }
        for model in [section, panel, reading] { await model.run() }
        #expect(drawn(section) == ["heron kept"] && drawn(panel) == ["heron kept"])
        // The moment that was open is still there, without its neighbours.
        #expect(Set(drawn(reading)) == ["heron kept"] && reading.moment?.nearby.count == 1)
    }
}

/// The keys that open the quick panel. No test asks macOS for real ones: they
/// would be taken from whoever is using this Mac.
@Suite(.limited) @MainActor struct QuickSearchShortcutTests {
    private final class Keys { var held: [String] = []; var answers: [String: HotKey.Refusal] = [:] }

    @Test func theKeysAreTheOwnersToChooseAndTheTextSaysNoMoreThanIsKnown() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = MemoryDefaults()
        let ingest = IngestCoordinator(store: try ActivityStore(directory: directory), adapters: []), keys = Keys()
        func make(_ defaults: UserDefaults?) -> QuickSearch {
            QuickSearch(ingest: ingest, defaults: defaults, register: { key, _ in
                if let refusal = keys.answers[key.label] { return .failure(refusal) }
                keys.held.append(key.label)
                return .success { keys.held.removeAll { $0 == key.label } }
            }) { _, _ in }
        }
        let first = make(defaults)
        #expect(first.shortcut == "⌥⇧Space" && keys.held == ["⌥⇧Space"])
        // macOS does not tell when another app has the same keys in the ordinary way.
        #expect(first.help == "⌥⇧Space opens quick search from any app. If something else opens, another app uses the same keys: choose others in Settings.")

        keys.answers = ["⇧⌘Space": .usedByMacOS, "⌃⇧Space": .heldByAnotherApp]
        first.hotKey = .commandShiftSpace
        #expect(first.shortcut == nil && keys.held == [])
        #expect(first.help == "macOS itself uses ⇧⌘Space. Choose other keys in Settings. The Quick search button works either way.")
        first.hotKey = .controlShiftSpace
        #expect(first.help == "Another app holds ⌃⇧Space. Choose other keys in Settings. The Quick search button works either way.")
        first.hotKey = .optionSpace
        #expect(first.shortcut == "⌥Space" && keys.held == ["⌥Space"])
        // The choice is kept, also the choice to have none.
        #expect(make(defaults).hotKey == .optionSpace)
        first.hotKey = nil
        #expect(first.shortcut == nil && first.help == "Quick search has no keys of its own. Choose some in Settings.")
        #expect(make(defaults).hotKey == nil)
        // A test run has no place to keep it outside its own folder, and leaves the owner's alone.
        let testRun = make(nil)
        #expect(testRun.hotKey == .quickSearch)
        testRun.hotKey = .optionSpace
        #expect(testRun.shortcut == "⌥Space" && make(nil).hotKey == .quickSearch && make(defaults).hotKey == nil)
        defaults.set("no such keys", forKey: QuickSearch.storedKey)
        #expect(make(defaults).hotKey == .quickSearch)
    }
}
