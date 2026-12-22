import Foundation
import Testing
import TestSupport
@testable import RunirTestRun

/// What `scripts/check-interface-holds.sh` makes of the file the watchdog wrote.
@Suite(.limited)
struct HoldScriptTests {
    private func hold(_ ms: Double, _ during: String, _ kind: Hold.Kind = .turn, ended: Bool = true) -> Hold {
        Hold(kind: kind, during: during, heldMs: ms, processorMs: ms, byInstructionsMs: ms, blockedMs: 0, clockMs: ms, ended: ended, stack: ["here"])
    }

    /// What it says fails, one line each.
    private func judge(_ holds: [Hold]) throws -> [String] { try say("--judge", holds.map(\.line)) }

    private func say(_ option: String, _ lines: [String], _ more: String...) throws -> [String] {
        let file = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("holds-\(UUID().uuidString)"))
        try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: file)
        let child = childProcess(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/check-interface-holds.sh")
        child.arguments = [option, file.path] + more
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        while child.isRunning { usleep(5_000) }
        #expect(child.terminationStatus == (said.allSatisfy { $0.hasPrefix("covered") || $0.hasPrefix("merged") } ? 0 : 1))
        return said
    }

    /// A step that did not do what it was for fails, and is not counted with those that did.
    @Test func aStepThatMissedIsNotCovered() throws {
        let done = "step\tTimeline: press Week\t20.0\tquiet\theight 900\tby instructions 10.0"
        #expect(try say("--coverage", [done, done, "done"]) == ["covered\t2"])
        let dropped = try say("--coverage", [done, "missed\tTimeline: press Your minutes\tit did nothing",
                                             "uncovered\tTimeline: press Your minutes\t20.0\tquiet\theight 900\tby instructions 10.0", "done"])
        #expect(dropped == ["not covered\tTimeline: press Your minutes\tit did nothing", "covered\t1"])
        #expect(try say("--coverage", [done]).first?.hasPrefix("not covered") == true, "it did not come to its end")
        #expect(try say("--coverage", ["uncovered\tTimeline: open\t1\tquiet", "done"]).first?.hasPrefix("not covered") == true, "nobody said why")
    }

    private var planted: Hold { hold(250, HoldWatch.planted) }

    @Test func aHoldFailsAndTheLaunchIsForgivenALittle() throws {
        #expect(try judge([planted]) == [])
        #expect(try judge([hold(130, "launch"), planted]) == [])
        #expect(try judge([hold(260, "launch"), planted]).count == 1)
        #expect(try judge([hold(130, "launch", ended: false), planted]).count == 1)
        #expect(try judge([hold(130, "after the launch"), hold(101, "Capture: open"), planted]).count == 2)
    }

    @Test func aFileUsedOnTheMainThreadFailsAtTheLaunchToo() throws {
        #expect(try judge([hold(0, "launch", .file), hold(0, "Timeline: open", .file), planted]).filter { $0.contains("file or lock") }.count == 2)
    }

    /// An app that has gone has to have merged its store's log, and that there was nothing to merge shows nothing.
    @Test func anEndingShowsThatTheLogWasMergedOnlyIfThereWasOne() throws {
        let log = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("wal-\(UUID().uuidString)"))
        #expect(try say("--merged", ["store log\t45295312", "done"], log.path) == ["merged\t45295312 bytes"], "SQLite may also remove it")
        try Data().write(to: log)
        #expect(try say("--merged", ["store log\t45295312", "done"], log.path) == ["merged\t45295312 bytes"])
        #expect(try say("--merged", ["store log\t0", "done"], log.path).first?.hasPrefix("not shown") == true)
        #expect(try say("--merged", ["done"], log.path).first?.hasPrefix("not shown") == true)
        try Data(count: 100).write(to: log)
        #expect(try say("--merged", ["store log\t45295312", "done"], log.path) == ["not merged\t100 of 45295312 bytes are left"])
    }

    /// The watchdog also writes down what it excuses, because a core was disturbed. That is said and does not fail.
    @Test func anExcusedHoldIsNotAFailure() throws {
        var excused = hold(130, "Capture: open")
        excused.heldMs = 80
        #expect(excused.isOverTheLimit)
        #expect(try judge([excused, planted]) == [])
        #expect(!hold(100, "Capture: open").isOverTheLimit)
        #expect(try judge([hold(100.4, "Capture: open"), planted]).count == 1)
    }

    /// An empty file is also what a watchdog that was never started leaves.
    @Test func aFileWithoutThePlantedHoldFails() throws {
        #expect(try judge([]).count == 1)
        #expect(try judge([hold(130, "launch")]).count == 1)
        #expect(try !judge([hold(120, HoldWatch.planted)]).isEmpty, "a quarter of a second, and it found half of that")
        #expect(try judge([planted, hold(180, HoldWatch.planted)]).count == 1, "only one was planted")
    }
}
