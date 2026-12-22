import Foundation
@testable import MinniCore
import RunirCaptureSource
import RunirSources
import Testing
import TestSupport

/// Timings on 150,000 invented events of 60 apps, about 1 KB each, while another
/// process keeps writing and emptying its log. Off by default, because it
/// measures and does not judge. From apps/mac:
/// RUNIR_BENCHMARK=1 swift test --disable-sandbox -c release -Xswiftc -enable-testing --filter CaptureBenchmark
@Suite(.limited, .enabled(if: ProcessInfo.processInfo.environment["RUNIR_BENCHMARK"] == "1"))
struct CaptureBenchmark {
    @Test func oneHundredAndFiftyThousandEvents() throws {
        let sandbox = try CaptureSandbox()
        let apps = (0..<60).map { "example.app\($0)" }
        func settings(_ change: (inout MinniConfig) -> Void = { _ in }) throws {
            var config = MinniConfig(areasRoot: "/invented/protected", obsidianVaultRoots: ["/invented/vault"], appDecisions: [:])
            for app in apps { config.setDecision(bundleID: app, name: app, .allow, source: .settings, now: 1) }
            change(&config)
            try sandbox.configure(config)
        }
        try settings()
        sandbox.quit()
        do {
            let agent = try OtherProcess(database: sandbox.database)
            try agent.run("CREATE TEMP TABLE word(n); WITH RECURSIVE c(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM c LIMIT 160) INSERT INTO word SELECT n FROM c")
            // Each app stays in a window for 20 events and at an address for 40.
            try agent.run("""
                WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM c LIMIT 150000)
                INSERT INTO events SELECT printf('%08x-0000-4000-8000-%012x', i*2654435761 % 4294967296, i), i*1000, 'App',
                    'example.app'||(i%60), 'Window '||(i/1200), 'https://site'||(i/2400)||'.example/page', 'ocr',
                    (SELECT group_concat('w'||((i*31+n*7919) % 20000), ' ') FROM word), 'hash'||i, 'minni',
                    iif(i%20=0, '["keyframe"]', '["delta"]'), i FROM c
                """)
        }

        func measure(_ name: String, expecting: (IngestReport) -> Bool) throws {
            let writer = try Writer(sandbox.database)
            let start = ContinuousClock.now
            let report = try sandbox.activity.ingest(from: sandbox.adapter)
            let time = ContinuousClock.now - start
            print("""
                BENCH \(name): \(time / .milliseconds(1)) ms; inserted \(report.inserted) unchanged \(report.unchanged) \
                removed \(report.removed) refused inputs \(report.failedInputs.count) deletion check failed \(report.deletionCheckFailed); \
                \(writer.stop())
                """)
            #expect(expecting(report) && !report.deletionCheckFailed && report.failedInputs.isEmpty)
            // Without writes during the ingest this says nothing about overlap.
            #expect(writer.writes >= 10)
        }
        try measure("first ingest") { $0.inserted >= 150_000 }
        try measure("nothing new but the writer's") { $0.unchanged == 0 && $0.removed == 0 }
        try settings { $0.setDecision(bundleID: "example.app7", name: "", .deny, source: .settings, now: 2) }
        try measure("one app denied") { $0.removed == 0 && $0.unchanged == 0 }
        try settings()
        try measure("that app allowed again") { $0.inserted == 0 && $0.unchanged == 2_500 }
        try settings { $0.excludedDomains.append("site7.example") }
        try measure("one site blocked") { $0.removed == 0 && $0.unchanged == 147_600 }
        try OtherProcess(database: sandbox.database).run("DELETE FROM events WHERE ts_ms<1500000")
        try measure("the oldest 1 % purged") { $0.removed == 1_500 }
    }

    /// The capture agent at its busiest: an insert and a checkpoint over and over.
    private final class Writer: @unchecked Sendable {
        private let lock = NSLock()
        private var isStopped = false
        private var inserts: [Duration] = [], checkpoints: [Duration] = []
        private var busy = 0
        private let done = DispatchSemaphore(value: 0)

        init(_ database: URL) throws {
            let agent = try OtherProcess(database: database)
            Thread.detachNewThread { [self] in
                defer { agent.quit(); done.signal() }
                while !lock.withLock({ isStopped }) {
                    let start = ContinuousClock.now
                    guard (try? agent.insert(UUID().uuidString)) != nil else { return }
                    let middle = ContinuousClock.now
                    let held = (try? agent.run("PRAGMA wal_checkpoint(TRUNCATE)"))?.hasPrefix("1|") ?? true
                    lock.withLock {
                        inserts.append(middle - start)
                        checkpoints.append(ContinuousClock.now - middle)
                        busy += held ? 1 : 0
                    }
                    usleep(20_000)
                }
            }
        }
        var writes: Int { lock.withLock { inserts.count } }
        func stop() -> String {
            lock.withLock { isStopped = true }
            done.wait()
            func longest(_ times: [Duration]) -> Double { (times.max() ?? .zero) / .milliseconds(1) }
            return "writer: \(inserts.count) inserts, longest \(longest(inserts)) ms; checkpoints held up \(busy), longest \(longest(checkpoints)) ms"
        }
    }
}
