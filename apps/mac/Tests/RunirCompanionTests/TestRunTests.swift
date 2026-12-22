import Foundation
import MinniCore
import RunirSources
import RunirTestRun
import CSQLite
import Testing
import TestSupport
@testable import RunirCompanion

// The test-run mode: one explicit launch mode in which everything the app reads and writes is below one
// folder. Everything here is invented. Stand-ins for the owner's two real places are made inside a
// sandbox; one test also compares what is really at the real places, by name and time only, never by content.

private struct TestRunSandbox {
    let root: URL
    /// Stand-ins for the real activity store and the real capture agent's folder.
    let activity: URL
    let agent: URL
    var places: [RealLocations.Place] {
        [.init(name: "the real activity store", url: activity), .init(name: "the real capture agent’s folder", url: agent)]
    }

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("test-run-\(UUID().uuidString)", isDirectory: true)
        removedAfterTest(base)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let resolved = try #require(realpath(base.path, nil))
        defer { free(resolved) }
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        activity = root.appendingPathComponent("home/Library/Application Support/Runir/Activity", isDirectory: true)
        agent = root.appendingPathComponent("home/Library/Application Support/Minni", isDirectory: true)
        for folder in [activity, agent] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Something in each, as the real ones have, with the marker a test run has, so only the place itself can refuse it.
        try Data("stand-in".utf8).write(to: activity.appendingPathComponent("activity.sqlite"))
        try Data("stand-in".utf8).write(to: agent.appendingPathComponent("minni.sqlite"))
        try Data("{}".utf8).write(to: agent.appendingPathComponent(TestRunFolder.markerName))
    }

    func folder(_ name: String = "run") -> String { root.appendingPathComponent(name).path }

    func link(_ name: String, to target: URL) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return url.path
    }

    /// A small, finished test run.
    func made(_ name: String = "run", events: Int = 1_200, records: Int = 180, days: Int = 20) throws -> TestRunFolder {
        let folder = try TestRunFolder.create(path: self.folder(name), realLocations: places)
        var plan = TestRunFiller.Plan()
        plan.events = events; plan.sessionRecords = records; plan.days = days
        try TestRunFiller.fill(folder, plan: plan)
        return folder
    }
}

/// Names and modification times below `root`, nothing else: no file is opened.
private func listing(_ root: URL) -> [String: Date] {
    var result: [String: Date] = [:]
    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: []) else { return result }
    for case let url as URL in walker {
        result[String(url.path.dropFirst(root.path.count))] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    if let own = try? root.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate { result[""] = own }
    return result
}

private func refusal(_ path: String, _ places: [RealLocations.Place]) -> TestRunFolder.Refusal? {
    do { _ = try TestRunFolder.open(path: path, realLocations: places); return nil }
    catch let error as TestRunFolder.Refusal { return error }
    catch { return nil }
}

