import Foundation
import RunirReaderLink
@testable import RunirReader
@testable import RunirSources
import RunirTestRun
import Testing
import TestSupport

/// When the reader may look at the folders that sessions were in, which starts Git. All of them are invented.
@Suite(.limited, .serialized) struct BackgroundChecksTests {
    private typealias Running = ReaderProgramTests.Running
    private let folder: TestRunFolder
    private let monitor: ReaderMonitor
    /// Where the projects are, outside the folder of the test run.
    private let projects: URL
    init() throws {
        folder = try ReaderProgramTests().makeFolder()
        monitor = ReaderMonitor(directory: folder.activity)
        let made = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("runir-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // As Git spells it.
        projects = URL(fileURLWithPath: physicalPath(made.path), isDirectory: true)
    }

    private func makeProject(_ name: String) throws -> URL {
        let project = projects.appendingPathComponent(name)
        for arguments in [["init", "-q", project.path], ["-C", project.path, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                                                        "commit", "-q", "--allow-empty", "-m", "seed"]] {
            try #require(ReaderProgramTests().output(of: URL(fileURLWithPath: "/usr/bin/git"), arguments).status == 0)
        }
        return project
    }

    /// One invented prompt in a Claude Code session of its own.
    private func addSession(_ text: String, at project: URL, in sessions: URL? = nil) throws {
        let line = try JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": text, "sessionId": text, "timestamp": "2026-03-01T10:00:00.000Z", "cwd": project.path,
            "gitBranch": "main", "entrypoint": "cli", "isSidechain": false, "userType": "external", "version": "9.9.9",
            "parentUuid": "parent", "message": ["role": "user", "content": text]
        ] as [String: Any]) + Data("\n".utf8)
        let file = (sessions ?? folder.claudeSessions).appendingPathComponent("-work/\(text).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try line.write(to: file, options: .atomic)
    }

    private func waitUntilCurrent() async throws -> ReaderStatus {
        var last: ReaderStatus?
        try await ReaderProgramTests.until {
            last = try? await monitor.sample(ping: false).status
            return last?.phase == .current
        }
        return try #require(last)
    }

    /// The project folder each prompt was found to belong to, or nothing yet.
    private func found(_ store: ActivityStore) throws -> [String: String?] {
        let roots = Dictionary(uniqueKeysWithValues: try store.projects().map { ($0.id, $0.rootFolder) })
        return Dictionary(uniqueKeysWithValues: try store.records().map { ($0.text, $0.project.flatMap { roots[$0.projectID] ?? nil }) })
    }

    @Test func aWindowsReaderFindsTheProjectsBeforeItIsCurrent() async throws {
        let project = try makeProject("alpha")
        try addSession("first", at: project)
        let reader = try Running("--window", folder)
        _ = try await waitUntilCurrent()
        #expect(try found(ActivityStore(directory: folder.activity)) == ["first": project.path])
        #expect(reader.isRunning)
    }

    /// macOS itself ends the program at its first look at a project folder, be it only whether it is there, and at its
    /// first start of Git.
    private var sandbox: String {
        """
        (version 1) (allow default)
        (deny file-read* file-write* (subpath "\(projects.path)") (with send-signal SIGKILL))
        (deny process-exec* (literal "/usr/bin/git") (with send-signal SIGKILL))
        """
    }

    private func wait(for reader: Running, ping: Bool = false, until isWanted: (ReaderStatus) -> Bool) async throws {
        try await ReaderProgramTests.until {
            if !reader.isRunning { Issue.record("Ended by \(reader.ending). 9 means that it looked"); throw CancellationError() }
            return (try? await monitor.sample(ping: ping).status).map(isWanted) ?? false
        }
    }

    @Test func aLoginReaderThatIsNotAllowedToStartsNoGitAndLooksAtNoProject() async throws {
        let project = try makeProject("alpha")
        try addSession("first", at: project)
        let reader = try Running("--login", folder, sandbox: sandbox)
        try await wait(for: reader) { $0.phase == .current }
        #expect(try await monitor.sample(ping: false).status?.flags == .checksNotAllowed)
        #expect(try found(ActivityStore(directory: folder.activity)) == ["first": nil])
        #expect(reader.isRunning)
    }

