import Darwin
import FileLayerSupport
import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// Before today, so that the file system lets a file have been made then.
private let past: Int64 = 1_790_000_000_000

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func change(_ work: (inout Value) -> Void) { lock.withLock { work(&stored) } }
}

/// Invented session files, and what coverage has to say of them, worked out from the files and the saved cursors alone.
private struct CoverageFixture {
    let root: URL
    /// One line a batch, so that a file takes many and a pass several groups.
    var pi: PiSessionAdapter { PiSessionAdapter(sessionsFolder: root.appendingPathComponent("pi"), batchBytes: 1) }
    var claude: ClaudeCodeAdapter { ClaudeCodeAdapter(root: root.appendingPathComponent("claude")) }
    var adapters: [any SessionAdapter] { [pi, claude] }

    /// Nine of ten lines are no activity, but move the cursor all the same.
    static func lines(_ name: String, _ range: Range<Int>) -> String {
        range.map { line in
            (line % 10 == 0 ? Pi.user("\(name)-\(line)", "needle \(line)", at: base + Int64(line))
                : #"{"type":"label","id":"\#(line)"}"#) + "\n"
        }.joined()
    }

    private func append(_ text: String, _ path: String, changedMs: Int64) throws -> String {
        let file = root.appendingPathComponent(path), manager = FileManager.default
        if !manager.fileExists(atPath: file.path) {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(changedMs) / 1000)], ofItemAtPath: file.path)
        return file.path
    }

    @discardableResult func pi(_ name: String, _ range: Range<Int>, changedMs: Int64) throws -> String {
        let header = range.lowerBound == 0 ? Pi.header(name) + "\n" : ""
        return try append(header + Self.lines(name, range), "pi/work/\(name).jsonl", changedMs: changedMs)
    }
    /// Its last line has no end.
    func unfinished(_ name: String, changedMs: Int64) throws {
        let path = try pi(name, 0..<3, changedMs: changedMs)
        _ = try append(#"{"type":"mess"#, String(path.dropFirst(root.path.count + 1)), changedMs: changedMs)
    }
    @discardableResult func claude(_ name: String, _ texts: [String], changedMs: Int64) throws -> String {
        try append(texts.map { ClaudeFixture.user($0, uuid: $0, session: name) + "\n" }.joined(), "claude/work/\(name).jsonl", changedMs: changedMs)
    }

    static func info(_ path: String) -> stat {
        var info = stat()
        #expect(lstat(path, &info) == 0)
        return info
    }
    static func ms(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000 }

    /// Only for files that end with a whole line and did not change since they were read.
    func truth(_ store: ActivityStore) throws -> [SourceID: SourceCoverage] {
        var found: [SourceID: SourceCoverage] = [:]
        for adapter in adapters {
            var coverage = SourceCoverage()
            for input in try adapter.inputs() {
                let info = Self.info(input.id), changed = Self.ms(info.st_mtimespec)
                if access(input.id, R_OK) != 0 {
                    let made = min(Self.ms(info.st_birthtimespec), changed)
                    coverage.firstUnreadableCreationMs = min(coverage.firstUnreadableCreationMs ?? .max, made)
                    coverage.lastUnreadableChangeMs = max(coverage.lastUnreadableChangeMs ?? .min, changed)
                    coverage.unreadableFiles += 1
                } else if try store.cursor(of: adapter.source, inputID: input.id)?.position ?? 0 < info.st_size {
                    coverage.newestUnreadChangeMs = max(coverage.newestUnreadChangeMs ?? .min, changed)
                    coverage.filesLeft += 1
                }
            }
            found[adapter.source] = coverage
        }
        return found
    }
}

@Suite(.limited, .serialized) struct CoverageTests {
    private let sandbox: Sandbox
    private let files: CoverageFixture
    private let day: Int64 = 86_400_000
    init() throws {
        sandbox = try Sandbox()
        files = CoverageFixture(root: sandbox.root.appendingPathComponent("sessions"))
    }