private func countEvents(_ capture: URL, where condition: String = "1") throws -> Int {
    var db: OpaquePointer?
    guard sqlite3_open_v2(capture.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    sqlite3_prepare_v2(db, "SELECT count(*) FROM events WHERE \(condition)", -1, &statement, nil)
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
}

private func distinct(_ capture: URL, _ expression: String, where condition: String = "1") throws -> [String] {
    var db: OpaquePointer?
    guard sqlite3_open_v2(capture.appendingPathComponent("minni.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CaptureSettingsError.notStarted }
    defer { sqlite3_close(db) }
    var statement: OpaquePointer?
    sqlite3_prepare_v2(db, "SELECT DISTINCT \(expression) FROM events WHERE \(condition)", -1, &statement, nil)
    defer { sqlite3_finalize(statement) }
    var values: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW { sqlite3_column_text(statement, 0).map { values.append(String(cString: $0)) } }
    return values
}

// MARK: How it is asked for

@Suite(.limited) struct TestRunLaunchTests {
    @Test func testRunRefusesLinkedWriterGateFilesAndMark() throws {
        let sandbox = try TestRunSandbox()
        let folder = try TestRunFolder.create(path: sandbox.folder(), realLocations: sandbox.places)
        try folder.finish([:])
        for name in ["activity.reader", "activity.writer", "activity.window", "owner-change"] {
            let file = folder.activity.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.marker)
            #expect(refusal(folder.root.path, sandbox.places) == .linked(name))
            try FileManager.default.removeItem(at: file)
            try FileManager.default.linkItem(at: sandbox.agent.appendingPathComponent("minni.sqlite"), to: file)
            #expect(refusal(folder.root.path, sandbox.places) == .linked(name))
            try FileManager.default.removeItem(at: file)
        }
    }

    @MainActor @Test func withoutTheArgumentTheAppIsOrdinary() throws {
        let sandbox = try TestRunSandbox()
        #expect(TestRunLaunch.parse(["RunirCompanion"], realLocations: sandbox.places) == .normal)
        #expect(TestRunLaunch.parse(["RunirCompanion", "-NSDocumentRevisionsDebugMode", "YES"], realLocations: sandbox.places) == .normal)
        #expect(Launch.windowTitle(.normal) == "Rúnir")
    }

    @Test func oneFolderOnTheCommandLineStartsATestRun() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        let launch = TestRunLaunch.parse(["RunirCompanion", "--test-run", sandbox.folder()], realLocations: sandbox.places)
        #expect(launch == .testRun(made))
        // Arguments the system adds, which start with a dash, do not matter.
        #expect(TestRunLaunch.parse(["RunirCompanion", "-psn_0_1", "--test-run", sandbox.folder(), "-AppleLanguages", "(en)"], realLocations: sandbox.places) != .normal)
    }

    @Test func aWrongArgumentIsRefusedNotIgnored() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        let path = made.root.path
        for arguments in [["App", "--test-run"], ["App", "--test-run", "--other"], ["App", "--test-run", path, "--test-run", path],
                          ["App", "--test-run=\(path)"], ["App", "--test-runs", path], ["App", "--test-run", path, path + "2"],
                          ["App", "--test-run", ""]] {
            guard case .refused = TestRunLaunch.parse(arguments, realLocations: sandbox.places) else {
                Issue.record("\(arguments) was not refused"); continue
            }
        }
    }

    @Test func aFolderThatIsNotATestRunIsRefused() throws {
        let sandbox = try TestRunSandbox()
        let plain = sandbox.root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(refusal(plain.path, sandbox.places) == .notATestRun(plain.path))
        #expect(refusal(sandbox.folder("nowhere"), sandbox.places) == .missing(sandbox.folder("nowhere")))
    }

    /// The mode is asked for on the command line and nowhere else: the environment is not read.
    @Test func noEnvironmentVariableTurnsItOn() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        let names = ["RUNIR_TEST_RUN", "TEST_RUN", "RUNIR_TEST_RUN_FOLDER", "MINNI_DATA_DIR", "RUNIR_COMPANION_TEST_RUN"]
        for name in names { setenv(name, made.root.path, 1) }
        defer { for name in names { unsetenv(name) } }
        #expect(TestRunLaunch.parse(["RunirCompanion"], realLocations: sandbox.places) == .normal)

        // And the code that decides it does not look at the environment at all.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for folder in ["Sources/RunirTestRun", "Sources/runir-test-data"] {
            let walker = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in walker where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                for needle in ["environment", "getenv", "ProcessInfo"] {
                    // The words appear in comments that say the environment is not read.
                    let code = text.split(separator: "\n").filter { !$0.drop(while: { $0 == " " }).hasPrefix("//") }.joined(separator: "\n")
                    #expect(!code.contains(needle), "\(file.lastPathComponent) uses \(needle)")
                }
            }
        }
    }
}

// MARK: What it refuses

@Suite(.limited) struct TestRunRefusalTests {
    @Test func theRealPlacesThemselvesAreRefused() throws {
        let sandbox = try TestRunSandbox()
        #expect(refusal(sandbox.activity.path, sandbox.places) == .isReal("the real activity store"))
        #expect(refusal(sandbox.agent.path, sandbox.places) == .isReal("the real capture agent’s folder"))
        // Another spelling of the same folder: a trailing slash, a dot, a way round with "..", other letter case.
        #expect(refusal(sandbox.activity.path + "/", sandbox.places) == .isReal("the real activity store"))
        #expect(refusal(sandbox.activity.path + "/./", sandbox.places) == .isReal("the real activity store"))
        #expect(refusal(sandbox.root.path + "/home/../home/Library/Application Support/Minni", sandbox.places) == .isReal("the real capture agent’s folder"))
        #expect(refusal(sandbox.agent.path.uppercased(), sandbox.places) == .isReal("the real capture agent’s folder"))
    }

