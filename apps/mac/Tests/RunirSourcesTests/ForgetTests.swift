import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct ForgetTests {
    let sandbox: Sandbox
    let store: ActivityStore
    let batch: [ActivityRecord]

    // Each searchable field has a word of its own, only on records each scope covers.
    static let words = ["quetzalfeather", "wagtailstone", "kittiwakebrook"]
    // One text is long enough to fill pages of its own: SQLite frees those without
    // wiping them, so only rewriting the file gets rid of it.
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        batch = try [
            record("before", source: "keep", at: 10, folder: "/work/two", text: "common before"),
            record("target", source: "drop", at: 100, until: 250, title: "Wagtailstone",
                   address: "https://example.test/Kittiwakebrook", text: "common Quetzalfeather"),
            record("target2", source: "drop", at: 200, text: "common " + String(repeating: "quetzalfeather again ", count: 2000)),
            record("after", source: "keep", at: 300, folder: "/work/two", text: "common after")
        ]
        try store.save(Project(id: "p", name: "One"))
        try store.ingest(batch)
        try store.attribute(ProjectAttribution(projectID: "p", confidence: 1), toWorkingFolder: "/work/one")
    }

    @Test(arguments: [ForgetScope.source("drop"), .timeMs(200..<300), .project("p")])
    func forgetRemovesRecordsAndTheirTextForGood(_ scope: ForgetScope) throws {
        for word in Self.words {
            #expect(try !store.search(word).isEmpty)
            #expect(try sandbox.storeFilesContain(String(word.dropFirst(2))))
        }

        #expect(try store.forget(scope) == ForgetResult(removed: 2, erasure: .complete))

        #expect(try store.records().map(\.sourceReference) == ["before", "after"])
        // Not in the file, its index or its write-ahead log either.
        for word in Self.words {
            #expect(try store.search(word).isEmpty)
            #expect(try !sandbox.storeFilesContain(String(word.dropFirst(2))))
        }
        // The index still points at the right records after the file was rewritten.
        #expect(try store.search("before").map(\.sourceReference) == ["before"])
        #expect(try store.search("after").map(\.sourceReference) == ["after"])

        // Reading the source again does not bring them back; new activity is accepted.
        let report = try store.ingest(batch + [record("new", source: "drop", at: 210, text: "fresh")])
        #expect(report.forgotten == 2 && report.unchanged == 2 && report.inserted == 1)
        #expect(try store.search("quetzalfeather").isEmpty)
    }

    /// A session can be begun in a terminal and carried on in T3 Code. Only what names T3 Code goes, and it stays away.
    @Test func forgettingT3CodeTakesOnlyWhatNamesItFromAMixedSession() throws {
        typealias F = ClaudeFixture
        let adapter = ClaudeCodeAdapter(root: sandbox.claudeRoot), other = try Sandbox(), store = try other.store()
        let file = try sandbox.writeClaude("alpha/s1.jsonl", [
            F.user("terminalword", uuid: "u1", at: 1),
            F.user("markedword", uuid: "u2", at: 2, entrypoint: "t3-code"),
            F.assistant(blocks: [F.text("answerword")], uuid: "a2", at: 3, entrypoint: "t3-code"),
            F.user("t3-code in words alone", uuid: "u3", at: 4)
        ])
        try #require(try store.ingest(from: adapter).inserted == 4)

        #expect(try store.count(.source("t3-code"), around: .max).before == 2)
        #expect(try store.forget(.source("t3-code")) == ForgetResult(removed: 2, erasure: .complete))
        #expect(try store.records().map(\.text) == ["terminalword", "t3-code in words alone"])

        try sandbox.appendClaude(F.user("laterword", uuid: "u4", at: 5) + "\n", toPath: file)
        #expect(try store.ingest(from: adapter).forgotten == 2)
        #expect(try store.records().map(\.text) == ["terminalword", "t3-code in words alone", "laterword"])
    }

    /// When much of the store goes, the index is made anew instead of record by record.
    @Test func forgettingMostOfTheStoreKeepsTheIndexInStepAfterwards() throws {
        let before = try store.locked { try store.database.query("SELECT type, name, sql FROM sqlite_schema ORDER BY type, name") { "\($0.text(0)!) \($0.text(1)!) \($0.text(2) ?? "")" } }
        #expect(try store.forget(.timeMs(50..<400)) == ForgetResult(removed: 3, erasure: .complete))
        #expect(try store.search("common").map(\.sourceReference) == ["before"])
        #expect(try store.locked { try store.database.query("SELECT type, name, sql FROM sqlite_schema ORDER BY type, name") { "\($0.text(0)!) \($0.text(1)!) \($0.text(2) ?? "")" } } == before)
        // Records that come and go later are still followed, also by a store that was open meanwhile.
        try store.ingest([record("late", source: "late", at: 500, text: "common late"), record("later", source: "late", at: 600, text: "common later")])
        #expect(try store.search("common").count == 3)
        #expect(try store.ingest(from: DeletionAdapter(source: "late") { _ in ["late"] }).removed == 1)
        #expect(Set(try store.search("common").map(\.sourceReference)) == ["before", "later"])
        try LargeForgetTests.checkIndex(store)
    }

    @Test func forgettingNothingRemovesNothing() throws {
        #expect(try store.forget(.source("absent")) == ForgetResult(removed: 0, erasure: .complete))
        #expect(try store.forget(.timeMs(150..<150)).removed == 0)
        #expect(try store.count() == 4)
    }

    @Test func anEraseHeldUpByAReaderIsReportedAndFinishedLater() throws {
        let impatient = try ActivityStore(directory: sandbox.storeFolder, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
        let reader = try RawDatabase(store.file.path)
        try reader.run("BEGIN; SELECT count(*) FROM records;")

        #expect(try impatient.forget(.source("drop")) == ForgetResult(removed: 2, erasure: .waiting))
        #expect(try impatient.search("quetzalfeather").isEmpty)
        #expect(try impatient.finishErasing() == false)

        try reader.run("COMMIT")
        // Opening the store is enough to finish the job.
        _ = try sandbox.store()
        #expect(try !sandbox.storeFilesContain("etzalfeather"))
        #expect(try impatient.finishErasing())
    }

    @Test func finishingOneErasureDoesNotHideALaterOne() throws {
        let one = try ActivityStore(directory: sandbox.storeFolder, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
        let two = try ActivityStore(directory: sandbox.storeFolder, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
        // The first store's cleanup, held still between rewriting the file and
        // noting that it is done, while the second store deletes more.
        try one.locked { try one.database.execute("INSERT INTO erasures DEFAULT VALUES") }
        let generation = try #require(try one.pendingErasure())
        #expect(try one.rewriteFile())
        let reader = try RawDatabase(store.file.path)
        try reader.run("BEGIN; SELECT count(*) FROM records;")
        #expect(try two.forget(.source("drop")).erasure == .waiting)
        try one.locked { try one.clearErasures(through: generation) }
        try reader.run("COMMIT")

        #expect(try one.pendingErasure() != nil)
        #expect(try sandbox.storeFilesContain("etzalfeather"))
        #expect(try sandbox.store().finishErasing())
        #expect(try !sandbox.storeFilesContain("etzalfeather"))
        #expect(try one.pendingErasure() == nil)
    }

    @Test func aSourcesDeletionThatIsHeldUpIsReportedAndRetried() throws {
        let impatient = try ActivityStore(directory: sandbox.storeFolder, migrations: StoreSchema.migrations, busyTimeoutMs: 20)
        try sandbox.append("a 10 \(String(repeating: "dotterelmarsh", count: 2000))\nb 20 kept\n", to: "log")
        var adapter = LineAdapter(paths: [sandbox.path("log")])
        #expect(try impatient.ingest(from: adapter).erasure == .complete)

        let reader = try RawDatabase(store.file.path)
        try reader.run("BEGIN; SELECT count(*) FROM records;")
        adapter.deleted = ["a"]
        let report = try impatient.ingest(from: adapter)
        #expect(report.removed == 1 && report.erasure == .waiting)
        // Still reported while it lasts, by any kind of ingest.
        #expect(try impatient.ingest(from: adapter).erasure == .waiting)
        #expect(try impatient.ingest([]).erasure == .waiting)

        try reader.run("COMMIT")
        #expect(try impatient.ingest(from: adapter) == IngestReport())
        #expect(try !sandbox.storeFilesContain("tterelmarsh"))
    }

    @Test func anErasureThatFailsForAnotherReasonSaysSo() throws {
        // Inside a transaction SQLite refuses to rewrite the file: a failure that is not contention.
        try store.locked { try store.database.execute("INSERT INTO erasures DEFAULT VALUES; BEGIN") }
        guard case .failed = try store.erase() else { Issue.record("expected a failure"); return }
        #expect(throws: ActivityStoreError.self) { try store.finishErasing() }
        try store.locked { try store.database.execute("COMMIT") }
        #expect(try store.finishErasing())
    }

    @Test func anotherStoreCanDeleteRightAfterAForget() throws {
        // Both are open before anything is written; the second has not touched
        // the records when the first one's Forget rewrites the file.
        let other = try Sandbox()
        let one = try other.store(), two = try other.store()
        try one.ingest([record("gone", source: "a", text: "avocet"), record("x", source: "b")])
        #expect(try one.forget(.source("b")).erased)
        let report = try two.ingest(from: DeletionAdapter(source: "a") { Set($0) })
        #expect(report.removed == 1 && report.erasure == .complete)
        #expect(try one.search("avocet").isEmpty && two.search("avocet").isEmpty)
    }
}
