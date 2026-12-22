import CSQLite
import Foundation
import MinniCore
import RunirSources
import Testing
import TestSupport
@testable import RunirCompanion

/// The interface stays usable while a large Forget runs, with every screen's model live.
@Suite(.limited) struct MainThreadTests {
    /// Beats every 5 ms on one thread and notes when.
    final class Heartbeat: @unchecked Sendable {
        private let lock = NSLock()
        private var times: [ContinuousClock.Instant] = []
        func beat() { lock.withLock { times.append(.now) } }
        var all: [ContinuousClock.Instant] { lock.withLock { times } }
    }

    /// Half a gigabyte, of which `going` rows go. The words are long, because indexing many short ones takes minutes.
    static func makeStore(_ folder: URL, staying: Int, going: Int, bytes: Int) throws {
        let config = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: [], areasRoot: nil, ownerEmails: [], obsidianVaultRoots: [], appDecisions: [:])
        try JSONEncoder().encode(config).write(to: folder.appendingPathComponent("config.json"))
        _ = try EventStore(directory: folder)
        var db: OpaquePointer?
        guard sqlite3_open(folder.appendingPathComponent("minni.sqlite").path, &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        let word = String(repeating: "invented", count: 12), now = Clock.milliseconds()
        guard sqlite3_exec(db, """
            PRAGMA synchronous=OFF;
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<\(staying + going))
            INSERT INTO events SELECT 'e'||i, \(now)-i*20, iif(i<=\(staying),'Other','Target App'), iif(i<=\(staying),'dev.example.other','dev.example.target'), 'Window '||(i%50),
              'https://'||iif(i<=\(staying),'other','target')||'.example/p'||i, 'ax', 'invented page '||i||replace(hex(zeroblob(\(bytes / 97)+i%5)),'00',' \(word)'), 'h'||i, 'minni', '[]', \(now)-i*20 FROM n;
            PRAGMA wal_checkpoint(TRUNCATE)
            """, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    @Test func theMainThreadIsNeverHeldDuringALargeForget() async throws {
        let folder = removedAfterTest(FileManager.default.temporaryDirectory.appendingPathComponent("main-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("capture"), withIntermediateDirectories: true)
        try Self.makeStore(folder.appendingPathComponent("capture"), staying: 50, going: 110_000, bytes: 4_500)
        let size = try FileManager.default.attributesOfItem(atPath: folder.path + "/capture/minni.sqlite")[.size] as? Int ?? 0
        #expect(size > 500_000_000)
        setenv("RUNIR_TEST_MAIN_THREAD", folder.path, 1)
        defer { unsetenv("RUNIR_TEST_MAIN_THREAD") }
        // In a process of its own: other tests use this one's main thread.
        await #expect(processExitsWith: .success) { try await MainThreadTests.forgetWhileTheMainThreadBeats() }
        print((try? String(contentsOf: folder.appendingPathComponent("result"), encoding: .utf8)) ?? "no result")
    }

    @MainActor static func forgetWhileTheMainThreadBeats() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RUNIR_TEST_MAIN_THREAD"]!)
        let capture = folder.appendingPathComponent("capture"), settings = CaptureSettings(directory: capture)
        try settings.setDecision(bundleID: "dev.example.other", name: "Other", .allow)
        let store = try ActivityStore(directory: folder.appendingPathComponent("activity"))
        let coordinator = IngestCoordinator(store: store, adapters: [], capture: settings)
        await coordinator.run()
        let screen = CaptureModel(settings: settings), recollection = RecollectionModel(ingest: coordinator)
        let connections = ConnectionsModel(source: ConnectionsSource(directory: capture))
        screen.coordinator = coordinator
        // From here on a store call on the main thread fails at once, whether or not it would have had to wait.
        MainThreadRule.refuse(for: capture)
        try #require(try store.count(matching: ActivityFilter(sources: ["capture"])) == 50)

        let main = Heartbeat(), other = Heartbeat()
        nonisolated(unsafe) var isOver = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .nanoseconds(0))
        timer.setEventHandler { main.beat() }
        timer.resume()
        let witness = Thread { while !isOver { other.beat(); usleep(5_000) } }
        witness.qualityOfService = .userInteractive
        witness.start()

        let start = ContinuousClock.now
        let forget = Task { try await coordinator.forget(ForgetRequest(target: .app("dev.example.target"), start: 0, end: .max)) }
        var hidden: Duration = .zero, wasHidden: ContinuousClock.Instant?, isDone = false
        Task { _ = try? await forget.value; isDone = true }
        while !isDone {
            // What the open windows do meanwhile.
            await screen.reload()
            await connections.reload()
            recollection.words = "invented"
            await recollection.run()
            if coordinator.finishingCapture { wasHidden = wasHidden ?? .now } else if let since = wasHidden { hidden = max(hidden, .now - since); wasHidden = nil }
            try await Task.sleep(for: .milliseconds(50))
        }
        let result = try await forget.value, took = ContinuousClock.now - start
        isOver = true
        timer.cancel()

        // A gap counts if this thread was held, and not if the whole Mac was too busy to run either.
        let witnessed = other.all
        var longest: Duration = .zero, held: [Duration] = []
        for (a, b) in zip(main.all, main.all.dropFirst()) {
            longest = max(longest, b - a)
            if b - a > .milliseconds(100), witnessed.count(where: { $0 > a && $0 < b }) > 4 { held.append(b - a) }
        }
        try "MEASURED Forget of 110,000 rows: \(took), hidden \(hidden), longest main-thread gap \(longest) in \(main.all.count) beats, held \(held)\n"
            .write(to: folder.appendingPathComponent("result"), atomically: true, encoding: .utf8)
        #expect(result.removed == 110_000 && !result.pendingErasure)
        #expect(held.isEmpty, "the main thread was held for \(held)")
        #expect(MainThreadRule.violations.isEmpty, "on the main thread: \(MainThreadRule.violations)")
        #expect(main.all.count > 100)
    }
}