    @Test func aFolderInsideARealPlaceIsRefused() throws {
        let sandbox = try TestRunSandbox()
        #expect(refusal(sandbox.activity.appendingPathComponent("inner").path, sandbox.places) == .insideReal("the real activity store"))
        #expect(refusal(sandbox.agent.appendingPathComponent("a/b/c").path, sandbox.places) == .insideReal("the real capture agent’s folder"))
    }

    @Test func aFolderHoldingARealPlaceIsRefused() throws {
        let sandbox = try TestRunSandbox()
        let support = sandbox.agent.deletingLastPathComponent()
        #expect(refusal(support.path, sandbox.places) == .containsReal("the real activity store"))
        #expect(refusal(support.deletingLastPathComponent().path, sandbox.places) == .containsReal("the real activity store"))
        #expect(refusal(sandbox.root.path, sandbox.places) == .containsReal("the real activity store"))
        #expect(refusal(sandbox.activity.deletingLastPathComponent().path, sandbox.places) == .containsReal("the real activity store"))
    }

    @Test func aLinkToARealPlaceIsRefusedWhicheverWayItPoints() throws {
        let sandbox = try TestRunSandbox()
        #expect(refusal(try sandbox.link("to-activity", to: sandbox.activity), sandbox.places) == .isReal("the real activity store"))
        #expect(refusal(try sandbox.link("to-agent", to: sandbox.agent), sandbox.places) == .isReal("the real capture agent’s folder"))
        #expect(refusal(try sandbox.link("to-parent", to: sandbox.agent.deletingLastPathComponent()), sandbox.places) == .containsReal("the real activity store"))
        let inner = sandbox.agent.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        #expect(refusal(try sandbox.link("to-inner", to: inner), sandbox.places) == .insideReal("the real capture agent’s folder"))
        // A link on the way: the folder is reached through a link to the home folder.
        let home = try sandbox.link("via", to: sandbox.root.appendingPathComponent("home"))
        #expect(refusal(home + "/Library/Application Support/Runir/Activity", sandbox.places) == .isReal("the real activity store"))
        #expect(refusal(home + "/Library/Application Support/Minni/new", sandbox.places) == .insideReal("the real capture agent’s folder"))
        // A link to a link.
        #expect(refusal(try sandbox.link("again", to: URL(fileURLWithPath: home)), sandbox.places) == .containsReal("the real activity store"))
    }

    @Test func aTestRunWhoseOwnFolderIsALinkOrHasAHardLinkedStoreIsRefused() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        // A subfolder that was swapped for a link to a real place.
        try FileManager.default.removeItem(at: made.capture)
        try FileManager.default.createSymbolicLink(at: made.capture, withDestinationURL: sandbox.agent)
        #expect(refusal(made.root.path, sandbox.places) == .linked("Capture"))

        let other = try sandbox.made("other")
        try FileManager.default.removeItem(at: other.activity)
        try FileManager.default.createSymbolicLink(at: other.activity, withDestinationURL: sandbox.activity)
        #expect(refusal(other.root.path, sandbox.places) == .linked("Activity"))

        // A store file that is another name for a real one.
        let third = try sandbox.made("third")
        let realStore = sandbox.activity.appendingPathComponent("activity.sqlite")
        try FileManager.default.linkItem(at: realStore, to: third.activity.appendingPathComponent("activity.sqlite"))
        #expect(refusal(third.root.path, sandbox.places) == .linked("activity.sqlite"))

