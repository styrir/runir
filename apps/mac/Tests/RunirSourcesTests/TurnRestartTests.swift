import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// What the next window makes of a Forget that the last one did not bring to its end. Each window here is a
/// process of its own, as after a quit or a crash.
@Suite(.limited, .serialized) struct TurnRestartTests {
    let sandbox: Sandbox
    let store: ActivityStore
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        try store.ingest([record("before", at: 500), record("one", at: 1000), record("two", at: 2000), record("after", at: 4000)])
    }

    /// The Forget ends after the moment it was confirmed, so a late finish that is not bounded takes too much.
    private static let confirmed: Int64 = 3000
    private static let forget = OwnerChange.Kind.forget(.init(.activity(.timeMs(1000..<9000))))
    private var markPath: String { sandbox.path("store/owner-change") }

    /// Every column of every record.
    private func records() throws -> [String: [String?]] {
        try store.reading { db in
            let columns = Int32(try db.integer("SELECT count(*) FROM pragma_table_info('records')"))
            let rows = try db.query("SELECT * FROM records") { row in (0..<columns).map { row.text($0) } }
            return Dictionary(uniqueKeysWithValues: rows.map { ($0[3]!, $0) })
        }
    }

    // MARK: A window in a process of its own

    /// Runs one window and returns what it wrote down, a line for each thing that happened.
    @discardableResult private func window(_ job: String, killed: Bool = false) async throws -> [String] {
        setenv("RUNIR_RESTART_FOLDER", sandbox.storeFolder.path, 1)
        setenv("RUNIR_RESTART_JOB", job, 1)
        defer { unsetenv("RUNIR_RESTART_FOLDER"); unsetenv("RUNIR_RESTART_JOB") }
        let path = sandbox.path("said")
        try Data().write(to: URL(fileURLWithPath: path))
        await #expect(processExitsWith: killed ? .signal(SIGKILL) : .success) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_RESTART_FOLDER"]!)
            let words = ProcessInfo.processInfo.environment["RUNIR_RESTART_JOB"]!.split(separator: " ").map(String.init)
            try await TurnRestartTests.live(folder, words)
        }
        return try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// A thread goes on for some milliseconds after it has sent this, and work that returned then would be done.
    private static func die() -> Never { kill(getpid(), SIGKILL); while true { pause() } }

    private static func live(_ folder: URL, _ words: [String]) async throws {
        let mark = folder.appendingPathComponent("owner-change").path
        let said = try FileHandle(forWritingTo: folder.deletingLastPathComponent().appendingPathComponent("said"))
        @Sendable func say(_ text: String) { try! said.write(contentsOf: Data((text + "\n").utf8)) }
        /// As the Finder does when the owner locks a file: it cannot be removed.
        @Sendable func lockMark() { precondition(chflags(mark, UInt32(UF_IMMUTABLE)) == 0) }

        /// Stands for the finishing code, which takes only what begins before the confirmation.
        @Sendable func finish(_ store: ActivityStore) throws {
            guard case .forget(let forget) = forget, case .activity(.timeMs(let range)) = forget.scope else { fatalError() }
            try store.forget(.timeMs(range.lowerBound..<min(range.upperBound, confirmed)))
        }

        let window = try StoreWindow(directory: folder)
        switch words[0] {
        case "cancelled":
            let gate = try StoreLock(.writer, in: folder.path)
            try gate.acquire()
            do {
                try await StoreLock.$onContention.withValue({
                    lockMark()
                    withUnsafeCurrentTask { $0?.cancel() }
                }) {
                    try await window.turn(forget, confirmedMs: confirmed) { _ in say("the work ran") }
                }
            } catch { say("\(error)") }
        case "interrupted":
            let gate = try StoreLock(.writer, in: folder.path)
            try gate.acquire()
            try await StoreLock.$onContention.withValue({ die() }) {
                try await window.turn(forget, confirmedMs: confirmed) { _ in say("the work ran") }
            }
        case "unsaved":
            let gate = try StoreLock(.writer, in: folder.path)
            try gate.acquire()
            await StoreWindow.$onStep.withValue({ if $0 == .void || $0 == .remove { throw POSIXError(.EIO) } }) {
                do {
                    try await StoreLock.$onContention.withValue({ withUnsafeCurrentTask { $0?.cancel() } }) {
                        try await window.turn(forget, confirmedMs: confirmed) { _ in say("the work ran") }
                    }
                } catch { say("\(error)") }
                say("\(window.leftover.map { "\($0)" } ?? "nothing")")
                // This task is cancelled now. Another one is not.
                let next = Task { try await window.turn(.turn, confirmedMs: 1) { _ in say("another turn ran") } }
                do { try await next.value } catch { say("\(error)") }
            }
            if words.count > 1 { say("settled \(try window.settle()), \(window.leftover == nil)") }
        case "started":
            try await window.turn(forget, confirmedMs: confirmed) {
                try $0.forget(.timeMs(1000..<1001))
                die()
            }
        case "unstarted":
            do {
                try await StoreWindow.$onStep.withValue({ if "\($0)" == words[1] { throw POSIXError(.EIO) } }) {
                    try await window.turn(forget, confirmedMs: confirmed) { _ in say("the work ran") }
                }
            } catch { say("\(error)") }
            say("settled \(try window.settle())")
        case "finish":
            let unfinished = try window.settle()
            say("settled \(unfinished)")
            switch unfinished {
            case .pending(let change):
                // Not without the owner's answer.
                await #expect(throws: StoreWindowError.markChanged) { try await window.turn(finishing: change) { _ in say("the work ran") } }
                try window.resume(change)
                try await window.turn(finishing: change) { try finish($0) }
            case .forget(let change):
                try await window.turn(finishing: change) {
                    try finish($0)
                    if words.count > 1 { die() }
                }
            default: break
            }
        case "abandon":
            try window.discard(window.askToDiscard())
            say("settled \(try window.settle())")
        case "refused":
            do {
                try await StoreWindow.$onStep.withValue({ step in
                    if step == .flushFolderAgain { lockMark() }
                    if step == .flushFolder || step == .flushFolderAgain { throw POSIXError(.EIO) }
                }) {
                    try await window.turn(forget, confirmedMs: confirmed) { _ in say("the work ran") }
                }
            } catch { say("\(error)") }
        default:
            do { say("settled \(try window.settle())") } catch { say("\(error)") }
        }
    }

    // MARK: Withdrawn, and the mark would not go

    @Test(arguments: ["cancelled", "refused"]) func aWithdrawnForgetIsNotCarriedOutLater(how: String) async throws {
        let before = try records()
        defer { chflags(markPath, 0) }
        // It says that something was left behind.
        #expect(try await window(how) == [StoreWindowError.markNotRemoved.description])
        // The file is still locked for the next window, and free for the one after that.
        #expect(try await window("settle") == [StoreWindowError.markNotRemoved.description])
        chflags(markPath, 0)
        #expect(try await window("settle") == ["settled nothing"])
        #expect(access(markPath, F_OK) != 0)
        #expect(try records() == before)
    }

    // MARK: Cut off while the owner could still cancel

    /// However often a window comes and goes, it asks, the reader stays out and nothing is removed.
    private func expectPending(_ before: [String: [String?]], _ said: [String]) throws {
        #expect(said.count == 1 && said[0].hasPrefix("settled pending("), "\(said)")
        #expect(try ActivityStore(forReader: sandbox.storeFolder).mustStandAside)
        #expect(try records() == before)
    }

    @Test(arguments: ["finish", "abandon"]) func anInterruptedWaitIsForTheOwnerToAnswer(answer: String) async throws {
        var kept = try records()
        try await window("interrupted", killed: true)
        let asked = try await window("settle")
        try expectPending(kept, asked)
        // One that had not been read yet and one that came since.
        try store.ingest([record("unread", at: 2500), record("new", at: 5000)])
        kept = try records()
        if answer == "finish" {
            for name in ["one", "two", "unread"] { kept[name] = nil }
            #expect(try await window("finish") == asked)
        } else {
            #expect(try await window("abandon") == ["settled nothing"])
        }
        #expect(access(markPath, F_OK) != 0)
        #expect(try records() == kept)
    }

    /// Neither the withdrawal nor the removal can be written, and the window goes.
    @Test func aWithdrawalThatCannotBeSavedIsNotClaimedAndRemovesNothing() async throws {
        let before = try records(), refused = StoreWindowError.notWithdrawn.description
        #expect(try await window("unsaved") == [refused, "notWithdrawn", refused])
        try expectPending(before, await window("settle"))
        try await window("abandon")
        // The same window tries again, and then it is withdrawn.
        #expect(try await window("unsaved settle") == [refused, "notWithdrawn", refused, "settled nothing, true"])
        #expect(try await window("settle") == ["settled nothing"])
        #expect(try records() == before)
    }

    @Test(arguments: ["start", "flushStart"]) func aStartThatCannotBeSavedIsNone(failing: String) async throws {
        let before = try records(), said = try await window("unstarted \(failing)")
        #expect(said.first == StoreWindowError.notStarted.description)
        try expectPending(before, Array(said.dropFirst()))
        try expectPending(before, await window("settle"))
    }

    // MARK: Started

    @Test func startedWorkIsFinishedWithoutAskingAndTakesNoMoreEachTime() async throws {
        try await window("started", killed: true)
        #expect(try records().keys.sorted() == ["after", "before", "two"])
        try store.ingest([record("unread", at: 2500), record("new", at: 5000)])
        let first = try await window("finish dies", killed: true)
        #expect(first.count == 1 && first[0].hasPrefix("settled forget("), "\(first)")
        try store.ingest([record("newer", at: 6000), record("older", at: 600)])
        let kept = try records()
        #expect(kept.keys.sorted() == ["after", "before", "new", "newer", "older"])
        #expect(try await window("finish") == first)
        #expect(try records() == kept)
        #expect(try await window("settle") == ["settled nothing"])
    }
}
