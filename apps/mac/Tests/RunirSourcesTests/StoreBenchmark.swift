import Foundation
import Testing
import TestSupport
@testable import RunirSources

/// Timings on invented records. Off by default, because it measures and
/// does not judge. From apps/mac:
/// RUNIR_BENCHMARK=1 swift test --disable-sandbox -c release -Xswiftc -enable-testing --filter StoreBenchmark
@Suite(.limited, .enabled(if: ProcessInfo.processInfo.environment["RUNIR_BENCHMARK"] == "1"))
struct StoreBenchmark {
    @Test func oneHundredThousandRecords() throws {
        let sandbox = try Sandbox()
        let store = try sandbox.store()
        func make(_ range: Range<Int>) throws -> [ActivityRecord] {
            try range.map { index in
                // About 270 characters; "common" is in every one.
                let words = (0..<33).map { "w\((index &* 31 &+ $0 &* 7919) % 20_000)" }
                return try ActivityRecord(
                    source: index % 2 == 0 ? "alpha" : "beta", sourceReference: "session-\(index / 500)/item-\(index)",
                    sessionID: "session-\(index / 500)", kind: .agentTurn, startMs: Int64(index) * 6000,
                    workingFolder: "/work/\(index % 50)", text: "common " + words.joined(separator: " "))
            }
        }
        func time(_ name: String, _ work: () throws -> Void) rethrows {
            let start = ContinuousClock.now
            try work()
            print("BENCH \(name): \((ContinuousClock.now - start) / .milliseconds(1)) ms")
        }
        for start in stride(from: 0, to: 90_000, by: 10_000) { try store.ingest(try make(start..<start + 10_000)) }
        let last = try make(90_000..<100_000)
        try time("build 10,000 records in memory") { _ = try make(90_000..<100_000) }
        try time("insert 10,000") { try #expect(store.ingest(last).inserted == 10_000) }
        try time("replay 10,000 unchanged") { try #expect(store.ingest(last).unchanged == 10_000) }
        let lastDay = ActivityFilter(timeMs: 513_600_000..<600_000_000)
        try time("count the last day") { try #expect(store.count(matching: lastDay) == 14_400) }
        try time("read the last day") { try #expect(store.records(matching: lastDay).count == 14_400) }
        try time("read ten minutes at the end") { _ = try store.records(matching: ActivityFilter(timeMs: 599_400_000..<600_000_000)) }
        try time("read ten minutes at the end, one source") {
            _ = try store.records(matching: ActivityFilter(timeMs: 599_400_000..<600_000_000, sources: ["alpha"]))
        }
        try time("read ten minutes at the end, no project yet") {
            _ = try store.records(matching: ActivityFilter(timeMs: 599_400_000..<600_000_000, project: .unattributed))
        }
        try time("search a word in every record, limit 100") { try #expect(store.search("common").count == 100) }
        try time("search a rarer word") { _ = try store.search("w4242") }

        // How long a screen waits for a small read while Forget runs.
        let waited = Waited()
        let done = DispatchSemaphore(value: 0)
        let finished = Finished()
        Thread.detachNewThread {
            while !finished.isSet {
                let start = ContinuousClock.now
                _ = try? store.records(matching: ActivityFilter(timeMs: 300_000_000..<300_060_000))
                waited.note(ContinuousClock.now - start)
                usleep(2000)
            }
            done.signal()
        }
        try time("forget one record") { try #expect(store.forget(.timeMs(60_000..<60_001)).removed == 1) }
        finished.set()
        done.wait()
        print("BENCH longest small read during that forget: \(waited.longest / .milliseconds(1)) ms")
        try time("forget half") { try #expect(store.forget(.source("beta")).removed == 50_000) }
    }

    /// How long a Forget takes and how long it keeps writers out, by how much of the store goes. One writer uses the
    /// same store, one a connection of its own, as another process would. 500,000 records need more than the usual
    /// limit for one test: RUNIR_TEST_LIMIT_SECONDS=1200, and some 2 GB of disk. RUNIR_BENCHMARK_WORDS is how many
    /// words a record has, 33 if not given, which makes about 220 characters.
    @Test(arguments: [150_000, 500_000]) func forgetInALargeStore(_ count: Int) throws {
        let sandbox = try Sandbox()
        let words = Int(ProcessInfo.processInfo.environment["RUNIR_BENCHMARK_WORDS"] ?? "") ?? 33
        do {
            let store = try sandbox.store()
            for start in stride(from: 0, to: count, by: 10_000) {
                try autoreleasepool {
                    _ = try store.ingest((start..<start + 10_000).map { index in
                        let words = (0..<words).map { "w\((index &* 31 &+ $0 &* 7919) % 20_000)" }
                        let source = switch index % 100 { case 0: "one"; case 1..<13: "eighth"; case 13..<60: "half"; default: "forty" }
                        return try ActivityRecord(
                            source: SourceID(rawValue: source), sourceReference: "session-\(index / 500)/item-\(index)",
                            sessionID: "session-\(index / 500)", kind: .agentTurn, startMs: Int64(index) * 6000,
                            workingFolder: "/work/\(index % 50)", text: "common " + words.joined(separator: " "))
                    })
                }
            }
            #expect(store.mergeLog(patience: 60))
            print("BENCH \(count) records: \(try LargeForgetTests.size(store) / 1_000_000) MB")
        }
        for (name, source) in [("1 percent", "one"), ("12 percent", "eighth"), ("40 percent", "forty"), ("everything", nil)] as [(String, SourceID?)] {
            let folder = sandbox.root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: sandbox.storeFolder, to: folder)
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try ActivityStore(directory: folder)
            let other = try SQLiteConnection(path: store.file.path, access: .readWrite, busyTimeoutMs: 60_000)
            let finished = Finished(), done = DispatchSemaphore(value: 0), inside = Waited(), outside = Waited()
            func write(_ waited: Waited, _ work: @escaping @Sendable () throws -> Void) {
                Thread.detachNewThread {
                    while !finished.isSet {
                        let start = ContinuousClock.now
                        #expect(throws: Never.self) { try work() }
                        waited.note(ContinuousClock.now - start)
                        usleep(1000)
                    }
                    done.signal()
                }
            }
            nonisolated(unsafe) let connection = other
            write(inside) { try store.resetCursors(of: "bench") }
            write(outside) {
                try store.locked { try connection.transaction { _ = try connection.run("DELETE FROM cursors WHERE source='bench'") } }
            }
            let start = ContinuousClock.now
            let scope = source.map { ForgetScope.source($0) } ?? .timeMs(0..<Int64.max)
            let result = try store.forget(scope)
            let took = (ContinuousClock.now - start) / .milliseconds(1)
            finished.set()
            done.wait(); done.wait()
            print("BENCH \(count) records, forget \(name): \(result) in \(Int(took)) ms;",
                  "longest wait of a writer: same store \(Int(inside.longest / .milliseconds(1))) ms, another connection \(Int(outside.longest / .milliseconds(1))) ms")
        }
    }

    final class Waited: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Duration.zero
        func note(_ duration: Duration) { lock.withLock { value = max(value, duration) } }
        var longest: Duration { lock.withLock { value } }
    }
    final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }
}
