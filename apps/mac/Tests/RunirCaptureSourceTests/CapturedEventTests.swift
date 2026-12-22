import Foundation
@testable import MinniCore
@testable import RunirCaptureSource
@testable import RunirSources
import Testing
import TestSupport

@Suite(.limited) struct CapturedEventTests {
    let sandbox: CaptureSandbox
    init() throws { sandbox = try CaptureSandbox() }

    private func record(_ id: String) throws -> ActivityRecord? {
        try sandbox.activity.record(id: ActivityRecord.id(source: "capture", sourceReference: id))
    }

    @Test func eachKindOfEventBecomesARecordThatPointsAtItsRow() throws {
        try sandbox.capture("ax", at: 5_000, app: "Safari", bundle: "com.apple.Safari", title: "Heron facts",
                            address: "https://birds.example/heron", text: "Herons stand still")
        try sandbox.capture("ocr", kind: "ocr")
        try sandbox.capture("clip", kind: "clipboard", text: "copied words")
        try sandbox.importEvent("old-page", address: "birds.example/old", kind: "browser")
        let report = try sandbox.ingest()
        #expect(report.inserted == 4 && report.failed == 0 && report.failedInputs.isEmpty)

        let page = try #require(try record("ax"))
        #expect(page.sourceRevision != nil)
        #expect(page == (try ActivityRecord(
            source: "capture", sourceReference: "ax", kind: .screenText, detail: "Accessibility text", startMs: 5_000,
            appName: "Safari", appID: "com.apple.Safari", windowTitle: "Heron facts", address: "https://birds.example/heron",
            original: .row(database: sandbox.database.path, id: "ax"), text: "Herons stand still",
            sourceRevision: page.sourceRevision)))
        #expect(try record("ocr")?.detail == "Screen text")
        #expect(try record("clip")?.kind == .clipboard)
        #expect(try record("old-page")?.detail == "Browser, imported")
        #expect(try sandbox.activity.search("herons still").map(\.id) == [record("ax")?.id])
    }

    @Test func aDeltaIsIndexedByItsNewLinesOnly() throws {
        let frame = "walrus line\nheron line\npuffin line"
        #expect(try sandbox.capture("frame", at: 1_000, text: frame) == .insertedKeyframe(chars: frame.count))
        #expect(try sandbox.capture("delta", at: 2_000, text: frame + "\nauk line") == .insertedDelta(chars: 8))
        try sandbox.ingest()
        #expect(try record("delta")?.text == "auk line")
        #expect(try record("delta")?.detail == "Accessibility text, new lines only")
        #expect(try sandbox.activity.search("walrus").map(\.sourceReference) == ["frame"])
        #expect(try sandbox.activity.search("auk").map(\.sourceReference) == ["delta"])
    }

    @Test func whatTheAgentWithholdsStaysMarkedInTheStore() throws {
        let imported = try sandbox.runImporter([
            ["id": "talk", "kind": "native_audio", "audio": "spoken words", "created": "2026-01-01T10:00:00Z"],
            ["id": "page", "kind": "native_ocr", "app": "Old Browser", "bundle_id": "example.old", "text": "plain words",
             "created": "2026-01-01T10:00:00Z"]
        ])
        #expect(imported.events == 2)
        // Not audio, but withheld all the same.
        try sandbox.importEvent("derived", flags: ["contains-excluded-source", "local-only", "previously-processed-by=example"])
        try sandbox.capture("note")
        try sandbox.ingest()
        #expect(try record("talk")?.kind == .audio)
        #expect(try record("talk")?.detail == "Audio, imported")
        #expect(try record("talk")?.withholding == [.audio, .localOnly])
        #expect(try record("derived")?.kind == .screenText)
        #expect(try record("derived")?.withholding == [.containsExcludedSource, .localOnly])
        #expect(try record("page")?.withholding == [])
        #expect(try record("note")?.withholding == [])
    }

    @Test func rowsThatCannotBeUnderstoodAreCounted() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.insert("")
        try agent.insert("bad-flags", title: "Other")
        try agent.run("UPDATE events SET flags='delta' WHERE id='bad-flags'")
        try agent.insert("good", title: "Third")
        let report = try sandbox.ingest()
        #expect(report.failed == 2 && report.inserted == 1)
    }

    // MARK: Masking

    /// The agent masks an event when it stores it and again whenever it gives it
    /// to someone, so rows from before a mask rule are never seen unmasked.
    @Test func whatTheAgentMasksWhenAskedIsMaskedHere() throws {
        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        let apiKey = "INVENTED_API_KEY=" + "abcdef123456"
        let anthropic = "sk-ant-" + "inventedinvented"
        let stripe = "sk_live_" + "inventedkey12"
        let secrets = [apiKey, anthropic, "Authorization: Bearer inventedtoken99",
                       "ghp_inventedinvented12", stripe]
        for (index, secret) in secrets.enumerated() {
            try agent.insert("text-\(index)", title: "Draft \(index)", text: "before\n\(secret)\nafter")
            try agent.insert("title-\(index)", title: secret, text: "words \(index)")
        }
        try agent.insert("elsewhere", title: "Third")
        try agent.run("UPDATE events SET url='https://birds.example/?key=\(stripe)', app='\(anthropic)' WHERE id='elsewhere'")
        // Nor one whose id is a secret: it could not be found again if masked.
        try agent.insert("ghp_inventedinvented12", title: "Fourth")
        let report = try sandbox.ingest()
        #expect(report.inserted == 11 && report.failed == 1)
        for word in ["abcdef123456", "inventedinvented", "inventedtoken99", "inventedkey12"] {
            #expect(try sandbox.activity.search(word).isEmpty)
            #expect(!(try sandbox.activityFilesContain(word)))
        }
        #expect(try record("text-0")?.text == "before\n[masked:secret-value]\nafter")
        #expect(try record("title-1")?.windowTitle == "[masked:anthropic-key]")
        #expect(try record("elsewhere")?.address == "https://birds.example/?key=[masked:stripe-key]")
        #expect(try sandbox.ingest() == IngestReport())
    }

    // MARK: Ids

    /// An import may use any text as an id. It must be found again whatever it is.
    @Test func everyIdIsToldApart() throws {
        let ids = ["cafe\u{301}", "caf\u{E9}", "minute-log:100", "event:x", "a/b%2Fc d", "100"]
        for id in ids { try sandbox.importEvent(id) }
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 1]))
        #expect(try sandbox.ingest().inserted == ids.count + 1)
        #expect(try sandbox.ingest() == IngestReport())
        // Swift takes the first two for equal.
        #expect(try sandbox.activity.count(matching: ActivityFilter(kinds: [.screenText])) == ids.count)

        sandbox.quit()
        let agent = try OtherProcess(database: sandbox.database)
        try agent.run("DELETE FROM events WHERE id='cafe\u{301}'")
        #expect(try sandbox.ingest().removed == 1)
        #expect(try record("event:caf%C3%A9") != nil)
    }

    @Test func noIdIsKeptOfAnEventThatIsRefusedOrForgotten() throws {
        try sandbox.importEvent("sentinel-refused", app: "Obsidian", bundle: "md.obsidian")
        try sandbox.importEvent("sentinel-forgotten")
        try sandbox.ingest()
        #expect(try sandbox.events() == ["sentinel-forgotten"])
        let reading = try sandbox.cursors()
        #expect(reading.contains("version") && !reading.contains("sentinel") && !reading.contains("obsidian"))
        try sandbox.store().clearAll(allSources: true)
        #expect(try sandbox.ingest().removed == 1)
        let after = try sandbox.cursors()
        #expect(!after.contains("version") && !after.contains("sentinel"))
    }

    /// The inputs are named by hashes of bundle ids, and those are easy to guess.
    @Test func nothingIsKeptAboutAnAppThatWasForgotten() throws {
        func hash(_ app: String) throws -> Bool { try sandbox.cursors().contains(hexDigest(Data(app.utf8))) }
        try sandbox.allow("example.editor", "example.chat")
        try sandbox.capture("note")
        try sandbox.capture("chat", app: "Chat", bundle: "example.chat")
        try sandbox.importEvent("refused", app: "Obsidian", bundle: "md.obsidian")
        try sandbox.ingest()
        #expect(try hash("example.editor") && hash("example.chat") && hash("md.obsidian"))

        try sandbox.store().forgetApp("example.chat")
        try sandbox.store().forgetApp("md.obsidian", allSources: true)
        #expect(try sandbox.ingest().erasure == .complete)
        #expect(try hash("example.editor"))
        for app in ["example.chat", "md.obsidian"] {
            #expect(!(try hash(app)))
            #expect(!(try sandbox.activityFilesContain(hexDigest(Data(app.utf8)))))
        }
        #expect(try sandbox.ingest() == IngestReport())

        // A store that cannot be read has lost no app: the cursors stay.
        let before = try sandbox.cursors()
        try Data("{".utf8).write(to: sandbox.folder.appendingPathComponent("config.json"))
        try sandbox.ingest()
        #expect(try sandbox.cursors() == before)
    }

    // MARK: Reading again

    @Test func anIngestWithNothingNewWritesNothing() throws {
        for index in 0..<3 { try sandbox.importEvent("e\(index)", bundle: "example.app\(index)") }
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 1, .clipboardStopped: 1, .noFrontApp: 1, .ocrCancelled: 1]),
                        CaptureSandbox.line(110, [.insertedKeyframe: 1, .rateSkip: 1, .clipboardUnchanged: 1]))
        try sandbox.ingest()
        func rows() throws -> [String] {
            try sandbox.activity.reading { db in
                try db.query("SELECT input_id, position, state, revision FROM cursors ORDER BY input_id") {
                    "\($0.text(0) ?? "") \($0.integer(1) ?? 0) \($0.text(2) ?? "") \($0.integer(3) ?? 0)"
                }
            }
        }
        let before = try rows()
        for _ in 0..<20 {
            #expect(try sandbox.ingest() == IngestReport())
            #expect(try rows() == before)
        }
    }

    @Test func ingestingAgainChangesNothingAndNewEventsAreAdded() throws {
        try sandbox.store().importBatch {
            for index in 0..<2_300 { try sandbox.importEvent("old-\(index)", bundle: index % 2 == 0 ? "example.old" : "") }
        }
        #expect(try sandbox.ingest().inserted == 2_300)
        let before = try sandbox.activity.records()

        #expect(try sandbox.ingest() == IngestReport())
        try sandbox.activity.resetCursors(of: "capture")
        let fromTheStart = try sandbox.ingest()
        #expect(fromTheStart.unchanged == 2_300 && fromTheStart.inserted + fromTheStart.updated + fromTheStart.removed == 0)
        #expect(try sandbox.activity.records() == before)

        try sandbox.capture("new")
        var expected = IngestReport()
        expected.inserted = 1
        #expect(try sandbox.ingest() == expected)
    }

    @Test func aBatchStopsAtItsSizeLimit() throws {
        let text = String(repeating: "word ", count: 600_000)
        for index in 0..<4 { try sandbox.importEvent("big-\(index)", text: text) }
        sandbox.quit()
        let input = try #require(try sandbox.adapter.inputs().first)
        let first = try sandbox.adapter.read(input, after: nil)
        #expect(first.records.count == 2 && first.hasMore)
        let second = try sandbox.adapter.read(input, after: first.next)
        #expect(second.records.count == 2)
        #expect(try sandbox.ingest().inserted == 4)
    }

    // MARK: Forget in the capture agent

    @Test func whatIsForgottenInTheCaptureStoreIsRemoved() throws {
        try sandbox.capture("keep", title: "One", text: "puffin")
        try sandbox.capture("site", app: "Safari", bundle: "com.apple.Safari", title: "Two", address: "https://secret.example/a", text: "walrus")
        try sandbox.capture("later", at: 9_000, title: "Three", text: "heron")
        try sandbox.ingest()

        try sandbox.store().forgetDomain("secret.example")
        let report = try sandbox.ingest()
        #expect(report.removed == 1 && report.erasure == .complete)
        #expect(try sandbox.events() == ["keep", "later"])
        #expect(try sandbox.activity.search("walrus").isEmpty)

        try sandbox.store().clearAll(allSources: true)
        #expect(try sandbox.ingest().removed == 2)
        #expect(try sandbox.activity.count() == 0)
        #expect(try sandbox.ingest() == IngestReport())
    }

    /// Forget in the capture agent, then one ingest: the text is in no file of
    /// the activity store. It is long enough to fill pages.
    @Test func afterForgetAndAnIngestTheTextIsInNoFile() throws {
        try sandbox.capture("kept", title: "One", text: "heron")
        try sandbox.capture("gone", app: "Safari", bundle: "com.apple.Safari", title: "Two", address: "https://secret.example/a",
                            text: String(repeating: "quetzalfeather ", count: 2_000))
        try sandbox.ingest()
        #expect(try sandbox.activityFilesContain("etzalfeather"))

        try sandbox.store().forgetDomain("secret.example")
        let report = try sandbox.ingest()
        #expect(report.removed == 1 && report.erasure == .complete)
        #expect(!(try sandbox.activityFilesContain("etzalfeather")))
        #expect(try sandbox.events() == ["kept"])
        // Nor is any word of it left there, in the text index or the snapshot.
        #expect(!(try sandbox.captureFilesContain("etzalfeather")))
    }

    @Test func eventsThatReuseTheRowNumbersOfForgottenOnesAreNotMissed() throws {
        for index in 0..<5 { try sandbox.capture("a\(index)", at: Int64(index) * 1_000, title: "Window \(index)") }
        try sandbox.ingest()
        // Takes the newest three, so SQLite gives their row numbers out again.
        try sandbox.store().forgetRange(start: 2_000, end: 4_000)
        for index in 0..<4 { try sandbox.capture("b\(index)", at: 10_000 + Int64(index), title: "Other \(index)") }

        let report = try sandbox.ingest()
        #expect(report.inserted == 4 && report.removed == 3)
        #expect(try sandbox.events() == ["a0", "a1", "b0", "b1", "b2", "b3"])
    }

    /// The last event comes back under the same id, text and row number.
    @Test func clearingAndImportingAgainIsNoticed() throws {
        try sandbox.importEvent("first", text: "walrus")
        try sandbox.importEvent("last", text: "auk")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("new", text: "puffin")
        try sandbox.importEvent("last", text: "auk")

        let report = try sandbox.ingest()
        #expect(report.removed == 2 && report.inserted == 2)
        #expect(try sandbox.events() == ["new", "last"])
        #expect(try sandbox.activity.search("walrus").isEmpty)
    }

    @Test func anIdUsedAgainBringsItsNewText() throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("one", text: "heron")
        let report = try sandbox.ingest()
        #expect(report.removed == 1 && report.inserted == 1)
        #expect(try sandbox.activity.search("walrus").isEmpty)
        #expect(try sandbox.activity.search("heron").count == 1)
    }

    /// Forget counts for the event that was there, whatever happens to the one
    /// that took its id.
    @Test func forgottenTextGoesEvenIfItsReplacementIsRefused() throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.importEvent("two", text: "puffin")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("one", text: "heron")
        try sandbox.allow { $0.setDecision(bundleID: "example.old", name: "Old", .deny, source: .settings, now: 2) }

        let report = try sandbox.ingest()
        #expect(report.removed == 2 && report.inserted == 0 && report.erasure == .complete)
        #expect(try sandbox.activity.count() == 0)
        #expect(!(try sandbox.activityFilesContain("walrus")))
    }

    /// A rule that was tightened is no Forget: the event itself is unchanged.
    @Test func anUnchangedEventStaysWhenItsAppIsRefused() throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.ingest()
        try sandbox.allow { $0.setDecision(bundleID: "example.old", name: "Old", .deny, source: .settings, now: 2) }
        #expect(try sandbox.ingest().removed == 0)
        #expect(try sandbox.activity.search("walrus").count == 1)
    }

    @Test func replacedTextIsAlsoGoneFromTheFile() throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("one", text: "heron")
        #expect(try sandbox.ingest().erasure == .complete)
        #expect(try sandbox.activity.search("heron").count == 1)
        #expect(!(try sandbox.activityFilesContain("walrus")))
    }

    @Test func whatWasForgottenHereDoesNotComeBack() throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.ingest()
        try sandbox.activity.forget(.source("capture"))
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("one", text: "walrus")
        let report = try sandbox.ingest()
        #expect(report.forgotten == 1 && report.inserted == 0)
    }

    @Test func whatIsForgottenGoesBeforeAnythingIsRead() throws {
        try sandbox.capture("gone", text: "walrus")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.capture("next")
        sandbox.quit()
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, beforeRead: {
            #expect(try sandbox.activity.search("walrus").isEmpty)
            throw CocoaError(.fileReadUnknown)
        }))
        #expect(report.removed == 1 && !report.failedInputs.isEmpty && report.inserted == 0)
    }

    /// One ingest finds that an event is obsolete. Before it removes it, another
    /// does so and stores the event that now has the id.
    /// `late`: at the last moment, when the first one has only to remove it.
    @Test(arguments: [false, true], [false, true])
    func anOverlappingIngestDoesNotRemoveTheReplacement(inAnotherInstance: Bool, late: Bool) throws {
        try sandbox.importEvent("one", text: "walrus")
        try sandbox.ingest()
        try sandbox.store().clearAll(allSources: true)
        try sandbox.importEvent("one", text: "heron")
        sandbox.quit()
        let other = inAnotherInstance
            ? try ActivityStore(directory: sandbox.activity.file.deletingLastPathComponent()) : sandbox.activity
        var between: IngestReport?
        let overlap = { if between == nil { between = try other.ingest(from: sandbox.adapter) } }
        let report = try sandbox.activity.ingest(from: Interrupted(
            base: sandbox.adapter, afterPage: late ? {} : overlap, afterConfirm: late ? overlap : {}))
        #expect(between?.removed == 1 && between?.inserted == 1)
        #expect(report.removed == 0 && !report.deletionCheckFailed)
        #expect(try sandbox.activity.search("heron").count == 1)
        #expect(try sandbox.activity.search("walrus").isEmpty)
        #expect(try sandbox.ingest() == IngestReport())
    }

    /// An ingest can save what it had read just before it was forgotten, even
    /// after another one has looked. The next one removes it.
    @Test func whatIsSavedAfterAForgetGoesWithTheNextIngest() throws {
        try sandbox.importEvent("one", text: "walrus")
        sandbox.quit()
        var isDone = false
        try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, afterRead: {
            guard !isDone else { return }
            isDone = true
            try sandbox.store().clearAll(allSources: true)
            try sandbox.ingest()
        }))
        #expect(try sandbox.ingest().failedInputs.isEmpty)
        #expect(try sandbox.activity.search("walrus").isEmpty)
    }

    @Test func aFailureOnALaterPageRemovesNothing() throws {
        try sandbox.store().importBatch { for index in 0..<5_001 { try sandbox.importEvent("old-\(index)") } }
        #expect(try sandbox.ingest().inserted == 5_001)
        try sandbox.store().clearAll(allSources: true)
        sandbox.quit()
        var pages = 0
        let report = try sandbox.activity.ingest(from: Interrupted(base: sandbox.adapter, afterPage: {
            pages += 1
            if pages == 2 { throw CocoaError(.fileReadUnknown) }
        }))
        #expect(pages == 2 && report.deletionCheckFailed && report.removed == 0)
        #expect(try sandbox.activity.count() == 5_001)
        #expect(try sandbox.ingest().removed == 5_001)
    }

    // MARK: When the capture store cannot be read

    @Test func noCaptureAgentMeansNothingToRead() throws {
        let elsewhere = CaptureSourceAdapter(directory: sandbox.root.appendingPathComponent("absent"))
        #expect(try sandbox.activity.ingest(from: elsewhere) == IngestReport())
        #expect(!FileManager.default.fileExists(atPath: sandbox.root.appendingPathComponent("absent").path))
    }

    @Test func unreadableIsNeverTakenForDeleted() throws {
        try sandbox.capture("note")
        try sandbox.ingest()

        let settings = sandbox.folder.appendingPathComponent("config.json")
        try Data("{".utf8).write(to: settings)
        try sandbox.log(CaptureSandbox.line(100, [.stopped: 3]))
        let withoutSettings = try sandbox.ingest()
        #expect(withoutSettings.failedInputs.count == 1 && withoutSettings.removed == 0 && withoutSettings.inserted == 1)

        try sandbox.allow("example.editor")
        try FileManager.default.removeItem(at: sandbox.database)
        let withoutDatabase = try sandbox.ingest()
        #expect(withoutDatabase.deletionCheckFailed && withoutDatabase.removed == 0)
        #expect(try sandbox.events() == ["note"])
    }
}