    /// Nothing else changes when the owner allows it, and the next pass that comes anyway is a quarter of an hour away.
    @Test func aRunningLoginReaderFindsTheProjectsOnceItIsAllowedTo() async throws {
        let project = try makeProject("alpha")
        try addSession("first", at: project)
        let reader = try Running("--login", folder)
        _ = try await waitUntilCurrent()
        let store = try ActivityStore(directory: folder.activity)
        #expect(try found(store) == ["first": nil])

        try Data().write(to: folder.activity.appendingPathComponent("background-checks-allowed"))
        try await ReaderProgramTests.until { try found(store) == ["first": project.path] }
        #expect(try await waitUntilCurrent().flags == [])
        #expect(reader.isRunning)
    }

    /// A minute takes four seconds here. The pass that stores the second prompt comes a second after the first at the
    /// latest, and the one after that a minute later, which is longer than this waits.
    @Test func projectsAreLookedForAtMostOnceAMinuteAndWithoutWaitingForAnotherPass() async throws {
        let first = try makeProject("alpha"), second = try makeProject("beta")
        try addSession("first", at: first)
        let started = ContinuousClock.now
        let reader = try Running("--window", folder, options: ["--minute", "4000"])
        _ = try await waitUntilCurrent()
        let store = try ActivityStore(directory: folder.activity)
        #expect(try found(store) == ["first": first.path])

        try addSession("second", at: second)
        try await ReaderProgramTests.until { try found(store) == ["first": first.path, "second": second.path] }
        #expect(started.duration(to: .now) >= .seconds(4))
        #expect(reader.isRunning)
    }

    /// A link could lead to a place that macOS asks the owner about. The test run refuses one at its start, so this one
    /// comes later. Fifteen minutes take three seconds here.
    @Test func aLoginReaderDoesNotFollowALinkAtASessionFolderAndSaysSo() async throws {
        let project = try makeProject("alpha"), elsewhere = projects.appendingPathComponent("elsewhere")
        try addSession("first", at: project)
        try addSession("second", at: project, in: elsewhere)
        let reader = try Running("--login", folder, options: ["--minute", "200"], sandbox: sandbox)
        try await wait(for: reader) { $0.phase == .current }

        try FileManager.default.moveItem(at: folder.claudeSessions, to: folder.sessions.appendingPathComponent("before"))
        try FileManager.default.createSymbolicLink(at: folder.claudeSessions, withDestinationURL: elsewhere)
        try await wait(for: reader) { $0.flags.contains(.sourceStalled) }
        #expect(try found(ActivityStore(directory: folder.activity)) == ["first": nil])
        #expect(reader.isRunning)
    }

