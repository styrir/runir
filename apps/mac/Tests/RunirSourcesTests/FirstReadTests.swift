import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited)
struct FirstReadTests {
    @Test func byteOrderMarksPreserveClaudePromptFilteringAndText() throws {
        let files = try Sessions()
        let mark = "\u{FEFF}"
        try files.writeClaude([
            ClaudeFixture.user(mark + "<relay-note>status</relay-note>", uuid: "notice"),
            ClaudeFixture.user(mark + "hello there", uuid: "plain"),
            ClaudeFixture.user("internal", uuid: "metadata", extra: [mark + "isMeta": true]),
            ClaudeFixture.user("a" + mark + "b", uuid: "embedded")
        ])
        let adapter = files.claude
        let input = try #require(try adapter.inputs().first)
        let original = try JSONObject.$foundationOnly.withValue(true) { try adapter.read(input, after: nil) }
        let current = try adapter.read(input, after: nil)
        #expect(current.records.map(\.text) == ["hello there", "a" + mark + "b"])
        #expect(current.records == original.records)
        #expect(current.skipped == original.skipped && current.failed == original.failed)
    }

    @Test func sameRecordsCursorsAndSearchAsFoundation() async throws {
        let files = try Sessions()
        let prompt = ClaudeFixture.user("first needle", uuid: "a")
        let script = ClaudeFixture.user("automated", uuid: "b", entrypoint: "sdk-cli")
        let path = try files.writeClaude([prompt, script])
        try files.writeClaude([prompt], "-work-alpha/copy.jsonl")
        var codex = CodexFile()
        codex.header(id: "test")
        codex.owner("second needle", at: 4)
        codex.agent("answer", at: 5)
        try files.writeCodex(codex)
        let message = Pi.user("p", "third needle", at: base)
        let odd = [#""\\\"\t\n\uD83D\uDE03""#, #""\ud800""#, #""\udfff""#, "1e400", String(repeating: "9", count: 400),
                   "truex", "[1,]", #"{"x":false,"x":3}"#, #""\q""#, "[[null]", "01", "1.", "1e-", "1e+2",
                   String(repeating: "[", count: 520) + "0" + String(repeating: "]", count: 520)]
        try files.writePi([Pi.header("p"), message, Pi.assistant("r", text: "quote \"🌙\"", tools: [("c", "test")],
                                                                at: base, written: base + 1)]
            + odd.enumerated().map { index, value in
                #"{"ignored":\#(value),\#(Pi.user("odd\(index)", "odd", at: base).dropFirst())"#
            })
        try files.writePi([Pi.header("nested"), #"{"type":"message","id":"nested","message":{"role":"bad","role":"user","timestamp":34,"content":"odd"}}"#], session: "nested")
        try files.writePi([Pi.header("duplicates"), #"{"type":"bad","type":"message","id":"double","message":{"role":"user","timestamp":33,"content":"odd"}}"#], session: "duplicates")
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try out.seekToEnd()
        try out.write(contentsOf: Data(#"{"unused":""#.utf8) + Data([0xff]) + Data("\"}\n{\"type\":\"user\"".utf8))
        try out.close()
        let adapters: [any SessionAdapter] = [files.pi, files.codex, files.claude]
        let original = try ActivityStore(directory: files.sandbox.root.appendingPathComponent("reference"))
        let reports = try await files.store.ingestSessions(adapters)
        for adapter in adapters {
            let old = try JSONObject.$foundationOnly.withValue(true) { try original.ingest(from: adapter) }
            let new = try #require(reports[adapter.source])
            #expect(old.failed == new.failed && old.skipped == new.skipped && old.unsupported == new.unsupported)
        }
        try compare(original, files.store, adapters)
        let serial = try ActivityStore(directory: files.sandbox.root.appendingPathComponent("serial"))
        try await serial.ingestSessions(adapters.reversed(), readers: 1)
        try compare(original, serial, adapters)
        let repeated = try await files.store.ingestSessions(adapters)
        #expect(repeated.values.allSatisfy { $0 == IngestReport() })
        try compare(original, files.store, adapters)
        #expect(try files.store.search("needle").count == 3)
        #expect(try files.store.search("automated").allSatisfy { $0.kind != .ownerTurn })
    }

    @Test func interruptionAndForgetBetweenGroupsPreserveOnlySurvivingItems() async throws {
        let files = try Sessions()
        let fresh = try files.writePi([Pi.header("p"), Pi.user("a", "fresh", at: base)])
        let older = try files.writeClaude([ClaudeFixture.user("earlier", uuid: "c")])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: older)
        let store = files.store
        let adapters: [any SessionAdapter] = [files.claude, files.pi]
        let task = Task {
            try await store.ingestSessions(adapters, readers: 1) { count, _, _ in
                if count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try store.cursor(of: "pi", inputID: fresh) != nil)
        #expect(try store.cursor(of: "claude-code", inputID: older) == nil)
        try await store.ingestSessions(adapters)
        let reference = try ActivityStore(directory: files.sandbox.root.appendingPathComponent("reference"))
        for adapter in adapters { try reference.ingest(from: adapter) }
        try compare(reference, store, adapters)

        try store.resetCursors(of: "claude-code")
        try await store.ingestSessions(adapters, readers: 1) { count, _, _ in
            if count == 1 {
                #expect(throws: Never.self) { try store.forget(.source("claude-code")) }
            }
        }
        try await store.ingestSessions(adapters)
        #expect(try store.search("earlier").isEmpty)
        #expect(try store.count() == 1)
    }

    /// Reproducible fallback for a checkout without the investigation corpus.
    /// Each file has 100 records and about 2.4 MB of mostly unused tool data.
    /// Generate once with RUNIR_FIRST_READ=prepare-small or prepare-large in
    /// release mode. Never overwrite an existing corpus.
    private func prepare(_ root: URL, files: Int) throws {
        let manager = FileManager.default
        try #require(!manager.fileExists(atPath: root.path))
        let payload = String(repeating: "sample output ", count: 1_680)
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        for file in 0..<files {
            let source = ["claude", "codex", "pi"][file % 3]
            let folder = root.appendingPathComponent("\(source)/example")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent("s\(file).jsonl")
            let end = Date(timeIntervalSince1970: 1_797_422_400 - Double(file * 2_880))
            var data = Data()
            for index in 0..<100 {
                let id = "item-\(file)-\(index)"
                let time = end.addingTimeInterval(Double(index - 100)).formatted(format)
                let message: String
                switch source {
                case "claude":
                    message = #""type":"user","uuid":"\#(id)","sessionId":"s\#(file)","message":{"role":"user","content":"needle \#(id)"}"#
                case "codex":
                    message = #""type":"response_item","payload":{"type":"function_call","call_id":"\#(id)","name":"sample"}"#
                default:
                    message = #""type":"message","id":"\#(id)","message":{"role":"user","content":"answer \#(id)"}"#
                }
                data.append(contentsOf: #"{"timestamp":"\#(time)",\#(message),"ignored":{"output":"\#(payload)","flags":[true,false,null]}}"#.utf8)
                data.append(10)
            }
            try data.write(to: path, options: .withoutOverwriting)
            try manager.setAttributes([.modificationDate: end], ofItemAtPath: path.path)
        }
    }

    /// Opt in with RUNIR_FIRST_READ=small or large. The invented corpus and
    /// the reference store from the original reader live outside the checkout's
    /// tracked files. Time the read separately from verification and attribution.
    @Test func timedFirstRead() async throws {
        guard let mode = ProcessInfo.processInfo.environment["RUNIR_FIRST_READ"] else { return }
        let size = String(mode.dropFirst(mode.hasPrefix("prepare-") ? 8 : 0))
        guard ["small", "large"].contains(size) else { return }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        root.appendPathComponent(".styrir/runs/fast/" + size)
        let adapters: [any SessionAdapter] = [
            ClaudeCodeAdapter(root: root.appendingPathComponent("claude")),
            CodexSessionAdapter(root: root.appendingPathComponent("codex")),
            PiSessionAdapter(sessionsFolder: root.appendingPathComponent("pi"))
        ]
        let preparing = mode != size
        if preparing { try prepare(root, files: size == "small" ? 1900 : 5000) }
        let original = try ActivityStore(directory: root.appendingPathComponent("original"))
        if preparing {
            try JSONObject.$foundationOnly.withValue(true) {
                for adapter in adapters { try original.ingest(from: adapter) }
            }
            #expect(try original.count() == (size == "small" ? 190_000 : 500_000))
            return
        }
        let count = try original.count()
        try #require(count >= (size == "small" ? 180_000 : 480_000))
        let sandbox = try Sandbox()
        let store = try sandbox.store()
        let start = ContinuousClock.now
        let marks = Milestones()
        let reports = try await store.ingestSessions(adapters) { _, _, next in
            await marks.reached(next, since: start)
        }
        print("FIRST READ \(count) records in \(ContinuousClock.now - start)")
        #expect(reports.values.allSatisfy { $0.failedInputs.isEmpty && $0.failed == 0 })
        try compare(original, store, adapters)
        let repeatRead = try await store.ingestSessions(adapters)
        #expect(repeatRead.values.allSatisfy { $0 == IngestReport() })
        #expect(try store.count() == count)
    }

    private actor Milestones {
        // The generator ends at noon UTC on 16 December. The two-week mark
        // measures the volume of the real week (about one GB).
        var days = [1, 7, 14]
        func reached(_ next: Date?, since start: ContinuousClock.Instant) {
            while let day = days.first, (next ?? .distantPast).timeIntervalSince1970 < 1_797_422_400 - Double(day * 86_400) {
                print("FIRST READ \(day) days in \(ContinuousClock.now - start)")
                days.removeFirst()
            }
        }
    }

    private func compare(_ old: ActivityStore, _ new: ActivityStore, _ adapters: [any SessionAdapter]) throws {
        let expected = try old.records(), actual = try new.records()
        try #require(expected.count == actual.count)
        for (a, b) in zip(expected, actual) where a != b || a.id != b.id {
            Issue.record("Different record for \(a.id)")
            break
        }
        for adapter in adapters {
            for file in try adapter.inputs() {
                let cursor = try old.cursor(of: adapter.source, inputID: file.id)
                #expect(try new.cursor(of: adapter.source, inputID: file.id) == cursor)
            }
        }
        for word in ["needle", "odd", "answer", "ka", "wexmi sarpel"] {
            #expect(try old.search(word).map(\.id) == new.search(word).map(\.id))
        }
    }
}
