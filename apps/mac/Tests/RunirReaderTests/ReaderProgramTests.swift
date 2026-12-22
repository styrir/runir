import Darwin
import Foundation
import RunirReaderLink
@testable import RunirSources
import RunirTestRun
import Testing
import TestSupport

/// The two reader programs as processes of their own. `runir-reader` reads the owner's store, so no test starts
/// it in any other way than `smoke`.
@Suite(.limited, .serialized) struct ReaderProgramTests {
    private final class Here {}
    static func product(_ name: String) -> URL {
        Bundle(for: Here.self).bundleURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// What a program prints until it ends by itself.
    func output(of program: URL, _ arguments: [String]) throws -> (text: String, status: Int32) {
        let process = childProcess(), output = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (text, process.terminationStatus)
    }
    private func smoke(_ program: String) throws -> (text: String, status: Int32) {
        try output(of: Self.product(program), ["--build-smoke"])
    }

    @Test(arguments: ["runir-reader", "runir-reader-testrun"])
    func aBuildCheckGetsTheSQLiteRecordAndNothingElse(_ program: String) throws {
        let record = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CSQLite/BUILD.txt").standardizedFileURL
        let answer = try smoke(program)
        #expect(answer.status == 0)
        #expect(try answer.text == String(contentsOf: record, encoding: .utf8))
    }

    // MARK: A running reader, also for ReaderLoopTests

    /// `runir-reader-testrun` on an invented folder. It is killed, if need be, when the test lets go of it.
    final class Running {
        private let process = childProcess()
        var id: pid_t { process.processIdentifier }
        var isRunning: Bool { process.isRunning }
        /// The exit status, or the signal that ended it.
        var ending: Int32 { process.terminationStatus }

        /// `sandbox` is a profile for `sandbox-exec`, which becomes the program.
        init(_ origin: String, _ folder: TestRunFolder, options: [String] = [], program: URL? = nil, sandbox: String? = nil) throws {
            let program = program ?? ReaderProgramTests.product("runir-reader-testrun")
            process.executableURL = sandbox == nil ? program : URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = (sandbox.map { ["-p", $0, program.path] } ?? []) + [origin] + options + ["--test-run", folder.root.path]
            try process.run()
        }
        deinit { if process.isRunning { kill(id, SIGKILL) } }

        func end() async throws -> Int32 {
            try await ReaderProgramTests.until { !process.isRunning }
            try #require(process.terminationReason == .exit)
            return process.terminationStatus
        }
    }

    static func until(_ isDone: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while try await !isDone() {
            try #require(ContinuousClock.now < deadline, "It did not happen within a minute")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Asks until a look at the reader is as wanted. There may be no lock file to look at yet.
    private func look(_ monitor: ReaderMonitor, until isWanted: (ReaderObservation) -> Bool) async throws -> ReaderObservation {
        var last: ReaderObservation?
        try await Self.until {
            last = try? await monitor.sample()
            return last.map(isWanted) ?? false
        }
        return try #require(last)
    }

    func makeFolder() throws -> TestRunFolder {
        let root = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("runir-\(UUID().uuidString)"))
        let folder = try TestRunFolder.create(path: root.path)
        try folder.finish([:])
        return folder
    }

    private func size(_ name: String, in folder: TestRunFolder) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: folder.activity.appendingPathComponent(name).path))?[.size] as? Int
    }

    @Test func aLoginReaderAnswersWhileItWaitsAndThenTakesOver() async throws {
        let folder = try makeFolder(), monitor = ReaderMonitor(directory: folder.activity)
        let first = try Running("--window", folder)
        let working = try await look(monitor) { $0.answered != nil && $0.status?.phase == .current }
        #expect(working.status?.origin == .window)
        #expect(working.status?.flags == [])
        #expect(size("activity.sqlite", in: folder) ?? 0 > 0)

        let second = try Running("--login", folder)
        let waiting = try await look(monitor) { $0.loginAnswered != nil }
        #expect(waiting.status?.origin == .window)
        let sum = try output(of: URL(fileURLWithPath: "/usr/bin/shasum"), ["-a", "256", Self.product("runir-reader-testrun").path])
        #expect(try #require(waiting.login).programMark == UInt32(sum.text.prefix(8), radix: 16))

        func storesOpen(in id: pid_t) throws -> Bool {
            try output(of: URL(fileURLWithPath: "/usr/sbin/lsof"), ["-n", "-P", "-a", "-p", "\(id)", "-Fn"]).text.contains("activity.sqlite")
        }
        #expect(try storesOpen(in: first.id))
        #expect(try !storesOpen(in: second.id))

        kill(first.id, SIGKILL)
        _ = try await look(monitor) { $0.status?.origin == .login && $0.answered != nil && $0.status?.phase == .current }
        #expect(second.isRunning)
    }

    /// Where the reader is when it is told to stop. A wait for a lock does not end by itself.
    enum Place: CaseIterable { case idle, waitingForTheRole, waitingForTheWriter }

    @Test(arguments: Place.allCases)
    func aTerminationSignalEndsItWithinTwoSeconds(_ place: Place) async throws {
        let folder = try makeFolder(), monitor = ReaderMonitor(directory: folder.activity)
        var store: ActivityStore? = try ActivityStore(directory: folder.activity)
        var role: ReaderRole?, writer: Int32 = -1
        defer { withExtendedLifetime((store, role)) {}; if writer >= 0 { close(writer) } }
        switch place {
        case .idle:
            try store?.save(Project(id: "p", name: "Invented"))
            #expect(size("activity.sqlite-wal", in: folder) ?? 0 > 0)
        case .waitingForTheRole: role = try ReaderLink(directory: folder.activity).waitForRole(startedBy: .test)
        case .waitingForTheWriter:
            store = nil
            // The lock files as a killed creation leaves them: the reader has to create the store, behind the writer.
            for name in ["activity.sqlite", "activity.sqlite-wal", "activity.sqlite-shm"] {
                try FileManager.default.removeItem(at: folder.activity.appendingPathComponent(name))
            }
            writer = open(folder.activity.appendingPathComponent("activity.writer").path, O_RDONLY | O_CLOEXEC)
            try #require(flock(writer, LOCK_EX | LOCK_NB) == 0)
        }
        let reader = try Running("--login", folder)
        let last = try await look(monitor) {
            place == .waitingForTheRole ? $0.loginAnswered != nil : $0.status?.origin == .login && (place != .idle || $0.status?.phase == .current)
        }
        #expect(place != .waitingForTheWriter || last.answered == nil)

        let asked = ContinuousClock.now
        kill(reader.id, SIGTERM)
        #expect(try await reader.end() == 0)
        #expect(asked.duration(to: .now) < .seconds(2))
        if place == .idle { #expect(size("activity.sqlite-wal", in: folder) == 0) }
    }

    @Test func itEndsWithTheWindowThatStartedIt() async throws {
        let folder = try makeFolder(), monitor = ReaderMonitor(directory: folder.activity)
        // A shell plays the window. It goes with this test's input, so a crash here leaves nothing behind.
        let window = childProcess(), input = Pipe(), output = Pipe()
        window.executableURL = URL(fileURLWithPath: "/bin/sh")
        window.arguments = ["-c", "\"$0\" --window --test-run \"$1\" & echo $!; read _",
                            Self.product("runir-reader-testrun").path, folder.root.path]
        window.standardInput = input
        window.standardOutput = output
        try window.run()
        defer { if window.isRunning { kill(window.processIdentifier, SIGKILL) } }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let reader = try #require(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        var isGone = false
        defer { if !isGone { kill(reader, SIGKILL) } }
        _ = try await look(monitor) { $0.answered != nil }

        let asked = ContinuousClock.now
        kill(window.processIdentifier, SIGKILL)
        try await Self.until { kill(reader, 0) != 0 }
        isGone = true
        #expect(asked.duration(to: .now) < .seconds(2))
    }

    enum Obstacle: CaseIterable { case newerStore, olderWindow, olderWindowAndNoLockFiles, anotherProgramsFile }

    /// A reader that ended would be started again every half minute, for as long as the obstacle is there.
    @Test(arguments: Obstacle.allCases)
    func itStaysAndSaysWhyWhenItCannotUseTheStore(_ obstacle: Obstacle) async throws {
        let folder = try makeFolder(), monitor = ReaderMonitor(directory: folder.activity), files = FileManager.default
        func path(_ name: String) -> String { folder.activity.appendingPathComponent(name).path }
        let steps = StoreSchema.migrations
        var other: ActivityStore?
        // Nobody has allowed this reader to look at projects. It always says that too.
        var expected: (phase: ReaderPhase, flags: ReaderFlags)
        switch obstacle {
        case .newerStore:
            _ = try ActivityStore(directory: folder.activity, migrations: steps + ["CREATE TABLE later(x INTEGER) STRICT"])
            expected = (.standingBy, .newerStore)
        case .olderWindow, .olderWindowAndNoLockFiles:
            other = try ActivityStore(directory: folder.activity, migrations: [steps[0]])
            expected = (.standingBy, .olderWindow)
        case .anotherProgramsFile:
            for name in ["activity.reader", "activity.writer", "activity.window", "activity.sqlite"] {
                try #require(files.createFile(atPath: path(name), contents: nil, attributes: [.posixPermissions: 0o600]))
            }
            expected = (.starting, .cannotWrite)
        }
        expected.flags.insert(.checksNotAllowed)
        let hasLocks = obstacle != .olderWindowAndNoLockFiles
        if !hasLocks {
            for name in ["activity.reader", "activity.writer", "activity.window"] { try files.removeItem(atPath: path(name)) }
        }
        let reader = try Running("--login", folder)
        if hasLocks {
            let first = try await look(monitor) { $0.answered != nil && $0.loginAnswered != nil }
            #expect(first.status?.phase == expected.phase)
            #expect(first.status?.flags == expected.flags)
            let later = try await look(monitor) { $0.answered.map { $0 > first.answered! } ?? false }
            #expect(later.status?.flags == expected.flags)
        } else {
            // There is no file to speak through. Let it find the older window; then it has to be there still.
            try await Task.sleep(for: .seconds(1))
            #expect(!files.fileExists(atPath: path("activity.reader")))
        }
        #expect(reader.isRunning)

        // The obstacle goes, and the same reader goes on. A newer store does not become old again.
        switch obstacle {
        case .newerStore: return
        case .olderWindow, .olderWindowAndNoLockFiles:
            withExtendedLifetime(other) {}
            other = nil
        case .anotherProgramsFile: try files.removeItem(atPath: path("activity.sqlite"))
        }
        _ = try await look(monitor) { $0.status?.phase == .current && $0.status?.flags == .checksNotAllowed && $0.answered != nil }
        #expect(reader.isRunning)
        #expect(try ActivityStore(directory: folder.activity).schemaVersion == steps.count)
    }

    /// Alone on a file that the others do not look at, it would be a second reader. macOS would start a login reader
    /// again every half minute for as long as it lasts, so that one looks again by itself. A window sees its own end.
    @Test func withoutTheRoleFileTheOthersUseALoginReaderWaitsAndAWindowsReaderEnds() async throws {
        let folder = try makeFolder(), monitor = ReaderMonitor(directory: folder.activity), files = FileManager.default
        _ = try ActivityStore(directory: folder.activity)
        let path = folder.activity.appendingPathComponent("activity.reader").path
        var role: ReaderRole? = try ReaderLink(directory: folder.activity).waitForRole(startedBy: .test)
        var waiting: Running? = try Running("--login", folder, options: ["--minute", "1000"])
        _ = try await look(monitor) { $0.loginAnswered != nil }
        try files.removeItem(atPath: path)
        try #require(files.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]))
        withExtendedLifetime(role) {}
        role = nil
        _ = try await look(monitor) { $0.status?.origin == .login && $0.status?.phase == .current && $0.loginAnswered != nil }
        withExtendedLifetime(waiting) {}
        waiting = nil

        try files.removeItem(atPath: path)
        #expect(try await Running("--window", folder).end() == 1)
    }
}