        let fourth = try sandbox.made("fourth")
        try FileManager.default.removeItem(at: fourth.capture.appendingPathComponent("minni.sqlite"))
        try FileManager.default.createSymbolicLink(at: fourth.capture.appendingPathComponent("minni.sqlite"), withDestinationURL: sandbox.agent.appendingPathComponent("minni.sqlite"))
        #expect(refusal(fourth.root.path, sandbox.places) == .linked("minni.sqlite"))
    }

    @Test func aLaunchNamingARealPlaceOpensNothing() throws {
        let sandbox = try TestRunSandbox()
        let before = listing(sandbox.root)
        let launch = TestRunLaunch.parse(["App", "--test-run", sandbox.activity.path], realLocations: sandbox.places)
        guard case .refused(let reason) = launch else { Issue.record("not refused: \(launch)"); return }
        #expect(reason.contains("real activity store"))
        #expect(listing(sandbox.root) == before)
    }

    /// The real places on this Mac are refused too: the paths are the ones the account record gives, which the
    /// environment cannot move. Only the paths are looked at; nothing in them is opened.
    @Test func theRealDefaultsAreRefused() throws {
        let home = URL(fileURLWithPath: String(cString: try #require(getpwuid(getuid())).pointee.pw_dir))
        let activity = home.appendingPathComponent("Library/Application Support/Runir/Activity").path
        let agent = home.appendingPathComponent("Library/Application Support/Minni").path
        #expect(RealLocations.all.map(\.url.path).contains(activity))
        #expect(RealLocations.all.map(\.url.path).contains(agent))
        for (path, expected) in [(activity, "isReal"), (agent, "isReal"), (activity + "/inside", "insideReal"), (agent + "/inside", "insideReal"),
                                 (home.appendingPathComponent("Library/Application Support").path, "containsReal"), (home.path, "containsReal")] {
            let result = refusal(path, RealLocations.all)
            let text = result.map { "\($0)" } ?? "none"
            #expect(text.hasPrefix(expected), "\(path): \(text)")
        }
    }
}

// MARK: What it fills

@Suite(.limited) struct TestRunFillTests {
    @Test func theFolderHoldsInventedDataOfTheSizeAsked() async throws {
        let sandbox = try TestRunSandbox()
        let folder = try TestRunFolder.create(path: sandbox.folder(), realLocations: sandbox.places)
        let summary = try await offMain { try TestRunFiller.fill(folder) }
        #expect(summary.events == 60_000)
        #expect(summary.sessionRecords == 3_600)
        #expect(try countEvents(folder.capture) == 60_000)
        // Several apps and sites, some of them with the same name but another identity.
        #expect(try distinct(folder.capture, "bundle_id").count >= 8)
        #expect(try distinct(folder.capture, "substr(url, 9, instr(substr(url, 9), '/') - 1)", where: "url IS NOT NULL").count >= 5)
        // No event is from the future, and the newest is recent.
        let newestText = try #require(try distinct(folder.capture, "max(ts_ms)").first)
        let newest = try #require(Int64(newestText))
        #expect(newest <= Clock.milliseconds() && newest > Clock.milliseconds() - 3 * 3_600_000)
        // Some days have nothing at all, in runs.
        let days = try distinct(folder.capture, "ts_ms / 86400000").compactMap(Int.init).sorted()
        let missing = (days.first!...days.last!).filter { !days.contains($0) }
        #expect(missing.count >= 10)
        #expect(zip(missing, missing.dropFirst()).contains { $1 == $0 + 1 })
        #expect(days.count >= 40)
        // Session records are lines of files under the sessions folder, nothing outside.
        let files = try #require(FileManager.default.enumerator(at: folder.claudeSessions, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }
        #expect(files.count >= 30)
        #expect(try files.reduce(0) { $0 + (try String(contentsOf: $1, encoding: .utf8)).split(separator: "\n").count } == 3_600)
        // Made as a test run, and accepted as one.
        #expect(try TestRunFolder.open(path: folder.root.path, realLocations: sandbox.places) == folder)
    }

    @Test func aFolderIsMadeOnlyOnceAndOnlyWhenItIsNew() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        #expect(throws: TestRunFolder.Refusal.alreadyUsed(made.root.path)) { try TestRunFolder.create(path: made.root.path, realLocations: sandbox.places) }
        let busy = sandbox.root.appendingPathComponent("busy")
        try FileManager.default.createDirectory(at: busy, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: busy.appendingPathComponent("file"))
        #expect(throws: TestRunFolder.Refusal.notEmpty(busy.path)) { try TestRunFolder.create(path: busy.path, realLocations: sandbox.places) }
        #expect(throws: TestRunFolder.Refusal.isReal("the real activity store")) { try TestRunFolder.create(path: sandbox.activity.path, realLocations: sandbox.places) }
        // A refused fill writes nothing.
        #expect(listing(sandbox.activity).count == 2)
    }

    @Test func theSameSeedMakesTheSameFolder() throws {
        let sandbox = try TestRunSandbox()
        var plan = TestRunFiller.Plan()
        plan.events = 400; plan.sessionRecords = 90; plan.days = 15
        plan.now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try TestRunFolder.create(path: sandbox.folder("a"), realLocations: sandbox.places)
        let second = try TestRunFolder.create(path: sandbox.folder("b"), realLocations: sandbox.places)
        try TestRunFiller.fill(first, plan: plan); try TestRunFiller.fill(second, plan: plan)
        #expect(try distinct(first.capture, "id || ts_ms || text") == distinct(second.capture, "id || ts_ms || text"))
    }
}

