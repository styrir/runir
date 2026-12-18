import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct IngestTests {
    let sandbox: Sandbox
    let store: ActivityStore
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
    }

    @Test func everyFieldSurvivesAndASecondIngestChangesNothing() throws {
        let batch = [
            try ActivityRecord(
                source: "screen", sourceReference: "41", sessionID: "s", kind: .screenText, detail: "ocr",
                startMs: 1_700_000_000_123, endMs: 1_700_000_060_456, workingFolder: "/work/one", branch: "main",
                startedFrom: "desktop", appName: "Editor", appID: "example.editor", windowTitle: "Notes",
                address: "https://example.test/a", original: .row(database: "/data/other.sqlite", id: "41"),
                text: "Þetta er \0 prufa 🪶", withholding: [.localOnly, "audio"]),
            try ActivityRecord(source: "lines", sourceReference: "7", kind: .ownerTurn, startMs: 5,
                               original: .file(path: "/logs/a", offset: 99), text: "hello"),
            try ActivityRecord(source: "screen", sourceReference: "gap-1", kind: .gap, detail: "Capture off", startMs: 1, endMs: 4)
        ]
        #expect(try store.ingest(batch).inserted == 3)
        let first = try store.records()
        #expect(first == batch.sorted { $0.startMs < $1.startMs })

        let again = try store.ingest(batch)
        #expect(again.unchanged == 3 && again.inserted == 0 && again.updated == 0)
        #expect(try store.records() == first)
        #expect(try store.search("prufa").count == 1)
    }

    @Test func aChangedRecordIsUpdatedInPlaceInTheTextIndexToo() throws {
        try store.ingest([record("a", at: 10, text: "walrus"), record("b", text: "heron")])
        let report = try store.ingest([record("a", at: 10, until: 90, text: "puffin")])
        #expect(report.updated == 1)
        #expect(try store.count() == 2)
        #expect(try store.search("walrus").isEmpty)
        #expect(try store.search("puffin").map(\.endMs) == [90])

        // A change to the title or the address alone reaches the index as well.
        try store.ingest([record("b", title: "osprey", text: "heron")])
        #expect(try store.search("osprey heron").count == 1)
        try store.ingest([record("b", title: "osprey", address: "https://example.test/plover", text: "heron")])
        #expect(try store.search("osprey plover heron").count == 1)
        try store.ingest([record("b", title: "bittern", address: "https://example.test/dunlin", text: "heron")])
        #expect(try store.search("bittern dunlin heron").count == 1)
        #expect(try store.search("osprey").isEmpty && store.search("plover").isEmpty)
    }

    @Test func theSameItemIdInTwoSessionsIsTwoRecords() throws {
        // The contract: session-local ids carry their session in the reference.
        func item(_ session: String) throws -> ActivityRecord {
            try record("\(session)/key", at: session == "A" ? 10 : 20, session: session, text: "from \(session)")
        }
        #expect(try store.ingest([item("A"), item("B")]).inserted == 2)
        #expect(try store.forget(.timeMs(10..<11)).removed == 1)
        let report = try store.ingest([item("A"), item("B")])
        #expect(report.forgotten == 1 && report.unchanged == 1)
        #expect(try store.records().map(\.text) == ["from B"])
    }

    @Test func namesThatLookTheSameAreTheSameNameEverywhere() throws {
        let one = SourceID(rawValue: composed), other = SourceID(rawValue: decomposed)
        try store.ingest([record(composed, source: one)])
        #expect(try store.ingest([record(decomposed, source: other)]).inserted == 0)
        #expect(ActivityRecord.id(source: one, sourceReference: composed) == ActivityRecord.id(source: other, sourceReference: decomposed))
        #expect(try store.count(matching: ActivityFilter(sources: [other])) == 1)
        #expect(try store.forget(.source(other)).removed == 1)
        #expect(try store.ingest([record(composed, source: one), record(decomposed, source: other)]).forgotten == 2)
        // Projects too, whichever spelling the resolver, a filter or Forget uses.
        try store.ingest([record("plain")])
        try store.save(Project(id: decomposed, name: "One"))
        try store.attribute(ProjectAttribution(projectID: decomposed, confidence: 1), toWorkingFolder: "/work/one")
        #expect(try store.count(matching: ActivityFilter(project: .project(composed))) == 1)
        #expect(try store.count(matching: ActivityFilter(project: .project(decomposed))) == 1)
        #expect(try store.forget(.project(decomposed)).removed == 1)
        // Nothing beyond canonical equivalence is folded together.
        #expect(try store.ingest([record("cafe", source: one), record("CAFE", source: one)]).inserted == 2)
    }

    @Test func anOlderIngestCannotOverwriteANewerOne() throws {
        let store = store, once = Once()
        try store.ingest(from: VersionAdapter(position: 1, text: "first"))
        try store.ingest(from: VersionAdapter(position: 2, text: "older", beforeReturning: {
            try once.run { try store.ingest(from: VersionAdapter(position: 3, text: "newer")) }
        }))
        #expect(try store.records().map(\.text) == ["newer"])
        #expect(try store.cursor(of: "versions", inputID: "only")?.position == 3)
    }

    @Test func aResetDuringAnIngestIsNotUndone() throws {
        struct Counting: SourceAdapter {
            let inner: VersionAdapter, reads: @Sendable (SourceCursor?) -> Void
            var source: SourceID { inner.source }
            func inputs() throws -> [SourceInput] { try inner.inputs() }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                reads(cursor)
                return try inner.read(input, after: cursor)
            }
        }
        final class Seen: @unchecked Sendable { var positions: [Int64?] = [] }
        let store = store, once = Once(), seen = Seen()
        try store.ingest(from: VersionAdapter(position: 1, text: "first"))
        try store.ingest(from: Counting(
            inner: VersionAdapter(position: 2, text: "second", beforeReturning: { try once.run { try store.resetCursors(of: "versions") } }),
            reads: { seen.positions.append($0?.position) }))
        // What was read from position 1 was dropped, and read again from the start.
        #expect(seen.positions == [1, nil])

        // The same for an input that had never been saved when the reset came.
        seen.positions = []
        try store.resetCursors(of: "versions")
        let again = Once()
        try store.ingest(from: Counting(
            inner: VersionAdapter(position: 2, text: "second", beforeReturning: { try again.run { try store.resetCursors(of: "versions") } }),
            reads: { seen.positions.append($0?.position) }))
        #expect(seen.positions == [nil, nil])
    }

    @Test func recordsAreNotSavedWithoutTheirCursor() throws {
        try sandbox.append("a 10 first\n", to: "log")
        let adapter = LineAdapter(paths: [sandbox.path("log")])
        let outside = try RawDatabase(store.file.path)
        try outside.run("CREATE TRIGGER stop BEFORE INSERT ON cursors BEGIN SELECT RAISE(ABORT, 'no'); END")
        #expect(throws: ActivityStoreError.self) { try store.ingest(from: adapter) }
        #expect(try store.count() == 0)
        #expect(try store.search("first").isEmpty)
        try outside.run("DROP TRIGGER stop")
        #expect(try store.ingest(from: adapter).inserted == 1)
    }

    /// An adapter that opens its file by path and trusts what it finds, as a
    /// careless one would, and a file that is replaced right after being listed.
    struct Careless: SourceAdapter {
        let source: SourceID = "lines"
        let path: String
        let afterListing: @Sendable () -> Void
        func inputs() throws -> [SourceInput] {
            defer { afterListing() }
            return FileManager.default.fileExists(atPath: path) ? [try .file(path: path)] : []
        }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            try LineAdapter(paths: []).read(SourceInput(id: input.id), after: cursor)
        }
    }

    static func replace(_ path: String, with text: String) {
        unlink(path)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    @Test(arguments: [false, true]) func aFileReplacedAfterListingIsReadFromItsOwnStart(_ isCareful: Bool) throws {
        let path = sandbox.path("log"), once = Once()
        try sandbox.append("folder /work/one\na 10 first\n", to: "log")
        try store.ingest(from: LineAdapter(paths: [path]))
        let swap: @Sendable () -> Void = {
            once.run { Self.replace(path, with: "folder /work/two\nlonger 20 lines here\nb 30 second\n") }
        }
        let report = isCareful
            ? try store.ingest(from: LineAdapter(paths: [path], afterListing: swap))
            : try store.ingest(from: Careless(path: path, afterListing: swap))
        // Nothing skipped, and nothing under what was known of the old file.
        #expect(report.inserted == 2 && report.failed == 0 && report.failedInputs.isEmpty)
        #expect(try store.records().map(\.workingFolder) == ["/work/one", "/work/two", "/work/two"])
        #expect(try store.ingest(from: LineAdapter(paths: [path])) == IngestReport())
    }

    @Test func anInputThatKeepsChangingOrDisappearsIsReportedAndLeft() throws {
        let path = sandbox.path("log")
        try sandbox.append("a 10 first\n", to: "log")
        // Replaced after every listing.
        var report = try store.ingest(from: Careless(path: path, afterListing: { Self.replace(path, with: "a 10 first\n") }))
        #expect(report.failedInputs == [path] && report.inserted == 0)
        // Gone after the first.
        report = try store.ingest(from: Careless(path: path, afterListing: { unlink(path) }))
        #expect(report.failedInputs == [path] && report.inserted == 0)
        #expect(try store.cursor(of: "lines", inputID: path) == nil)
    }

    @Test func endlessInterferenceEnds() throws {
        let store = store
        final class Count: @unchecked Sendable { var reads = 0 }
        let count = Count()
        let report = try store.ingest(from: VersionAdapter(position: 1, text: "x", beforeReturning: {
            count.reads += 1
            try store.resetCursors(of: "versions")
        }))
        #expect(count.reads == ActivityStore.conflictLimit)
        #expect(report.failedInputs == ["only"] && report.inserted == 0)
        #expect(try store.ingest(from: VersionAdapter(position: 1, text: "x")).inserted == 1)
    }

    /// A listing that says how long the input is must not make a newer cursor
    /// look like one past the end, whenever the other ingest comes in.
    @Test(arguments: [false, true]) func anOlderListingCannotRollBackANewerIngest(_ afterReading: Bool) throws {
        let store = store, other = try sandbox.store(), once = Once()
        func adapter(_ position: Int64, _ text: String) -> VersionAdapter { VersionAdapter(position: position, text: text, isSized: true) }
        try store.ingest(from: adapter(1, "first"))
        let newer = adapter(3, "newer")
        let interfere: @Sendable () throws -> Void = { try once.run { _ = try other.ingest(from: newer) } }
        var older = adapter(2, "older")
        if afterReading { older.beforeReturning = interfere } else { older.afterListing = interfere }
        // It still lists the old length when asked again, so it is left for next time.
        #expect(try store.ingest(from: older).failedInputs == ["only"])
        #expect(try store.records().map(\.text) == ["newer"])
        #expect(try store.cursor(of: "versions", inputID: "only")?.position == 3)
    }

    /// Several inputs, each holding one record whose text tells how far it was read.
    struct Several: SourceAdapter {
        let source: SourceID = "several"
        let size: Int64
        var ids = ["a", "b", "c"]
        var afterReading: @Sendable (String) throws -> Void = { _ in }
        func inputs() -> [SourceInput] { ids.map { SourceInput(id: $0, size: size) } }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            var batch = SourceBatch(records: [], next: SourceCursor(position: size))
            if let cursor, cursor.position >= size { batch.next = cursor } else {
                batch.records = [try record(input.id, source: source, text: "\(input.id) at \(size)")]
            }
            try afterReading(input.id)
            return batch
        }
    }

    /// A conflict on one input says nothing about the listing of the others.
    @Test(arguments: ["a", "b", "c"]) func aConflictOnOneInputLeavesTheOthersCursorsAlone(_ conflicting: String) throws {
        let store = store, other = try sandbox.store(), once = Once()
        try store.ingest(from: Several(size: 1))
        let report = try store.ingest(from: Several(size: 2, afterReading: {
            if $0 == conflicting { try once.run { _ = try other.ingest(from: Several(size: 3)) } }
        }))
        for id in ["a", "b", "c"] { #expect(try store.cursor(of: "several", inputID: id)?.position == 3) }
        #expect(try store.records().map(\.text).sorted() == ["a at 3", "b at 3", "c at 3"])
        #expect(report.failedInputs.contains(conflicting))
    }

    @Test func aResetIsNoticedEvenWhenThereWasNothingNew() throws {
        let store = store, once = Once()
        try store.ingest(from: Several(size: 1, ids: ["a"]))
        try store.ingest(from: Several(size: 1, ids: ["a"], afterReading: { _ in
            try once.run { try store.resetCursors(of: "several") }
        }))
        #expect(try store.cursor(of: "several", inputID: "a")?.position == 1)
    }

    @Test func aGrowingInputIsReadToItsNewEndAfterAConflict() throws {
        // As above, but asked again the source lists the new length.
        struct Growing: SourceAdapter {
            final class State: @unchecked Sendable { var length: Int64 = 2 }
            let state = State(), interfere: @Sendable () throws -> Void
            var now: VersionAdapter { VersionAdapter(position: state.length, text: "v\(state.length)", isSized: true) }
            var source: SourceID { now.source }
            func inputs() throws -> [SourceInput] { try now.inputs() }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                let batch = try VersionAdapter(position: input.size!, text: "v\(input.size!)").read(input, after: cursor)
                state.length = 4
                try interfere()
                return batch
            }
        }
        let other = try sandbox.store(), once = Once()
        let report = try store.ingest(from: Growing(interfere: {
            try once.run { _ = try other.ingest(from: VersionAdapter(position: 3, text: "v3", isSized: true)) }
        }))
        #expect(report.failedInputs.isEmpty && report.updated == 1)
        #expect(try store.records().map(\.text) == ["v4"])
    }

    @Test func anIngestWithNothingNewStaysOutOfTheWay() throws {
        let store = store, once = Once()
        try store.ingest(from: VersionAdapter(position: 1, text: "first"))
        final class Count: @unchecked Sendable { var reads = 0 }
        let count = Count()
        let report = try store.ingest(from: VersionAdapter(position: 2, text: "second", beforeReturning: {
            count.reads += 1
            try once.run { _ = try store.ingest(from: VersionAdapter(position: 1, text: "first")) }
        }))
        #expect(count.reads == 1 && report.updated == 1)
    }

    @Test func aReferenceIsHandedBackAsTheSourceSpellsIt() throws {
        // A source whose own lookup compares bytes, as SQL does.
        struct Bytewise: SourceAdapter {
            let source: SourceID = "bytes"
            let spelling: String
            func inputs() -> [SourceInput] { [SourceInput(id: "database", identity: spelling == composed ? "new" : "old")] }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                SourceBatch(records: [try record(spelling, source: source)], next: SourceCursor(position: 1))
            }
            func deletedReferences(among references: [String]) throws -> Set<String> {
                Set(references.filter { !$0.utf8.elementsEqual(spelling.utf8) })
            }
        }
        #expect(try store.ingest(from: Bytewise(spelling: decomposed)).removed == 0)
        // Still one record when the source changes the spelling, and the new one is kept.
        let report = try store.ingest(from: Bytewise(spelling: composed))
        #expect(report.updated == 1 && report.removed == 0)
        #expect(try store.count() == 1)
    }

    @Test func aDeletionCheckThatFailsHalfWayRemovesNothing() throws {
        try store.ingest((0..<5001).map { try record("\($0)", source: "many") })
        let report = try store.ingest(from: DeletionAdapter(source: "many") {
            guard $0.count == 5000 else { throw CocoaError(.fileReadUnknown) }
            return [$0[0]]
        })
        #expect(report.deletionCheckFailed && report.removed == 0)
        #expect(try store.count() == 5001)
    }

    @Test func anAdapterWithoutDeletionsIsNotAskedAboutThem() throws {
        try store.ingest([record("x", source: "versions")])
        let report = try store.ingest(from: VersionAdapter(position: 1, text: "kept"))
        #expect(!report.deletionCheckFailed && report.removed == 0)
        #expect(throws: DeletionsNotReported.self) { try VersionAdapter(position: 1, text: "").deletedReferences(among: ["x"]) }
    }

    /// A source whose items have no revision: "a" was gone when one ingest asked,
    /// but it came back and another ingest saved it.
    @Test func anItemThatCameBackDuringTheDeletionCheckIsKept() throws {
        final class Source: @unchecked Sendable {
            var items = ["a", "b"]
            var afterCheck: () throws -> Void = {}
        }
        struct Adapter: SourceAdapter {
            let source: SourceID = "returning"
            let state: Source
            func inputs() -> [SourceInput] { [SourceInput(id: "all", identity: state.items.joined())] }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                SourceBatch(records: cursor == nil ? try state.items.map { try record($0, source: source) } : [], next: SourceCursor(position: 1))
            }
            func deletedReferences(among references: [String]) throws -> Set<String> {
                let gone = Set(references).subtracting(state.items)
                try state.afterCheck()
                return gone
            }
        }
        let state = Source(), store = store
        try store.ingest(from: Adapter(state: state))
        state.items = ["b"]
        state.afterCheck = {
            state.afterCheck = {}
            state.items = ["a", "b"]
            try store.ingest(from: Adapter(state: state))
        }
        let report = try store.ingest(from: Adapter(state: state))
        #expect(report.removed == 0 && !report.deletionCheckFailed)
        #expect(try store.records().map(\.sourceReference).sorted() == ["a", "b"])
        // Without anything in between it is removed as before.
        state.items = ["b"]
        #expect(try store.ingest(from: Adapter(state: state)).removed == 1)
    }

    /// The source deleted the item and gave its reference to another.
    @Test func textOfAnEarlierRevisionIsErasedFromTheFile() throws {
        func item(_ revision: String, _ text: String) throws -> ActivityRecord {
            try ActivityRecord(source: "alpha", sourceReference: "a", kind: .agentTurn, startMs: 1, text: text, sourceRevision: revision)
        }
        try store.ingest([item("1", "quetzalfeather")])
        #expect(try sandbox.storeFilesContain("etzalfeather"))
        let report = try store.ingest([item("2", "heron")])
        #expect(report.updated == 1 && report.erasure == .complete)
        #expect(try !sandbox.storeFilesContain("etzalfeather"))
        #expect(try store.search("heron").map(\.sourceRevision) == ["2"])
    }

    @Test func aReasonToWithholdIsKeptUpToDateAndNeverReadAsNone() throws {
        func item(_ reasons: Set<WithholdingReason>) throws -> ActivityRecord {
            try ActivityRecord(source: "alpha", sourceReference: "a", kind: .agentTurn, startMs: 1, withholding: reasons)
        }
        try store.ingest([item([])])
        #expect(try store.ingest([item([.localOnly])]).updated == 1)
        #expect(try store.records().map(\.withholding) == [[.localOnly]])
        _ = try store.locked { try store.database.run("UPDATE records SET withholding='damaged'") }
        #expect(try store.records().map(\.withholding) == [[.localOnly]])
        #expect(try store.ingest([item([])]).updated == 1)
        #expect(try store.records().map(\.withholding) == [[]])
    }

    @Test func theResolvedProjectSurvivesAnUpdateUntilTheFolderChanges() throws {
        try store.save(Project(id: "p", name: "One"))
        try store.ingest([record("a", text: "first")])
        let one = ProjectAttribution(projectID: "p", confidence: 0.9)
        #expect(try store.attribute(one, toWorkingFolder: "/work/one") == 1)

        #expect(try store.ingest([record("a", text: "first")]).unchanged == 1)
        try store.ingest([record("a", text: "second")])
        #expect(try store.records().first?.project == one)

        try store.ingest([record("a", folder: "/work/two", text: "second")])
        #expect(try store.records().first?.project == nil)
        #expect(try store.unattributedWorkingFolders() == ["/work/two"])
    }

    @Test func aGrowingFileResumesWhereItStopped() throws {
        try sandbox.append("folder /work/one\n# note\na 10 first words\nbroken\nb 20 sec", to: "log")
        let adapter = LineAdapter(paths: [sandbox.path("log")])
        var report = try store.ingest(from: adapter)
        #expect(report.inserted == 1 && report.skipped == 1 && report.failed == 1 && report.failedInputs.isEmpty)
        #expect(try store.cursor(of: "lines", inputID: sandbox.path("log"))
            == SourceCursor(position: 48, state: "/work/one"))

        // The half-written line is completed; nothing before it is read again,
        // and the folder learned earlier still applies. A new instance proves
        // the cursor came from disk.
        try sandbox.append("ond words\nc 30 third\n", to: "log")
        report = try sandbox.store().ingest(from: adapter)
        #expect(report.inserted == 2 && report.unchanged == 0 && report.skipped == 0 && report.failed == 0)
        let records = try store.records()
        #expect(records.map(\.text) == ["first words", "second words", "third"])
        #expect(records.allSatisfy { $0.workingFolder == "/work/one" })

        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    @Test func aReplacedFileOrResetCursorIsReadAgainWithoutDuplicates() throws {
        try sandbox.append("a 10 first\nb 20 second\n", to: "log")
        let adapter = LineAdapter(paths: [sandbox.path("log")])
        try store.ingest(from: adapter)

        try store.resetCursors(of: "lines")
        #expect(try store.ingest(from: adapter).unchanged == 2)

        // Same length, different file.
        try FileManager.default.moveItem(atPath: sandbox.path("log"), toPath: sandbox.path("old"))
        try sandbox.append("a 10 first\nc 30 thirdd\n", to: "log")
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 1 && report.unchanged == 1)
        #expect(try store.count() == 3)
    }

    @Test func oneUnreadableInputDoesNotStopTheOthers() throws {
        try sandbox.append("a 10 first\n", to: "log")
        let report = try store.ingest(from: LineAdapter(paths: [sandbox.path("missing"), sandbox.path("log")]))
        #expect(report.failedInputs == [sandbox.path("missing")])
        #expect(report.inserted == 1)
    }

    @Test func anAdapterThatStandsStillOrSpeaksForAnotherSourceIsContained() throws {
        struct Stuck: SourceAdapter {
            let source: SourceID = "stuck"
            func inputs() -> [SourceInput] { [SourceInput(id: "only")] }
            func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
                SourceBatch(records: [try record("x", source: "alpha")], next: SourceCursor(position: 1), hasMore: true)
            }
        }
        let report = try store.ingest(from: Stuck())
        #expect(report.failedInputs == ["only"])
        #expect(report.failed == 2 && report.inserted == 0)
        #expect(try store.count() == 0)
    }

    @Test func whatTheSourceDeletedIsRemovedAndErased() throws {
        try sandbox.append("a 10 quetzalfeather\nb 20 kept\n", to: "log")
        var adapter = LineAdapter(paths: [sandbox.path("log")])
        try store.ingest(from: adapter)

        // "Cannot tell" is not "deleted".
        adapter.deleted = nil
        #expect(try store.ingest(from: adapter).deletionCheckFailed)
        #expect(try store.count() == 2)

        adapter.deleted = ["a"]
        #expect(try store.ingest(from: adapter).removed == 1)
        #expect(try store.records().map(\.text) == ["kept"])
        #expect(try !sandbox.storeFilesContain("etzalfeather"))
    }

    @Test func aRecordThatMakesNoSenseCannotBeBuilt() {
        #expect(throws: ActivityStoreError.self) { try record("", text: "x") }
        #expect(throws: ActivityStoreError.self) { try record("a\0b") }
        #expect(throws: ActivityStoreError.self) { try record("a", at: 10, until: 9) }
    }

    @Test func printingARecordDoesNotShowItsText() throws {
        let secret = try record("a", title: "quetzal", address: "quetzal", text: "quetzal")
        #expect(!"\(secret) \(String(reflecting: secret)) \([secret])".contains("quetzal"))
        var dumped = ""
        dump(secret, to: &dumped)
        dump([secret], to: &dumped)
        dump(SourceBatch(records: [secret], next: SourceCursor(position: 1)), to: &dumped)
        #expect(dumped.contains(secret.id) && !dumped.contains("quetzal"))
    }
}
