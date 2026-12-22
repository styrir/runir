import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// The window's turn, its mark, and the reader that stands aside for it.
@Suite(.limited, .serialized) struct OwnerTurnTests {
    let sandbox: Sandbox
    init() throws { sandbox = try Sandbox() }

    private typealias Step = StoreWindow.Step
    private struct Stop: Error {}
    private static let forgetAlpha = OwnerChange.Kind.forget(.init(.activity(.source("alpha"))))

    private var markPath: String { sandbox.path("store/owner-change") }
    private var mark: Data? { FileManager.default.contents(atPath: markPath) }
    private func writer() -> String { sandbox.path("store/activity.writer") }

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func change(_ work: (inout Value) -> Void) { lock.withLock { work(&stored) } }
    }

    /// What became of a writing call of the reader.
    private static func outcome(_ work: () throws -> Void) throws -> Int32 {
        do { try work(); return 0 }
        catch ActivityStoreError.turnTaken { return 1 }
        catch ActivityStoreError.newerSchema { return 2 }
    }

    private static var now: UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    // MARK: The other process

    private static func run(_ folder: URL, _ job: String) async {
        setenv("RUNIR_TURN_FOLDER", folder.path, 1)
        setenv("RUNIR_TURN_JOB", job, 1)
        defer { unsetenv("RUNIR_TURN_FOLDER"); unsetenv("RUNIR_TURN_JOB") }
        let isKilled = job.hasPrefix("kill") || job.hasPrefix("hold")
        await #expect(processExitsWith: isKilled ? .signal(SIGKILL) : .success) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_TURN_FOLDER"]!)
            let job = ProcessInfo.processInfo.environment["RUNIR_TURN_JOB"]!.split(separator: " ").map(String.init)
            OwnerTurnTests.endWithTheTests()
            switch job[0] {
            case "steps": try OwnerTurnTests.stepFast(folder)
            case "looks": try OwnerTurnTests.lookAndStep(folder)
            case "kill": try await OwnerTurnTests.dieInATurn(folder, Int(job[1])!)
            case "hold":
                let peer = try Peer(folder, child: true), store = try ActivityStore(directory: folder)
                try store.locked { try peer.send(getpid()); try peer.receive() }
            case "holdOpening":
                let peer = try Peer(folder, child: true), opening = try OpeningLock(folder: folder.path)
                try peer.send(getpid())
                try peer.receive()
                opening.release()
            default:
                let peer = try Peer(folder, child: true), path = folder.appendingPathComponent("activity.writer").path
                while try peer.receive() != 0 { try peer.send(WriterGateTests.held(path) ? 1 : 0) }
            }
        }
    }

    /// A test run that crashes cannot tell its other process to stop, and one that steps would go on for good.
    private static func endWithTheTests() {
        let tests = getppid()
        Thread.detachNewThread {
            while tests != 1, getppid() == tests { usleep(200_000) }
            _exit(3)
        }
    }

    /// The reader of `turn.c`: steps as fast as it can, and writes down when it set out for each one it took and
    /// when that one ran.
    private static func stepFast(_ folder: URL) throws {
        let peer = try Peer(folder, child: true), root = folder.deletingLastPathComponent()
        let store = try ActivityStore(forReader: folder)
        let log = open(root.appendingPathComponent("steps").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        let inside = root.appendingPathComponent("inside").path
        var overlaps: Int32 = 0, isFresh = true
        try peer.send()
        while !peer.ready() {
            var times = (now, UInt64(0))
            do {
                if isFresh { try store.beginPass() }
                isFresh = false
                try store.locked {
                    if mkdir(inside, 0o700) != 0 { overlaps += 1 }
                    try store.database.run("INSERT INTO cursor_resets VALUES('reader', 1) ON CONFLICT DO UPDATE SET count=count+1")
                    rmdir(inside)
                    times.1 = now
                    guard write(log, &times, 16) == 16 else { throw CocoaError(.fileWriteUnknown) }
                }
            } catch ActivityStoreError.turnTaken {
                isFresh = true
                usleep(2000)
            }
        }
        try peer.receive()
        try peer.send(overlaps)
    }

    /// A reader that stops between its two looks until it is told to go on. Reports what became of the step,
    /// how many records there are, and then the same for a fresh pass.
    private static func lookAndStep(_ folder: URL) throws {
        let peer = try Peer(folder, child: true), store = try ActivityStore(forReader: folder), once = Once()
        try store.beginPass()
        try peer.send(outcome {
            _ = try ReaderWatch.$onLooked.withValue({ once.run { try! peer.send(); try! peer.receive() } }) {
                try store.ingest([record("late")])
            }
        })
        try peer.send(Int32(store.count()))
        try peer.receive()
        try peer.send(outcome {
            try store.beginPass()
            try store.ingest([record("late"), record("old")])
        })
        try peer.send(Int32(store.count()))
    }

    /// `at` is a step, or -1 for right after the removal, still in the work.
    private static func dieInATurn(_ folder: URL, _ at: Int) async throws {
        @Sendable func die() { kill(getpid(), SIGKILL); while true { pause() } }
        let target = at < 0 ? nil : Step.allCases[at]
        try await StoreWindow.$onStep.withValue({ step in
            if step == target { die() }
            // Only a failed flush leads to a second one.
            if step == .flushFolder, target == .flushFolderAgain { throw POSIXError(.EIO) }
        }) {
            let window = try StoreWindow(directory: folder)
            try await window.turn(forgetAlpha, confirmedMs: 1234) {
                try $0.forget(.source("alpha"))
                if at < 0 { die() }
            }
        }
    }

    // MARK: No reader step begins after the mark

    @Test func noReaderStepBeginsAfterTheMark() async throws {
        let folder = sandbox.storeFolder, peer = try Peer(folder), inside = sandbox.path("inside")
        let window = try StoreWindow(directory: folder)
        _ = try sandbox.store()
        async let child: Void = Self.run(folder, "steps")
        try peer.receive()
        func steps() -> Int { (FileManager.default.contents(atPath: sandbox.path("steps"))?.count ?? 0) / 16 }
        let marked = Box<[ClosedRange<UInt64>]>([]), down = Box<UInt64>(0)
        let begin = ContinuousClock.now
        // As often as the probe this comes from. On a very busy Mac fewer are enough.
        while marked.value.count < 300, marked.value.count < 50 || .now - begin < .seconds(90) {
            // The reader comes back after every turn.
            let before = steps()
            while steps() < before + 2 { usleep(500) }
            try await StoreWindow.$onStep.withValue({ step in
                if step == .open { down.change { $0 = Self.now } }
                if step == .remove { marked.change { $0.append(down.value...Self.now) } }
            }) {
                try await window.turn(.turn, confirmedMs: 1) { store in
                    for _ in 0..<3 {
                        try store.locked {
                            #expect(mkdir(inside, 0o700) == 0, "a step of the reader ran inside the turn")
                            try store.database.run("INSERT INTO cursor_resets VALUES('window', 1) ON CONFLICT DO UPDATE SET count=count+1")
                            rmdir(inside)
                        }
                        await Task.yield()
                    }
                }
            }
        }
        try peer.send()
        #expect(try peer.receive() == 0, "steps of the two overlapped")
        await child
        let begun = try Data(contentsOf: URL(fileURLWithPath: sandbox.path("steps"))).withUnsafeBytes { Array($0.bindMemory(to: (UInt64, UInt64).self)) }
        #expect(begun.count >= marked.value.count * 2)
        // Setting out is not enough: a reader held up on the way may find the mark gone again.
        let late = begun.filter { start, ran in marked.value.contains { $0.contains(start) && $0.contains(ran) } }
        #expect(late.isEmpty, "\(late.count) steps began while the mark was down")
    }

    // MARK: Whole or absent

    /// The steps of a withdrawal are in `TurnRestartTests`.
    @Test(arguments: [-1] + StoreWindow.Step.allCases.indices.filter { ![.void, .flushVoid].contains(StoreWindow.Step.allCases[$0]) })
    func killedAtEachStepTheMarkIsWholeOrAbsent(at index: Int) async throws {
        let store = try sandbox.store()
        try store.ingest([record("old"), record("other", source: "beta")])
        await Self.run(sandbox.storeFolder, "kill \(index)")

        let step = index < 0 ? nil : Step.allCases[index]
        let isAbsent = [.create, .write, .flush, .rename, .flushRemoval, .letGo].contains(step)
        let isRemoved = [nil, .remove, .flushRemoval, .letGo].contains(step)
        let isStarted = [nil, .flushStart, .work, .remove].contains(step)
        #expect(try store.count() == (isRemoved ? 1 : 2))
        let reader = try ActivityStore(forReader: sandbox.storeFolder)
        #expect(reader.mustStandAside == !isAbsent)

        let window = try StoreWindow(directory: sandbox.storeFolder)
        #expect(access(sandbox.path("store/.owner-change"), F_OK) != 0)
        switch try window.settle() {
        case .nothing: #expect(isAbsent)
        case .unfinishable: Issue.record("the mark was neither whole nor absent")
        case .pending(let change), .forget(let change):
            #expect(!isAbsent)
            #expect(try window.settle() == (isStarted ? .forget(change) : .pending(change)))
            if !isStarted { try window.resume(change) }
            #expect(change.kind == Self.forgetAlpha)
            #expect(change.confirmedMs == 1234)
            // The next window can carry on from it.
            try await window.turn(finishing: change) { _ = try $0.forget(.source("alpha")) }
            #expect(mark == nil)
            #expect(try store.count() == 1)
            #expect(!reader.mustStandAside)
        }
    }

    @Test(arguments: [StoreWindow.Step.create, .write, .flush, .rename]) func aMarkThatCannotBeWrittenRefusesTheChange(_ failing: StoreWindow.Step) async throws {
        let window = try StoreWindow(directory: sandbox.storeFolder), ran = Box(false)
        await #expect(throws: StoreWindowError.markNotWritten(diskFull: true)) {
            try await StoreWindow.$onStep.withValue({ if $0 == failing { throw POSIXError(.ENOSPC) } }) {
                try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ in ran.change { $0 = true } }
            }
        }
        #expect(!ran.value)
        #expect(mark == nil)
        #expect(access(sandbox.path("store/.owner-change"), F_OK) != 0)
        #expect(StoreWindowError.markNotWritten(diskFull: true).description == "The disk is full. Nothing was changed.")
        #expect(try window.settle() == .nothing)
    }

    @Test func aFailedFlushAfterTheRenameCountsAsAMark() async throws {
        let store = try sandbox.store(), window = try StoreWindow(directory: sandbox.storeFolder)
        let reader = try ActivityStore(forReader: sandbox.storeFolder)
        try store.ingest([record("old")])
        try reader.beginPass()
        let steps = Box<[Step]>([])
        try await StoreWindow.$onStep.withValue({ step in
            steps.change { $0.append(step) }
            if step == .flushFolder { throw POSIXError(.EIO) }
        }) {
            try await window.turn(Self.forgetAlpha, confirmedMs: 1) { turn in
                #expect(reader.mustStandAside)
                #expect(throws: ActivityStoreError.turnTaken) { try reader.ingest([record("late")]) }
                try turn.forget(.source("alpha"))
            }
        }
        // It is flushed after all before anything is removed.
        #expect(steps.value == [.create, .write, .flush, .rename, .flushFolder, .open, .wait, .next, .held, .flushFolderAgain, .start, .flushStart, .work, .remove, .flushRemoval, .letGo])
        #expect(mark == nil)
        #expect(try store.count() == 0)

        // If that fails too, nothing is removed and the mark goes the proper way.
        try store.ingest([record("new")])
        await #expect(throws: StoreWindowError.markNotWritten(diskFull: false)) {
            try await StoreWindow.$onStep.withValue({ if [.flushFolder, .flushFolderAgain].contains($0) { throw POSIXError(.EIO) } }) {
                try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ = try $0.forget(.source("alpha")) }
            }
        }
        #expect(mark == nil)
        #expect(try store.count() == 1)
        #expect(try !WriterGateTests.held(writer()))
    }

    // MARK: Between the reader's two looks

    /// It dies before its Forget removed anything, or after. In the first case only the mark can tell the reader.
    @Test(arguments: [false, true]) func aWindowThatStartsBetweenTheReadersLooksLosesNoMark(hasRemoved: Bool) async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        try store.ingest([record("old")])
        // A window died in a correction. With no window about, the reader takes its mark for absent.
        try OwnerChange(.turn, confirmedMs: 1).bytes.write(to: URL(fileURLWithPath: markPath))
        async let child: Void = Self.run(folder, "looks")
        try peer.receive()

        var window: StoreWindow? = try StoreWindow(directory: folder)
        #expect(try window?.settle() == .nothing)
        #expect(mark == nil)
        await #expect(throws: Stop.self) {
            try await window?.turn(Self.forgetAlpha, confirmedMs: 1234) {
                if hasRemoved { try $0.forget(.source("alpha")) }
                throw Stop()
            }
        }
        window = nil
        let left = try #require(mark), before = try store.dataVersion

        for _ in 0..<2 {
            try peer.send()
            #expect(try peer.receive() == 1)
            #expect(try peer.receive() == (hasRemoved ? 0 : 1))
        }
        #expect(try store.dataVersion == before, "the reader wrote something")
        await child
        #expect(mark == left)
        guard case .forget(let change) = try StoreWindow(directory: folder).settle() else { Issue.record("the mark is lost"); return }
        #expect(change.kind == Self.forgetAlpha && change.confirmedMs == 1234)
    }

    @Test(arguments: [false, true]) func aWholeTurnBetweenTheReadersLooksEndsThePass(isForget: Bool) async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        try store.ingest([record("old")])
        let window = try StoreWindow(directory: folder)
        async let child: Void = Self.run(folder, "looks")
        try peer.receive()
        try await window.turn(isForget ? Self.forgetAlpha : .turn, confirmedMs: 1) {
            if isForget { try $0.forget(.source("alpha")) } else { try $0.save(Project(id: "garden", name: "Garden")) }
        }
        #expect(mark == nil)
        let before = try store.dataVersion
        try peer.send()
        #expect(try peer.receive() == 1)
        #expect(try peer.receive() == (isForget ? 0 : 1))
        #expect(try store.dataVersion == before, "the reader wrote something")
        // A fresh pass goes on, and does not bring back what was forgotten.
        try peer.send()
        #expect(try peer.receive() == 0)
        #expect(try peer.receive() == (isForget ? 1 : 2))
        await child
    }

    @Test func aWholeUpgradeBetweenTheReadersLooksMakesItStandBy() async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        try store.ingest([record("old")])
        async let child: Void = Self.run(folder, "looks")
        try peer.receive()
        let steps = StoreSchema.migrations + ["CREATE TABLE example(n)"]
        try await StoreWindow(directory: folder, migrations: steps).turn(.turn, confirmedMs: 1) {
            let version = try $0.schemaVersion
            #expect(version == steps.count)
        }
        #expect(mark == nil)
        let before = try store.dataVersion
        try peer.send()
        #expect(try peer.receive() == 2)
        #expect(try peer.receive() == 1)
        try peer.send()
        #expect(try peer.receive() == 2)
        #expect(try peer.receive() == 1)
        #expect(try store.dataVersion == before, "the older reader wrote to the newer store")
        await child
    }

    @Test func aPassEndsWithTheMarkAndStaysEnded() throws {
        let store = try ActivityStore(forReader: sandbox.storeFolder)
        #expect(throws: ActivityStoreError.turnTaken) { try store.ingest([record("no pass yet")]) }
        try store.beginPass()
        try store.ingest([record("one")])
        // Its own commits, a clearing and the merge of its log do not end it.
        try store.locked { try store.database.execute("INSERT INTO erasures DEFAULT VALUES") }
        #expect(try store.finishErasing())
        #expect(store.mergeLog())
        try store.ingest([record("two")])

        let path = URL(fileURLWithPath: markPath)
        try OwnerChange(Self.forgetAlpha, confirmedMs: 1).bytes.write(to: path)
        #expect(throws: ActivityStoreError.turnTaken) { try store.ingest([record("three")]) }
        #expect(throws: ActivityStoreError.turnTaken) { try store.beginPass() }
        #expect(try store.count() == 2)
        try FileManager.default.removeItem(at: path)
        #expect(throws: ActivityStoreError.turnTaken) { try store.ingest([record("three")]) }
        try store.beginPass()
        try store.ingest([record("three")])
        #expect(try store.count() == 3)
    }

    @Test func theReaderCreatesNoStoreUnderAMark() throws {
        let window = try StoreWindow(directory: sandbox.storeFolder), path = URL(fileURLWithPath: markPath)
        try OwnerChange(.turn, confirmedMs: 1).bytes.write(to: path)
        #expect(throws: ActivityStoreError.turnTaken) { try ActivityStore(forReader: sandbox.storeFolder) }
        #expect(access(sandbox.path("store/activity.sqlite"), F_OK) != 0)
        #expect(try window.settle() == .nothing)
        _ = try ActivityStore(forReader: sandbox.storeFolder)
    }

    /// A session file that claims to be large, and a mark that comes while it is read.
    private struct Large: SessionAdapter {
        let source: SourceID = "versions"
        /// How often it was read before.
        let whileReading: @Sendable (Int) throws -> Void
        private let reads = Box(0)
        init(_ whileReading: @escaping @Sendable (Int) throws -> Void = { _ in }) { self.whileReading = whileReading }
        func inputs() -> [SourceInput] { [SourceInput(id: "only", size: 300_000_000)] }
        func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
            defer { reads.change { $0 += 1 } }
            try whileReading(reads.value)
            return SourceBatch(records: [try record("x", source: source)], next: SourceCursor(position: 1))
        }
    }

    /// The mark comes during the first read, or while an input that failed is tried again.
    @Test(arguments: [0, 1]) func aPassOverSessionsPassesTheErrorUpAndGivesItsMemoryBack(at read: Int) async throws {
        let store = try ActivityStore(forReader: sandbox.storeFolder), path = URL(fileURLWithPath: markPath)
        @Sendable func budget() throws -> [Int64] {
            try store.writer.locked { try ["cache_size", "wal_autocheckpoint"].map { try store.database.integer("PRAGMA \($0)") } }
        }
        let usual = try budget()
        try store.beginPass()
        let adapter = Large {
            #expect(try budget() != usual)
            guard $0 == read else { throw CocoaError(.fileReadUnknown) }
            try OwnerChange(Self.forgetAlpha, confirmedMs: 1).bytes.write(to: path)
        }
        await #expect(throws: ActivityStoreError.turnTaken) { try await store.ingestSessions([adapter]) }
        #expect(try budget() == usual)
        #expect(try store.count() == 0)
        #expect(mark != nil)
    }

    // MARK: A mark that this build cannot finish

    /// Invented damage, by name. Each puts something at the path.
    private func damages() throws -> [(String, (String) throws -> Void)] {
        let whole = try OwnerChange(Self.forgetAlpha, confirmedMs: 1).bytes
        func changed(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var object = try #require(JSONSerialization.jsonObject(with: whole) as? [String: Any])
            change(&object)
            return try JSONSerialization.data(withJSONObject: object)
        }
        let newer = try changed { $0["format"] = 3 }, older = try changed { $0["format"] = 1 }, phase = try changed { $0["phase"] = 3 }, kind = try changed { $0["kind"] = "tidy" }
        let extra = try changed { $0["exceptProject"] = "garden" }, two = try changed { $0["project"] = "garden" }
        let none = try changed { $0["source"] = nil }, backwards = try changed { $0["source"] = nil; $0["fromMs"] = 9; $0["untilMs"] = 3 }
        func put(_ data: Data) -> (String) throws -> Void { { try data.write(to: URL(fileURLWithPath: $0)) } }
        let other = sandbox.path("other")
        return [
            ("empty", put(Data())), ("garbage", put(Data([0, 1, 2, 255]))), ("half", put(whole.prefix(whole.count / 2))),
            ("newer format", put(newer)), ("older format", put(older)), ("unknown phase", put(phase)), ("unknown kind", put(kind)), ("unknown field", put(extra)),
            ("two scopes", put(two)), ("no scope", put(none)), ("backwards range", put(backwards)),
            ("too long", put(whole + Data(repeating: 32, count: OwnerMark.sizeLimit))),
            ("link", { try whole.write(to: URL(fileURLWithPath: other)); #expect(symlink(other, $0) == 0) }),
            ("second name", { try whole.write(to: URL(fileURLWithPath: other)); #expect(link(other, $0) == 0) }),
            ("not readable", { try whole.write(to: URL(fileURLWithPath: $0)); #expect(chmod($0, 0) == 0) }),
            ("pipe", { #expect(mkfifo($0, 0o600) == 0) }),
            ("folder", { #expect(mkdir($0, 0o700) == 0) })
        ]
    }

    @Test func nothingIsWrittenUnderAMarkNobodyKnowsAndOnlyDiscardRemovesIt() async throws {
        let store = try sandbox.store(), window = try StoreWindow(directory: sandbox.storeFolder)
        try store.ingest([record("old", folder: sandbox.path("gone"))])
        func isThere() -> Bool { var info = stat(); return lstat(markPath, &info) == 0 }
        for (name, put) in try damages() {
            let reader = try ActivityStore(forReader: sandbox.storeFolder)
            try reader.beginPass()
            try put(markPath)
            let before = try store.dataVersion
            let writes: [(String, () async throws -> Void)] = [
                ("save", { try reader.save(Project(id: "garden", name: "Garden")) }),
                ("ingest", { try reader.ingest([record("late")]) }),
                ("adapter", { try reader.ingest(from: VersionAdapter(position: 1, text: "one")) }),
                ("sessions", { try await reader.ingestSessions([Large()]) }),
                ("resolver", { _ = try ProjectResolver.attribute(in: reader) }),
                ("clearing", { try reader.finishErasing() }),
                ("pass", { try reader.beginPass() })
            ]
            for (path, write) in writes {
                await #expect(throws: ActivityStoreError.turnTaken, "\(name), \(path)") { try await write() }
            }
            #expect(try store.dataVersion == before, "\(name)")
            #expect(isThere(), "\(name)")

            #expect(try window.settle() == .unfinishable, "\(name)")
            await #expect(throws: StoreWindowError.unfinishedForget) {
                try await window.turn(.turn, confirmedMs: 1) { _ in Issue.record("\(name): a turn ran") }
            }
            let asked = try window.askToDiscard()
            #expect(isThere(), "\(name): one yes is not enough")
            try window.discard(asked)
            #expect(!isThere(), "\(name)")
            #expect(try window.settle() == .nothing)
            try reader.beginPass()
            unlink(sandbox.path("other"))
        }
        #expect(try store.count() == 1)
    }

    /// For a moment it cannot be read. That is no reason to offer the owner to discard it.
    @Test func aMarkThatCanBeReadAgainIsNotUnfinishable() throws {
        let window = try StoreWindow(directory: sandbox.storeFolder), path = markPath
        let change = OwnerChange(Self.forgetAlpha, confirmedMs: 1)
        try change.bytes(as: .started).write(to: URL(fileURLWithPath: path))
        #expect(chmod(path, 0) == 0)
        Thread.detachNewThread { usleep(200_000); chmod(path, 0o600) }
        #expect(try window.settle() == .forget(change))
    }

    @Test func discardTakesOnlyWhatTheOwnerWasAskedAbout() throws {
        let window = try StoreWindow(directory: sandbox.storeFolder), path = URL(fileURLWithPath: markPath)
        #expect(throws: StoreWindowError.markChanged) { try window.askToDiscard() }
        try Data([1]).write(to: path)
        let asked = try window.askToDiscard()
        try Data([1, 2]).write(to: path, options: .atomic)
        #expect(throws: StoreWindowError.markChanged) { try window.discard(asked) }
        #expect(mark == Data([1, 2]))
        // One that can be finished has to be.
        let change = OwnerChange(Self.forgetAlpha, confirmedMs: 1)
        try change.bytes(as: .started).write(to: path, options: .atomic)
        #expect(throws: StoreWindowError.markChanged) { try window.discard(asked) }
        #expect(throws: StoreWindowError.markChanged) { try window.askToDiscard() }
        #expect(try window.settle() == .forget(change))
    }

    @Test func onlyTheWindowsFileCanChangeTheMark() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        var sites: Set<String> = []
        for target in ["RunirSources", "RunirSessionSearch", "runir-session-searchd", "RunirCompanion", "RunirTestRun", "RunirCaptureSource", "RunirReader", "runir-reader", "runir-reader-testrun"] {
            let urls = FileManager.default.enumerator(at: root.appendingPathComponent(target), includingPropertiesForKeys: nil)!
            for case let url as URL in urls where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                for match in source.matches(of: /"\.?owner-change"|\b(unlinkat|renameat)\s*\(/) {
                    sites.insert("\(url.lastPathComponent) \(match.0)")
                }
            }
        }
        // TestRunFolder only refuses a link there.
        #expect(sites.sorted() == ["OwnerChange.swift \"owner-change\"", "StoreWindow.swift \".owner-change\"",
                                  "StoreWindow.swift renameat(", "StoreWindow.swift unlinkat(", "TestRunFolder.swift \"owner-change\""])
        let window = try String(contentsOf: root.appendingPathComponent("RunirSources/StoreWindow.swift"), encoding: .utf8)
        let start = try #require(window.range(of: "\nprivate extension OwnerMark {"))
        #expect(!window[..<start.lowerBound].contains("unlinkat("))
    }

    @Test func aMarkSaysWhatItWasGiven() throws {
        let folder = Data("1/2".utf8)
        let kinds: [OwnerChange.Kind] = [
            .turn, Self.forgetAlpha, .forget(.init(.activity(.project("caf\u{E9} \"garden\"")))),
            .forget(.init(.activity(.timeMs(-5..<1_800_000_000_000)), captureFolder: folder)),
            .forget(.init(.captured(.everything, from: .min, through: 7), captureFolder: folder)),
            .forget(.init(.captured(.app("com.example.orchard"), from: 1, through: 7), captureFolder: folder)),
            .forget(.init(.captured(.site("orchard.example"), from: 1, through: .max), captureFolder: folder))
        ]
        for kind in kinds {
            let change = OwnerChange(kind, confirmedMs: 1_800_000_000_123)
            #expect(try OwnerChange.read(change.bytes) == (change, .pending))
        }
        #expect(OwnerChange(.turn, confirmedMs: 1).id != OwnerChange(.turn, confirmedMs: 1).id)
    }

    // MARK: The turn itself

    @Test func aTurnKeepsTheGateAcrossSuspensionsAndThreads() async throws {
        let folder = sandbox.storeFolder, peer = try Peer(folder), window = try StoreWindow(directory: folder)
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [ClaudeFixture.user("garden", uuid: "new")])
        let adapter = ClaudeCodeAdapter(root: sandbox.claudeRoot)
        async let child: Void = Self.run(folder, "probe")
        @Sendable func isHeld() throws -> Bool { try peer.send(); return try peer.receive() == 1 }
        #expect(try !isHeld())
        let removed = try await window.turn(Self.forgetAlpha, confirmedMs: 1) { store in
            #expect(try isHeld())
            // Its commits reach the disk before the mark goes.
            #expect(try store.locked { try ["synchronous", "fullfsync", "checkpoint_fullfsync"].map { try store.database.integer("PRAGMA \($0)") } } == [2, 1, 1])
            // In the order of today's Forget: a whole pass, attribution, the removal, a second pass.
            try await store.ingestSessions([adapter])
            #expect(try isHeld())
            try await Task.detached { _ = try ProjectResolver.attribute(in: store) }.value
            #expect(try isHeld())
            await MainActor.run {}
            let result = try await Task.detached { try store.forget(.source("claude-code")) }.value
            #expect(result.erased)
            try await Task.sleep(for: .milliseconds(20))
            #expect(try isHeld())
            // Another opening of this process does not let go of it either.
            try await store.ingestSessions([adapter])
            #expect(try isHeld())
            return result.removed
        }
        #expect(removed == 1)
        #expect(try !isHeld())
        try peer.send(0)
        await child
        #expect(try sandbox.store().count() == 0)
    }

    @Test func theMarkGoesBeforeTheGate() async throws {
        let window = try StoreWindow(directory: sandbox.storeFolder), path = writer(), marked = markPath
        let seen = Box<[String]>([])
        try await StoreWindow.$onStep.withValue({ step in
            #expect(pthread_main_np() == 0)
            guard [.open, .work, .remove, .letGo].contains(step) else { return }
            let isHeld = try WriterGateTests.held(path)
            seen.change { $0.append("\(step): \(access(marked, F_OK) == 0 ? "mark" : "no mark"), \(isHeld ? "gate" : "no gate")") }
        }) {
            try await window.turn(.turn, confirmedMs: 1) { _ in }
        }
        #expect(seen.value == ["open: mark, no gate", "work: mark, gate", "remove: mark, gate", "letGo: no mark, gate"])
        #expect(try !WriterGateTests.held(path))
    }

    @Test(arguments: [false, true]) func cancellingTheWaitTakesTheMarkAwayAndChangesNothing(opening: Bool) async throws {
        let folder = sandbox.storeFolder, store = try sandbox.store(), peer = try Peer(folder)
        try store.ingest([record("old")])
        let window = try StoreWindow(directory: folder)
        async let child: Void = Self.run(folder, opening ? "holdOpening" : "hold")
        let pid = try peer.receive()
        do {
            defer { kill(pid, SIGKILL) }
            try WriterGateTests.stop(pid)
            let waits = AsyncStream<Void>.makeStream(), path = markPath
            let turn = Task { @MainActor in
                try await StoreLock.$onContention.withValue({ if !opening { waits.continuation.yield() } }) {
                    try await StoreWindow.$onStep.withValue({ if opening, $0 == .open { waits.continuation.yield() } }) {
                        try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ in Issue.record("the work ran") }
                    }
                }
            }
            var events = waits.stream.makeAsyncIterator()
            await events.next()
            // The main actor is free while the turn waits, and the mark is down.
            await MainActor.run { #expect(access(path, F_OK) == 0) }
            turn.cancel()
            await #expect(throws: CancellationError.self) { try await turn.value }
            #expect(try WriterGateTests.held(opening ? folder.path : writer()), "the holder is gone, so this shows nothing")
            #expect(mark == nil)
            #expect(try store.count() == 1)
        }
        await child
        // The holder is gone and the same window can go on.
        try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ = try $0.forget(.source("alpha")) }
        #expect(try store.count() == 0)
    }

    @Test func cancellingALaterWaitKeepsTheMarkOfAForgetThatWasBegun() async throws {
        let folder = sandbox.storeFolder, peer = try Peer(folder), window = try StoreWindow(directory: folder)
        _ = try sandbox.store()
        let change = OwnerChange(Self.forgetAlpha, confirmedMs: 1)
        try change.bytes(as: .started).write(to: URL(fileURLWithPath: markPath))
        async let child: Void = Self.run(folder, "hold")
        let pid = try peer.receive()
        let waits = AsyncStream<Void>.makeStream()
        let turn = Task {
            try await StoreLock.$onContention.withValue({ waits.continuation.yield() }) {
                try await window.turn(finishing: change) { _ in Issue.record("the work ran") }
            }
        }
        var events = waits.stream.makeAsyncIterator()
        await events.next()
        turn.cancel()
        await #expect(throws: CancellationError.self) { try await turn.value }
        #expect(try window.settle() == .forget(change))
        kill(pid, SIGKILL)
        await child
    }

    @Test func onceBegunTheWorkIsCarriedThrough() async throws {
        let window = try StoreWindow(directory: sandbox.storeFolder)
        let (started, start) = AsyncStream.makeStream(of: Void.self), (goOn, go) = AsyncStream.makeStream(of: Void.self)
        let turn = Task {
            try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ in
                start.yield()
                for await _ in goOn { break }
                return Task.isCancelled
            }
        }
        for await _ in started { break }
        turn.cancel()
        // One change at a time, and no look at the marks that would take this one for left behind.
        await #expect(throws: StoreWindowError.inTurn) { try await window.turn(.turn, confirmedMs: 1) { _ in } }
        #expect(throws: StoreWindowError.inTurn) { try window.settle() }
        #expect(mark != nil)
        go.yield()
        #expect(try await turn.value == false)
        #expect(mark == nil)
    }

    @Test func workThatThrowsKeepsTheMarkOnlyOfAForget() async throws {
        let window = try StoreWindow(directory: sandbox.storeFolder)
        await #expect(throws: Stop.self) { try await window.turn(.turn, confirmedMs: 1) { _ in throw Stop() } }
        #expect(mark == nil)
        await #expect(throws: Stop.self) { try await window.turn(Self.forgetAlpha, confirmedMs: 9) { _ in throw Stop() } }
        #expect(try !WriterGateTests.held(writer()))
        guard case .forget(let change) = try window.settle() else { Issue.record("the mark is gone"); return }
        await #expect(throws: StoreWindowError.unfinishedForget) { try await window.turn(.turn, confirmedMs: 1) { _ in } }
        await #expect(throws: StoreWindowError.markChanged) {
            try await window.turn(finishing: OwnerChange(Self.forgetAlpha, confirmedMs: 9)) { _ in }
        }
        try await window.turn(finishing: change) { _ in }
        #expect(try window.settle() == .nothing)
    }

    @Test func aMarkThatWillNotGoIsRemovedLater() async throws {
        let window = try StoreWindow(directory: sandbox.storeFolder)
        let value = try await StoreWindow.$onStep.withValue({ if $0 == .remove { throw POSIXError(.EIO) } }) {
            try await window.turn(Self.forgetAlpha, confirmedMs: 1) { _ in 7 }
        }
        #expect(value == 7)
        #expect(mark != nil)
        // It is not silent about it. The reader stands aside until the mark is gone.
        #expect(window.leftover == .mark)
        // This window knows that the Forget is done.
        #expect(try window.settle() == .nothing)
        #expect(mark == nil)
        #expect(window.leftover == nil)
    }

    @Test func oneWindowPerStore() async throws {
        let folder = sandbox.storeFolder
        var first: StoreWindow? = try StoreWindow(directory: folder)
        #expect(throws: StoreWindowError.alreadyOpen) { try StoreWindow(directory: folder, patience: .zero) }
        // It takes no part in making the store: that is the reader's, or a turn's.
        #expect(access(sandbox.path("store/activity.sqlite"), F_OK) != 0)
        try await first?.turn(.turn, confirmedMs: 1) {
            let count = try $0.count()
            #expect(count == 0)
        }
        first = nil
        _ = try StoreWindow(directory: folder)
    }

    #if DEBUG
    @Test func openingAStoreInATurnStopsADebugBuild() async throws {
        _ = try sandbox.store()
        setenv("RUNIR_TURN_FOLDER", sandbox.storeFolder.path, 1)
        defer { unsetenv("RUNIR_TURN_FOLDER") }
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_TURN_FOLDER"]!)
            try await StoreWindow(directory: folder).turn(.turn, confirmedMs: 1) { _ in _ = try ActivityStore(directory: folder) }
        }
    }
    #endif
}