// MARK: What it does

@Suite(.limited, .serialized) struct TestRunBehaviourTests {
    /// What the app's own preferences remember about this folder. Every test run on this Mac shares them, so
    /// entries about other folders come and go.
    private func remembered(about made: TestRunFolder) -> [String] {
        UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("unsavedSettingsChanges:") && $0.contains(made.root.path) }.sorted()
    }

    @Test func withoutTheArgumentThereAreNoCaptureSettingsAndTheLatchIsOn() async throws {
        let sandbox = try TestRunSandbox()
        #expect(CaptureLatch.isOn)
        let opened = LockedCounter()
        let capture = await Launch.captureModel(.normal)
        let ingest = try await Launch.coordinator(.normal, capture: capture, reads: Launch.reads(.normal)) { directory in
            opened.increment()
            #expect(directory == ActivityStore.defaultDirectory)   // the app's own place, as before
            return try ActivityStore(directory: sandbox.root.appendingPathComponent("ordinary"))
        }
        #expect(opened.value == 1)
        #expect(await ingest.captureEnabled == false)
    }

    @Test func aRefusedLaunchOpensNoStore() async throws {
        let opened = LockedCounter()
        let capture = await Launch.captureModel(.refused("no"))
        await #expect(throws: (any Error).self) {
            _ = try await Launch.coordinator(.refused("no"), capture: capture, reads: Launch.reads(.refused("no"))) { _ in opened.increment(); throw CaptureSettingsError.notStarted }
        }
        #expect(opened.value == 0)
    }

    @MainActor @Test func theWindowAndTheTopBarSayItIsATestRun() throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made()
        #expect(Launch.windowTitle(.testRun(made)).contains("Test run"))
        #expect(Launch.windowTitle(.testRun(made)).contains(made.root.lastPathComponent))
        #expect(TestRunFolder.badge == "Test run")
        // The badge is in the top bar, shown from the environment value the app sets only in a test run.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bar = try String(contentsOf: root.appendingPathComponent("Sources/RunirCompanion/TopBar.swift"), encoding: .utf8)
        #expect(bar.contains("TestRunBadge(folder: testRun)"))
    }

    /// The whole thing, end to end, on invented data: ingest, a change to the capture settings, a Forget with its
    /// exact count, and nothing outside the folder touched.
    @MainActor @Test func captureIngestSettingsAndForgetWorkAndNothingOutsideTheFolderIsTouched() async throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made(events: 1_500, records: 240, days: 20)

        // Stand-ins for the real places, and the real places, listed before: names and times only.
        let outside = [sandbox.activity, sandbox.agent, sandbox.root.appendingPathComponent("home/Library")]
        let realPlaces = RealLocations.all.map(\.url)
        let beforeOutside = outside.map(listing)
        let beforeReal = realPlaces.map(listing)
        let siblings = listing(sandbox.root).filter { !$0.key.hasPrefix("/run") }
        let preferences = remembered(about: made)

        let model = Launch.captureModel(.testRun(made))
        // There is no reader here, so a turn reads what there is.
        _ = try await offMain { _ = try ActivityStore(directory: made.activity) }
        let turns = try await Launch.window(.testRun(made), capture: model)
        let ingest = try await Launch.coordinator(.testRun(made), capture: model, turns: turns, reads: Launch.reads(.testRun(made)))
        #expect(ingest.captureEnabled)
        #expect(ingest.store.file.path.hasPrefix(made.activity.path + "/"))
        try await turns.change { [settings = model.settings] store in
            await IngestCoordinator(store: store, adapters: [ClaudeCodeAdapter(root: made.claudeSessions), CodexSessionAdapter(root: made.codexSessions),
                                                             PiSessionAdapter(sessionsFolder: made.piSessions),
                                                             GrokBuildAdapter(root: made.grokSessions)], capture: settings).run()
        }
        await ingest.catchUp()

        // Capture ingest worked: the invented capture events and the invented sessions are in the activity store.
        let capturedStored = try ingest.store.count(matching: ActivityFilter(sources: ["capture"]))
        let sessionsStored = try ingest.store.count(matching: ActivityFilter(sources: ["claude-code"]))
        #expect(capturedStored > 500)
        // Exactly the invented sessions, so no file from the real session folders was read.
        #expect(sessionsStored == 240)
        // The other sources are the invented ones too, from folders below the test run.
        #expect(try ingest.store.count(matching: ActivityFilter(sources: ["codex"])) > 0)
        #expect(try ingest.store.count(matching: ActivityFilter(sources: ["pi"])) > 0)
        #expect(try ingest.store.count(matching: ActivityFilter(sources: ["grok-build"])) > 0)

        // A change in the Capture screen reaches the folder's own settings file.
        model.choose(.deny, bundleID: "dev.example.calendar", name: "Calendar")
        await model.settleSaved()
        let saved = try #require(try DataDirectory.readConfig(at: made.capture))
        #expect(saved.appDecision(bundleID: "dev.example.calendar")?.decision == .deny)

        // Forget works, and says exactly how many it removed.
        let sketchpad = try countEvents(made.capture, where: "bundle_id = 'dev.example.sketchpad'")
        #expect(sketchpad > 20)
        let result = try await ingest.forget(ForgetRequest(target: .app("dev.example.sketchpad"), start: .min, end: .max))
        #expect(result.removed == sketchpad)
        #expect(try countEvents(made.capture, where: "bundle_id = 'dev.example.sketchpad'") == 0)
        #expect(try countEvents(made.capture, where: "bundle_id = 'dev.example.alpha'") > 0)
        #expect(try ingest.store.count(matching: ActivityFilter(sources: ["capture"])) < capturedStored)

        // Nothing outside the folder changed: the stand-ins are as they were, and so is everything beside the folder.
        #expect(outside.map(listing) == beforeOutside)
        #expect(listing(sandbox.root).filter { !$0.key.hasPrefix("/run") } == siblings)
        #expect(remembered(about: made) == preferences)
        // The real places on this Mac, by name and time only. Other programs write there (the owner's capture agent
        // and companion keep their files up to date), so their times cannot be held still; what is held is that
        // nothing this run writes was added to them and nothing in them was removed. The stand-ins above, which
        // nobody else writes, are held to exact names and times.
        let namesWritten: Set<String> = ["capture-cleanup-due", "unsaved-settings-changes.json", TestRunFolder.markerName, "config.json.tmp"]
        for (index, place) in realPlaces.enumerated() {
            let after = listing(place)
            let added = Set(after.keys).subtracting(beforeReal[index].keys)
            let removed = Set(beforeReal[index].keys).subtracting(after.keys)
            #expect(!added.contains { namesWritten.contains(($0 as NSString).lastPathComponent) }, "\(place.path) got \(added)")
            #expect(removed.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }.isEmpty, "\(place.path) lost \(removed)")
        }
        // Everything this run wrote is in the folder.
        #expect(FileManager.default.fileExists(atPath: made.activity.appendingPathComponent("activity.sqlite").path))
    }

    /// An unsaved change is kept in the test run's own folder, not in the app's preferences.
    @MainActor @Test func unsavedChangesStayInTheFolder() async throws {
        let sandbox = try TestRunSandbox()
        let made = try sandbox.made(events: 300, records: 90, days: 10)
        let before = remembered(about: made)
        let model = Launch.captureModel(.testRun(made))
        // Another program holds the settings, so the save is refused and the change stays unsaved.
        let descriptor = Darwin.open(made.capture.path, O_RDONLY | O_DIRECTORY)
        precondition(flock(descriptor, LOCK_EX) == 0)
        model.choose(.deny, bundleID: "dev.example.calendar", name: "Calendar")
        let file = made.preferences.appendingPathComponent("unsaved-settings-changes.json")
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: file.path), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!model.unsavedTightenings.isEmpty)
        #expect(remembered(about: made) == before)
        // A relaunch reads it back from the same file.
        let again = FileUnsavedStore(folder: made.preferences).load(directory: made.capture)
        #expect(!again.isEmpty)
        _ = flock(descriptor, LOCK_UN); Darwin.close(descriptor)
        await model.settleSaved()
        #expect(try #require(try DataDirectory.readConfig(at: made.capture)).appDecision(bundleID: "dev.example.calendar")?.decision == .deny)
    }
}
