import Darwin
import Foundation
import RunirReaderLink
@testable import RunirSources
import RunirTestRun
import Testing
import TestSupport

/// What the reader does by itself, seen from outside: the status word, and what another opening of the store finds.
/// A look here never pings, unless a test is about that. A ping means a window, and starts a pass.
@Suite(.limited, .serialized) struct ReaderLoopTests {
    private typealias Running = ReaderProgramTests.Running
    private let folder: TestRunFolder
    private let monitor: ReaderMonitor
    init() throws {
        folder = try ReaderProgramTests().makeFolder()
        monitor = ReaderMonitor(directory: folder.activity)
    }

    private func wait(for phase: ReaderPhase) async throws -> ReaderStatus {
        var last: ReaderStatus?
        try await ReaderProgramTests.until {
            last = try? await monitor.sample(ping: false).status
            return last?.phase == phase
        }
        return try #require(last)
    }

    private func session(_ name: String) -> URL { folder.claudeSessions.appendingPathComponent("-work-alpha/\(name).jsonl") }

    /// An invented prompt, as Claude Code writes one.
    private func line(_ text: String, session: String = "s1") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "user", "uuid": text, "sessionId": session, "timestamp": "2026-03-01T10:00:00.000Z", "cwd": "/work/alpha",
            "gitBranch": "main", "entrypoint": "cli", "isSidechain": false, "userType": "external", "version": "9.9.9",
            "parentUuid": "parent", "message": ["role": "user", "content": text]
        ] as [String: Any]) + Data("\n".utf8)
    }

    /// Stays open, as a session tool keeps the file it writes to.
    private func file(_ name: String, _ lines: Data...) throws -> FileHandle {
        let path = session(name)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(FileManager.default.createFile(atPath: path.path, contents: lines.reduce(Data(), +)))
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        return handle
    }

    private func texts(_ store: ActivityStore) throws -> Set<String> { Set(try store.records().map(\.text)) }

    /// By the real schedule: what a lost event costs is fifteen minutes, longer than this waits.
    @Test func aLineAddedWithNoWindowIsStoredAndAnOriginalKeepsWinningOverACopy() async throws {
        let first = try file("s1", line("first"))
        // Does not keep the reader from being current. The coverage says which days it can hold.
        _ = try file("shut", line("shut", session: "shut"))
        try #require(chmod(session("shut").path, 0) == 0)
        let reader = try Running("--login", folder)
        #expect(try await wait(for: .current).flags == .checksNotAllowed)
        let store = try ActivityStore(directory: folder.activity)
        #expect(try texts(store) == ["first"])

        try first.write(contentsOf: line("second"))
        try await ReaderProgramTests.until { try texts(store) == ["first", "second"] }

        // A resumed session repeats what it goes on from. Its name sorts before the original's.
        let copy = try file("0-resumed", line("first"), line("third"))
        try await ReaderProgramTests.until { try texts(store) == ["first", "second", "third"] }
        withExtendedLifetime(copy) {}
        for record in try store.records() {
            guard case .file(let path, _)? = record.original else { Issue.record("It has no file"); continue }
            #expect(path.hasSuffix(record.text == "third" ? "/0-resumed.jsonl" : "/s1.jsonl"))
        }
        #expect(reader.isRunning)
    }
    /// Nobody hears of such a file: its folder says nothing until it is closed, and it is not one of those that are
    /// listened to. A minute takes six seconds here, so the next pass that comes anyway is ninety away.
    @Test func anOldFileThatIsTakenUpAgainAndKeptOpenIsReadWhileAWindowPings() async throws {
        let old = try file("s1", line("first"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 86_400)], ofItemAtPath: session("s1").path)
        let reader = try Running("--login", folder, options: ["--minute", "6000"])
        _ = try await wait(for: .current)
        let store = try ActivityStore(directory: folder.activity)
        func ping() async throws {
            _ = try await monitor.sample()
            try await Task.sleep(for: .milliseconds(200))
        }
        // The first ping brings a pass of its own, a second and a half after the last one at the latest.
        for _ in 0..<15 { try await ping() }

        try old.write(contentsOf: line("second"))
        try await ReaderProgramTests.until {
            try await ping()
            return try texts(store) == ["first", "second"]
        }
        #expect(reader.isRunning)
    }

    /// Fifteen minutes take three seconds here, and nobody pings.
    @Test func aLineWhoseEventWasLostIsStoredByTheNextPass() async throws {
        let first = try file("s1", line("first"))
        let reader = try Running("--login", folder, options: ["--minute", "200", "--deaf"])
        _ = try await wait(for: .current)
        let store = try ActivityStore(directory: folder.activity)
        try first.write(contentsOf: line("second"))
        try await ReaderProgramTests.until { try texts(store) == ["first", "second"] }
        #expect(reader.isRunning)
    }
    /// A minute takes two seconds here, so this is a minute of doing nothing, well before the next pass.
    @Test func inAnIdleMinuteItWritesNothingAndDoesNotBeatWithoutAPing() async throws {
        _ = try file("s1", line("first"))
        let reader = try Running("--login", folder, options: ["--minute", "2000"])
        func files() throws -> [[FileAttributeKey: NSObject]] {
            try ["activity.sqlite", "activity.sqlite-wal"].map {
                try FileManager.default.attributesOfItem(atPath: folder.activity.appendingPathComponent($0).path)
                    .filter { [.size, .modificationDate].contains($0.key) }.compactMapValues { $0 as? NSObject }
            }
        }
        // The event of the file made above can still come, and a Mac that is busy can miss the minute before the next
        // pass. Anything that goes on by itself would spoil every one of these.
        var wasIdle = false
        for _ in 0..<5 where !wasIdle {
            _ = try await wait(for: .current)
            let before = try files(), beat = try await monitor.sample(ping: false).status?.beat
            try await Task.sleep(for: .seconds(2))
            let after = try files(), last = try await monitor.sample(ping: false).status?.beat
            wasIdle = before == after && beat == last
        }
        #expect(wasIdle)
        // It did listen.
        try await ReaderProgramTests.until { try await monitor.sample().answered != nil }
        #expect(reader.isRunning)
    }

    /// No file event and no ping, so only the mark can be the reason for what it does.
    @Test func itStandsAsideForAMarkAndStartsAfreshWhenItGoes() async throws {
        let first = try file("s1", line("first"))
        let reader = try Running("--login", folder, options: ["--deaf"])
        _ = try await wait(for: .current)
        let store = try ActivityStore(directory: folder.activity), window = try StoreWindow(directory: folder.activity)
        try await window.turn(.turn, confirmedMs: 0) { _ in
            _ = try await wait(for: .standingAside)
            try first.write(contentsOf: line("second"))
        }
        try await ReaderProgramTests.until { try texts(store) == ["first", "second"] }
        _ = try await wait(for: .current)
        #expect(reader.isRunning)
    }
    /// An old copy would go on reading after an update. With an error, macOS starts the new one.
    @Test func itEndsWithAnErrorBeforeAPassWhenItsProgramWasReplaced() async throws {
        let program = folder.root.appendingPathComponent("reader"), files = FileManager.default
        func install() throws {
            let draft = program.appendingPathExtension("new")
            try files.copyItem(at: ReaderProgramTests.product("runir-reader-testrun"), to: draft)
            try #require(rename(draft.path, program.path) == 0)
        }
        try install()
        let reader = try Running("--login", folder, options: ["--minute", "200"], program: program)
        _ = try await wait(for: .current)
        try install()
        #expect(try await reader.end() == 1)
    }
}