    /// Three Pi files and two of Claude Code, read to their end, and then more of everything and a file nobody may open.
    private func grow(_ store: ActivityStore) async throws {
        for index in 0..<3 { try files.pi("p\(index)", 0..<20, changedMs: past - Int64(index) * day) }
        for index in 0..<2 { try files.claude("c\(index)", ["old\(index)"], changedMs: past - Int64(index) * 30 * day) }
        try await store.ingestSessions(files.adapters)
        let read = try store.coverage()
        try #require(try read == files.truth(store))
        for index in 0..<3 { try files.pi("p\(index)", 20..<150, changedMs: past + 100 - Int64(index) * 8 * day) }
        try files.claude("c1", ["new"], changedMs: past + 100 - 60 * day)
        let shut = try files.pi("shut", 0..<10, changedMs: past - 3 * day)
        try #require(chmod(shut, 0) == 0)
    }

    // MARK: Killed at every write

    private static func runNextJob() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_COVERAGE_ROOT"]!)
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() where name.hasSuffix(".todo") {
            let copy = root.appendingPathComponent(String(name.dropLast(5)))
            guard rename(root.appendingPathComponent(name).path, copy.path + ".taken") == 0 else { continue }
            let change = Int(copy.lastPathComponent)!
            KillingVFS.install(.init(change: change, mainFileOnly: false))
            let store = try ActivityStore(directory: copy)
            let opened = KillingVFS.changes
            try await store.ingestSessions(CoverageFixture(root: root.appendingPathComponent("sessions")).adapters, readers: 2)
            // The number of changes is not quite the same each time.
            if change > 0 { kill(getpid(), SIGKILL) }
            try "\(opened) \(KillingVFS.changes)".write(toFile: copy.path + ".changes", atomically: true, encoding: .utf8)
            _exit(0)
        }
    }

    @Test func killedAtEveryWriteItSaysWhatTheCursorsSay() async throws {
        do { try await grow(sandbox.store()) }
        let start = sandbox.storeFolder, root = sandbox.root
        setenv("RUNIR_COVERAGE_ROOT", root.path, 1)
        defer { unsetenv("RUNIR_COVERAGE_ROOT") }
        func copy(_ change: Int) throws -> URL {
            let folder = root.appendingPathComponent("\(change)")
            try #require(clonefile(start.path, folder.path, 0) == 0)
            try Data().write(to: URL(fileURLWithPath: folder.path + ".todo"))
            return folder
        }
        let whole = try copy(0)
        await #expect(processExitsWith: .success) { try await CoverageTests.runNextJob() }
        let counts = try String(contentsOfFile: whole.path + ".changes", encoding: .utf8).split(separator: " ").map { Int($0)! }
        try #require(counts[1] - counts[0] > 20)
        let finished = try ActivityStore(directory: whole)
        let expected = try finished.records(), end = try files.truth(finished)
        #expect(try finished.coverage() == end)
        #expect(end["pi"]?.filesLeft == 0 && end["pi"]?.unreadableFiles == 1 && end["claude-code"] == SourceCoverage())

        let before = try ActivityStore(directory: start)
        let old = try before.coverage()
        func cursors(_ store: ActivityStore) throws -> [SourceCursor?] {
            try files.adapters.flatMap { adapter in try adapter.inputs().map { try store.cursor(of: adapter.source, inputID: $0.id) } }
        }
        let oldCursors = try cursors(before)
        var between = 0, untouched = 0
        for batch in stride(from: counts[0] + 1, through: counts[1], by: 8).map({ $0..<min($0 + 8, counts[1] + 1) }) {
            let copies = try batch.map { ($0, try copy($0)) }
            await withTaskGroup(of: Void.self) { group in
                for _ in copies { group.addTask { await #expect(processExitsWith: .signal(SIGKILL)) { try await CoverageTests.runNextJob() } } }
            }
            for (change, folder) in copies {
                let store = try ActivityStore(directory: folder)
                let found = try store.coverage(), truth = try files.truth(store)
                if try cursors(store) == oldCursors {
                    // Nothing of this pass is in the store, so it still speaks of the one before.
                    #expect(found == old, "change \(change)")
                    untouched += 1
                } else {
                    #expect(found == truth, "change \(change)")
                    if truth != end { between += 1 }
                }
                try await store.ingestSessions(files.adapters)
                #expect(try store.coverage() == end, "change \(change)")
                #expect(try store.records() == expected, "change \(change)")
                try FileManager.default.removeItem(at: folder)
            }
        }
        #expect(untouched > 0 && between > 0)
        print("COVERAGE killed at \(counts[1] - counts[0]) changes: \(untouched) before the first group, \(between) between two")
    }

    // MARK: Nothing new, nothing written

    @Test func aPassWithNothingNewWritesNothing() async throws {
        let store = try sandbox.store()
        // More files than a group takes, so that groups end before the pass does.
        for index in 0..<150 { try files.pi("p\(index)", 0..<1, changedMs: past - Int64(index) * 60_000) }
        // One whose last line was never finished, in the middle.
        try files.unfinished("half", changedMs: past - 75 * 60_000)
        let shut = try files.pi("shut", 0..<3, changedMs: past - 80 * 60_000)
        try #require(chmod(shut, 0) == 0)
        try await store.ingestSessions(files.adapters)
        let coverage = try store.coverage()
        #expect(coverage["pi"]?.filesLeft == 0 && coverage["pi"]?.unreadableFiles == 1 && coverage["claude-code"] == SourceCoverage())
        func look() throws -> [String] {
            let log = CoverageFixture.info(store.file.path + "-wal"), main = CoverageFixture.info(store.file.path)
            return [try "\(store.dataVersion)"] + [log, main].map { "\($0.st_size) \($0.st_mtimespec.tv_sec).\($0.st_mtimespec.tv_nsec)" }
        }
        let before = try look()
        try await store.ingestSessions(files.adapters)
        #expect(try look() == before)
    }

    // MARK: Which days

    @Test func oneUnreadableFileMarksOnlyItsSpan() async throws {
        let store = try sandbox.store()
        #expect(try store.coverage().isEmpty)
        try files.pi("new", 0..<20, changedMs: past + 30 * day)
        // The file system moves the day a file was made back with the day it was changed.
        let shut = try files.pi("shut", 0..<10, changedMs: past)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(past + 2 * day) / 1000)], ofItemAtPath: shut)
        try files.pi("old", 0..<20, changedMs: past - 30 * day)
        try #require(chmod(shut, 0) == 0)
        let report = try #require(try await store.ingestSessions(files.adapters)["pi"])
        #expect(report.failedInputs == [shut])
        let coverage = try #require(try store.coverage()["pi"])
        #expect(try store.coverage() == files.truth(store))
        #expect(coverage.filesLeft == 0 && coverage.unreadableFiles == 1 && !coverage.isComplete)
        #expect(coverage.firstUnreadableCreationMs == past && coverage.lastUnreadableChangeMs == past + 2 * day)
        let marked = (-31...31).filter { coverage.mayMiss(past + Int64($0) * day..<past + Int64($0 + 1) * day) }
        #expect(marked == [0, 1, 2])
        try #require(chmod(shut, 0o600) == 0)
        try await store.ingestSessions(files.adapters)
        #expect(try store.coverage()["pi"] == SourceCoverage())
    }

    @Test func aFolderThatCannotBeListedHasNoLastDay() async throws {
        let store = try sandbox.store(), path = try files.pi("new", 0..<3, changedMs: past)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try #require(chmod(folder, 0) == 0)
        defer { chmod(folder, 0o700) }
        try await store.ingestSessions(files.adapters)
        let coverage = try #require(try store.coverage()["pi"])
        let made = CoverageFixture.ms(CoverageFixture.info(folder).st_birthtimespec)
        #expect(coverage.unreadableFiles == 1 && coverage.filesLeft == 0)
        #expect(coverage.firstUnreadableCreationMs == made && coverage.lastUnreadableChangeMs == nil)
        #expect(coverage.mayMiss(made + 900 * day..<made + 901 * day) && !coverage.mayMiss(made - day..<made))
    }

    /// Cannot be read the first time.
    private struct Flaky: SessionAdapter {
        let inner: PiSessionAdapter
        let name: String
        let reads = Box(0)
        let onRead: @Sendable (Int) throws -> Void
        var source: SourceID { inner.source }
        var fileFormat: Int? { inner.fileFormat }
        func inputs() throws -> [SourceInput] { try inner.inputs() }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            guard input.id.hasSuffix(name) else { return try inner.read(input, after: cursor) }
            let read = reads.value
            reads.change { $0 += 1 }
            try onRead(read)
            if read == 0 { throw CocoaError(.fileReadUnknown) }
            return try inner.read(input, after: cursor)
        }
    }

    @Test func aFileTriedAgainIsLeftUntilItsLastBatchIsSaved() async throws {
        let store = try sandbox.store()
        try files.pi("new", 0..<20, changedMs: past + day)
        try files.pi("flaky", 0..<20, changedMs: past)
        let left = Box<[Int?]>([])
        let adapter = Flaky(inner: files.pi, name: "flaky.jsonl") { read in
            guard read > 0 else { return }
            let found = try store.coverage()["pi"]?.filesLeft
            left.change { $0.append(found) }
        }
        try await store.ingestSessions([adapter])
        #expect(left.value.count > 10 && left.value.allSatisfy { $0 == 1 })
        #expect(try store.coverage()["pi"] == SourceCoverage())
    }

    /// A deleted file has nothing left to read. One in a folder that was shut still may have.
    @Test(arguments: [false, true]) func aFileThatGoesWhileItIsReadMarksNothing(onlyShut: Bool) async throws {
        let store = try sandbox.store()
        try files.pi("new", 0..<20, changedMs: past + day)
        let path = try files.pi("flaky", 0..<20, changedMs: past), folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        defer { chmod(folder, 0o700) }
        let adapter = Flaky(inner: files.pi, name: "flaky.jsonl") { _ in
            if onlyShut { #expect(chmod(folder, 0) == 0) } else { #expect(unlink(path) == 0) }
        }
        let report = try await store.ingestSessions([adapter])["pi"]
        #expect(report?.failedInputs.contains(path) == true)
        let coverage = try #require(try store.coverage()["pi"])
        #expect(coverage.filesLeft == 0 && (coverage.unreadableFiles > 0) == onlyShut)
    }

    @Test func aFileThatIsLeftMarksEveryDayUntilItsLastChange() {
        let none = SourceCoverage(), left = SourceCoverage(filesLeft: 1, newestUnreadChangeMs: 50)
        #expect(!none.mayMiss(0..<100))
        #expect(left.mayMiss(0..<10) && left.mayMiss(50..<60) && !left.mayMiss(51..<60))
        #expect(SourceCoverage(filesLeft: 1).mayMiss(51..<60))
    }

    /// An adapter that has learned more since: it has to read all files again, although nobody wrote to them.
    private struct Learned: SessionAdapter {
        let inner: PiSessionAdapter
        let fileFormat: Int?
        var source: SourceID { inner.source }
        func inputs() throws -> [SourceInput] { try inner.inputs() }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch { try inner.read(input, after: cursor) }
    }

    @Test(arguments: [1, 2]) func onlyFilesWithSomethingToReadAreLeft(format: Int) async throws {
        let store = try sandbox.store()
        try files.pi("new", 0..<3, changedMs: past)
        try files.pi("old", 0..<3, changedMs: past - 30 * day)
        try await store.ingestSessions([files.pi])
        try files.pi("new", 3..<200, changedMs: past + day)
        let seen = Box<[Int?]>([])
        try await store.ingestSessions([Learned(inner: files.pi, fileFormat: format)], readers: 1) { _, _, _ in
            #expect(throws: Never.self) { let left = try store.coverage()["pi"]?.filesLeft; seen.change { $0.append(left) } }
        }
        #expect(seen.value.first == (format == 1 ? 1 : 2) && seen.value.last == 0)
    }

    /// A tool that writes right after the pass has listed the files.
    private struct WrittenAfterListing: SessionAdapter {
        let inner: PiSessionAdapter
        let write: @Sendable () throws -> Void
        var source: SourceID { inner.source }
        var fileFormat: Int? { inner.fileFormat }
        func inputs() throws -> [SourceInput] {
            let listed = try inner.inputs()
            try write()
            return listed
        }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch { try inner.read(input, after: cursor) }
    }

    @Test func whatWasWrittenDuringThePassBeforeIsLeftUntilItIsRead() async throws {
        let store = try sandbox.store(), files = files, day = day
        try files.pi("quiet", 0..<20, changedMs: past)
        try await store.ingestSessions([WrittenAfterListing(inner: files.pi) { try files.pi("quiet", 20..<40, changedMs: past + 1000) }])
        // A later file is saved first. A kill after any group leaves what that group says.
        try files.pi("busy", 0..<200, changedMs: past + day)
        let left = Box<[Int?]>([])
        try await store.ingestSessions([files.pi], readers: 1) { _, _, _ in
            #expect(throws: Never.self) {
                let found = try store.coverage()["pi"]
                #expect(try found == files.truth(store)["pi"])
                left.change { $0.append(found?.filesLeft) }
            }
        }
        #expect(left.value.count > 1 && left.value.last == 0)
    }

    // MARK: A source that cannot be looked through

    private struct Stalling: SessionAdapter {
        let inner: PiSessionAdapter
        let inListing: Bool
        let gate = DispatchSemaphore(value: 0)
        let isStuck = Box(false)
        func wait() { isStuck.change { $0 = true }; gate.wait() }
        var source: SourceID { inner.source }
        func inputs() throws -> [SourceInput] {
            if inListing { wait() }
            return try inner.inputs()
        }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            if !inListing { wait() }
            return try inner.read(input, after: cursor)
        }
    }

    @Test(arguments: [false, true]) func aStalledSourceIsNotSaidToBeRead(inListing: Bool) async throws {
        let store = try sandbox.store()
        try files.pi("new", 0..<3, changedMs: past)
        try await store.ingestSessions([files.pi])
        try files.pi("new", 3..<6, changedMs: past + day)
        let stalling = Stalling(inner: files.pi, inListing: inListing)
        defer { stalling.gate.signal() }
        let limit = SessionReadLimit(.zero) { _ in while !stalling.isStuck.value { try await Task.sleep(for: .milliseconds(5)) } }
        let report = try await store.ingestSessions([stalling], limits: ["pi": limit])["pi"]
        #expect(report?.failedInputs == ["pi"])
        // Without a listing there is nothing new to say.
        #expect(try store.coverage()["pi"] == (inListing ? SourceCoverage() : SourceCoverage(filesLeft: 1, newestUnreadChangeMs: past + day)))
    }

    // MARK: Others at the same cursors

    @Test func aPassBesideAnotherNeverSaysLessIsLeft() async throws {
        let store = try sandbox.store(), other = try sandbox.store(), files = files, day = day
        try files.pi("new", 0..<150, changedMs: past)
        try files.pi("old", 0..<10, changedMs: past - 30 * day)
        let groups = Box(0)
        try await store.ingestSessions([files.pi], readers: 1) { _, _, _ in
            groups.change { $0 += 1 }
            guard groups.value == 1 else { return }
            // After this pass listed the files one appears, and another pass begins to read it.
            await #expect(throws: CancellationError.self) {
                try files.pi("late", 0..<200, changedMs: past + day)
                let pass = Task {
                    try await other.ingestSessions([files.pi], readers: 1) { _, _, _ in withUnsafeCurrentTask { $0?.cancel() } }
                }
                _ = try await pass.value
            }
            #expect((try? other.coverage())?["pi"]?.newestUnreadChangeMs == past + day)
        }
        let after = try #require(try store.coverage()["pi"])
        #expect(after.filesLeft > 0 && after.newestUnreadChangeMs == past + day)
        try await store.ingestSessions([files.pi])
        #expect(try store.coverage()["pi"] == SourceCoverage())
    }

    @Test func whatMovesCursorsWithoutKeepingCoverageDropsIt() async throws {
        let store = try sandbox.store()
        try files.pi("new", 0..<30, changedMs: past)
        try await store.ingestSessions(files.adapters)
        try store.resetCursors(of: "pi")
        #expect(try store.coverage() == ["claude-code": SourceCoverage()])
        try await store.ingestSessions(files.adapters)
        #expect(try store.coverage().count == 2)
        try files.pi("new", 30..<40, changedMs: past + day)
        try store.ingest(from: files.pi)
        #expect(try store.coverage() == ["claude-code": SourceCoverage()])
        // Nor does a pass that was under way bring it back with what it thought before.
        try files.pi("new", 40..<200, changedMs: past + 2 * day)
        let once = Once()
        try await store.ingestSessions([files.pi], readers: 1) { _, _, _ in
            #expect(throws: Never.self) { try once.run { try store.resetCursors(of: "pi") } }
        }
        #expect(try store.coverage()["pi"] == nil)
        try await store.ingestSessions([files.pi])
        #expect(try store.coverage()["pi"] == SourceCoverage())
    }

    @Test func aForgetLeavesItAsItWas() async throws {
        let store = try sandbox.store()
        try await grow(store)
        let before = try store.coverage()
        for source: SourceID in ["pi", "claude-code"] { try #require(store.forget(.source(source)).erased) }
        #expect(try store.coverage() == before)
    }
}