    /// Only the look before a pass is left here: without file events no file's date is looked at in between.
    @Test func aLoginReaderDoesNotLookBehindALinkAboveTheSessionFolders() async throws {
        let project = try makeProject("alpha"), elsewhere = projects.appendingPathComponent("elsewhere")
        try addSession("first", at: project)
        for name in ["claude", "codex", "pi", "grok"] {
            try FileManager.default.createDirectory(at: elsewhere.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let reader = try Running("--login", folder, options: ["--minute", "200", "--deaf"], sandbox: sandbox)
        try await wait(for: reader) { $0.phase == .current }

        try FileManager.default.moveItem(at: folder.sessions, to: folder.root.appendingPathComponent("before"))
        try FileManager.default.createSymbolicLink(at: folder.sessions, withDestinationURL: elsewhere)
        try await wait(for: reader) { $0.flags.contains(.sourceStalled) }
        #expect(reader.isRunning)
    }

    /// A window's pings make the reader look at the dates of the files it knows, and their paths now lead through the
    /// link. A minute takes ten seconds here, so the look comes long before the next pass. It finds the folder changed,
    /// and the pass after it says so.
    @Test func aLoginReaderDoesNotLookAtDatesBehindALinkWhileAWindowPings() async throws {
        let project = try makeProject("alpha"), elsewhere = projects.appendingPathComponent("elsewhere")
        try addSession("first", at: project)
        try addSession("first", at: project, in: elsewhere)
        let reader = try Running("--login", folder, options: ["--minute", "10000"], sandbox: sandbox)
        try await wait(for: reader, ping: true) { $0.phase == .current }

        try FileManager.default.moveItem(at: folder.claudeSessions, to: folder.sessions.appendingPathComponent("before"))
        try FileManager.default.createSymbolicLink(at: folder.claudeSessions, withDestinationURL: elsewhere)
        try await wait(for: reader, ping: true) { $0.flags.contains(.sourceStalled) }
        #expect(reader.isRunning)
    }

    /// The folder is checked before a pass, but files are opened all through it. The link leads to the very same file, so
    /// only the way there can be the reason to refuse it.
    @Test func aFolderThatBecomesALinkDuringAPassIsNotOpenedAnyMore() throws {
        let home = projects.appendingPathComponent("home"), sessions = home.appendingPathComponent(".claude/projects")
        try addSession("first", at: projects, in: sessions)
        let places = ReaderSessions(ClaudeCodeAdapter(root: sessions), CodexSessionAdapter(root: home.appendingPathComponent(".codex/sessions")),
                                    PiSessionAdapter(sessionsFolder: home.appendingPathComponent(".pi/agent/sessions")),
                                    GrokBuildAdapter(root: home.appendingPathComponent(".grok/sessions")), home: home).places
        let place = places[0]
        let file = try #require(place.inputs().first)
        #expect(try place.read(file, after: nil).records.map(\.text) == ["first"])
        #expect(file.isStillInPlace)

        let elsewhere = projects.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: sessions, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: sessions, withDestinationURL: elsewhere)
        #expect(throws: CocoaError.self) { try place.read(file, after: nil) }
        #expect(!file.isStillInPlace)

        // Grok Build's lines are read with a file beside them that no listing names.
        let session = "00000000-0000-0000-0000-000000000001", folder = home.appendingPathComponent(".grok/sessions/work/\(session)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let summary = folder.appendingPathComponent("summary.json"), aside = projects.appendingPathComponent("summary.json")
        try Data(#"{"info":{"id":"\#(session)","cwd":"/work"}}"#.utf8).write(to: summary)
        try Data((#"{"timestamp":1772359200,"method":"session/update","params":{"sessionId":"\#(session)","update":{"sessionUpdate":"user_message_chunk","#
            + #""content":{"type":"text","text":"pears"}},"_meta":{"eventId":"\#(session)-1","agentTimestampMs":1772359200000}}}"# + "\n").utf8)
            .write(to: folder.appendingPathComponent("updates.jsonl"))
        let lines = try #require(places[3].inputs().first)
        #expect(try places[3].read(lines, after: nil).records.map(\.text) == ["pears"])
        try FileManager.default.moveItem(at: summary, to: aside)
        try FileManager.default.createSymbolicLink(at: summary, withDestinationURL: aside)
        #expect(throws: CocoaError.self) { try places[3].read(lines, after: nil) }
    }

    enum Elsewhere: CaseIterable { case pointedToByTheEnvironment, behindALinkFurtherUp }

    /// The owner's folders as a login reader takes them, in an invented home.
    @Test(arguments: Elsewhere.allCases)
    func sessionsThatAreNotInTheirUsualPlaceAreRefused(_ place: Elsewhere) throws {
        let home = projects.appendingPathComponent("home"), elsewhere = projects.appendingPathComponent("elsewhere")
        let files = FileManager.default
        func sessions(_ environment: [String: String]) -> [SessionPlace] {
            // None is left to its own default, which is in the home of whoever runs this.
            let pi = environment.isEmpty ? PiSessionAdapter(sessionsFolder: home.appendingPathComponent(".pi/agent/sessions")) : PiSessionAdapter(environment: environment)
            return ReaderSessions(ClaudeCodeAdapter(root: home.appendingPathComponent(".claude/projects")),
                                  CodexSessionAdapter(root: home.appendingPathComponent(".codex/sessions")), pi,
                                  GrokBuildAdapter(root: home.appendingPathComponent(".grok/sessions")), home: home).places
        }
        for folder in [".claude/projects", ".codex/sessions"] {
            try files.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try files.createDirectory(at: elsewhere.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        // Pi is not installed, which is no reason to refuse.
        for place in sessions([:]) { #expect(try place.inputs().isEmpty) }

        switch place {
        case .pointedToByTheEnvironment: break
        case .behindALinkFurtherUp:
            try files.createDirectory(at: home.appendingPathComponent(".pi"), withIntermediateDirectories: true)
            try files.createSymbolicLink(at: home.appendingPathComponent(".pi/agent"), withDestinationURL: elsewhere)
        }
        let found = sessions(place == .pointedToByTheEnvironment ? ["PI_CODING_AGENT_DIR": elsewhere.path] : [:])
        for place in found.prefix(2) { #expect(try place.inputs().isEmpty) }
        #expect(throws: SourceRefusal.self) { try found[2].inputs() }
    }
}
