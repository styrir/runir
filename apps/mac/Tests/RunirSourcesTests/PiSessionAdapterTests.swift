import CryptoKit
import Foundation
import Testing
import TestSupport
@testable import RunirSources

// Every session below is invented. Nothing here is copied from a real file.

let base: Int64 = 1_800_000_000_000

/// Builds lines in the shape Pi writes.
enum Pi {
    static func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    static func iso(_ ms: Int64) -> String {
        // Half a millisecond more, because the format cuts off what it cannot show.
        Date(timeIntervalSince1970: (Double(ms) + 0.5) / 1000).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func header(_ session: String, cwd: String? = "/work/alpha", at ms: Int64 = base) -> String {
        var object: [String: Any] = ["type": "session", "version": 3, "id": session, "timestamp": iso(ms)]
        object["cwd"] = cwd
        return json(object)
    }

    static func user(_ id: String, _ text: String, at ms: Int64, written: Int64? = nil) -> String {
        message(id, ["role": "user", "timestamp": ms, "content": [["type": "text", "text": text]]], written ?? ms)
    }

    /// An assistant turn created at `ms` and written at `written`. `tools` are (call id, tool name).
    static func assistant(
        _ id: String, text: String? = nil, thinking: String? = nil, tools: [(String, String)] = [],
        at ms: Int64, written: Int64
    ) -> String {
        var content: [[String: Any]] = []
        if let thinking { content.append(["type": "thinking", "thinking": thinking, "thinkingSignature": "sig"]) }
        if let text { content.append(["type": "text", "text": text]) }
        for (call, name) in tools {
            content.append(["type": "toolCall", "id": call, "name": name, "arguments": ["command": "SECRETARGUMENT"]])
        }
        return message(id, [
            "role": "assistant", "timestamp": ms, "content": content, "model": "m", "stopReason": "stop", "durationMs": written - ms
        ], written)
    }

    static func toolResult(_ id: String, call: String, name: String, at ms: Int64) -> String {
        message(id, [
            "role": "toolResult", "timestamp": ms, "toolCallId": call, "toolName": name, "isError": false, "durationMs": 5,
            "content": [["type": "text", "text": "SECRETOUTPUT"]]
        ], ms)
    }

    static func message(_ id: String, _ message: [String: Any], _ written: Int64) -> String {
        json(["type": "message", "id": id, "parentId": NSNull(), "timestamp": iso(written), "message": message])
    }

    static func other(_ type: String, id: String = "o1", at ms: Int64 = base) -> String {
        json(["type": type, "id": id, "parentId": NSNull(), "timestamp": iso(ms), "note": "SECRETNOTE"])
    }
}

/// `<root>/<encoded folder>/<file>.jsonl`, built the way Pi lays them out.
struct PiFixture {
    let sandbox: Sandbox
    var sessionsFolder: URL { sandbox.root.appendingPathComponent("agent/sessions", isDirectory: true) }

    init(_ sandbox: Sandbox) { self.sandbox = sandbox }

    @discardableResult
    func write(_ lines: [String], session: String = "s1", folder: String = "--work-alpha--", terminated: Bool = true) throws -> String {
        let directory = sessionsFolder.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("2026-12-15T10-00-00-000Z_\(session).jsonl").path
        let text = lines.joined(separator: "\n") + (terminated ? "\n" : "")
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    func append(_ text: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    var adapter: PiSessionAdapter { PiSessionAdapter(sessionsFolder: sessionsFolder) }

    /// Every file under the sessions folder with a hash of its bytes and its modification time.
    func snapshot() throws -> [String: String] {
        var seen: [String: String] = [:]
        let walker = FileManager.default.enumerator(at: sessionsFolder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
        while let url = walker?.nextObject() as? URL {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true,
                  let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            let hash = SHA256.hash(data: (try? Data(contentsOf: url)) ?? Data()).map { String(format: "%02x", $0) }.joined()
            seen[url.path] = "\(hash) \(date.timeIntervalSince1970)"
        }
        return seen
    }
}

let aSession = [
    Pi.header("s1"),
    Pi.other("model_change", id: "m1"),
    Pi.user("u1", "please tidy the kitchen inventory", at: base + 1_000),
    Pi.assistant("a1", text: "Looking at the pantry now.", thinking: "SECRETTHINKING",
                 tools: [("call-1", "bash"), ("call-2", "read")], at: base + 2_000, written: base + 9_000),
    Pi.toolResult("t1", call: "call-1", name: "bash", at: base + 9_500),
    Pi.toolResult("t2", call: "call-2", name: "read", at: base + 9_600),
    Pi.assistant("a2", text: "The pantry holds three shelves.", at: base + 10_000, written: base + 12_000)
]

@Suite(.limited) struct PiSessionAdapterTests {
    let sandbox: Sandbox
    let store: ActivityStore
    let pi: PiFixture
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        pi = PiFixture(sandbox)
    }

    // MARK: What becomes a record

    @Test func ownerTurnsAgentTurnsAndToolCallsBecomeRecordsWithTimeSessionAndFolder() throws {
        let path = try pi.write(aSession)
        let report = try store.ingest(from: pi.adapter)
        // The header, model_change and two tool results are skipped.
        #expect(report.inserted == 5 && report.skipped == 4 && report.failed == 0 && report.failedInputs.isEmpty)

        // The two calls share a moment, so the store may list them in either order.
        let records = try store.records().sorted { ($0.startMs, $0.sourceReference) < ($1.startMs, $1.sourceReference) }
        #expect(records.map(\.kind) == [.ownerTurn, .agentTurn, .toolCall, .toolCall, .agentTurn])
        #expect(records.allSatisfy { $0.source == "pi" && $0.sessionID == "s1" && $0.workingFolder == "/work/alpha" })

        let owner = records[0]
        #expect(owner.sourceReference == "u1@\(base + 1_000)" && owner.text == "please tidy the kitchen inventory")
        #expect(owner.startMs == base + 1_000 && owner.endMs == base + 1_000)

        // A turn runs from its creation to the time its line was written.
        let agent = records[1]
        #expect(agent.sourceReference == "a1@\(base + 9_000)" && agent.text == "Looking at the pantry now.")
        #expect(agent.startMs == base + 2_000 && agent.endMs == base + 9_000)

        // A tool call is a moment at the end of its turn, with the tool's name and nothing else.
        #expect(records[2].sourceReference == "a1@\(base + 9_000)/call-1" && records[2].detail == "bash")
        #expect(records[3].sourceReference == "a1@\(base + 9_000)/call-2" && records[3].detail == "read")
        #expect(records[2...3].allSatisfy { $0.startMs == base + 9_000 && $0.endMs == base + 9_000 && $0.text.isEmpty })
        #expect(records[4].text == "The pantry holds three shelves.")

        // The original is the line itself.
        let firstLine = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        let offset = firstLine[0].utf8.count + 1 + firstLine[1].utf8.count + 1
        #expect(owner.original == .file(path: path, offset: Int64(offset)))
        #expect(records.allSatisfy { $0.branch == nil && $0.startedFrom == nil && $0.project == nil })
    }

    @Test func onlyWhatTheOwnerAndAgentSaidIsSearchable() throws {
        try pi.write(aSession + [Pi.other("custom_message", id: "c1"), Pi.other("compaction", id: "c2")])
        try store.ingest(from: pi.adapter)
        #expect(try store.search("pantry").count == 2)
        #expect(try store.search("kitchen").count == 1)
        for hidden in ["SECRETTHINKING", "SECRETARGUMENT", "SECRETOUTPUT", "SECRETNOTE", "bash"] {
            #expect(try store.search(hidden).isEmpty, "\(hidden) must not be indexed")
        }
        #expect(try store.records().allSatisfy { !$0.text.contains("SECRET") && !($0.detail ?? "").contains("SECRET") })
    }

    @Test func everyKnownNoiseLineIsSkippedAndCounted() throws {
        let noise = ["model_change", "thinking_level_change", "session_info", "custom_message", "custom", "compaction",
                     "usage", "context_edit", "something_pi_adds_later"].enumerated().map { Pi.other($1, id: "n\($0)") }
        let roles = ["toolResult", "system", "bashExecution"].enumerated().map { index, role in
            Pi.message("r\(index)", ["role": role, "timestamp": base, "content": "SECRETNOTE"], base)
        }
        try pi.write([Pi.header("s1")] + noise + roles)
        let report = try store.ingest(from: pi.adapter)
        // All but the type nobody knows yet, and the header.
        #expect(report.inserted == 0 && report.skipped == noise.count - 1 + roles.count + 1 && report.unsupported == 1 && report.failed == 0)
        #expect(try store.count() == 0)
    }

    @Test func aMissingFolderStaysMissingInsteadOfBeingGuessedFromTheDirectoryName() throws {
        try pi.write([Pi.header("s1", cwd: nil), Pi.user("u1", "hello there", at: base)], folder: "--some-encoded-folder--")
        try store.ingest(from: pi.adapter)
        #expect(try store.records().map(\.workingFolder) == [nil])
    }

    @Test func aFileWithoutAHeaderTakesItsSessionFromTheFileName() throws {
        try pi.write([Pi.user("u1", "hello there", at: base)], session: "orphan")
        try store.ingest(from: pi.adapter)
        let only = try #require(try store.records().first)
        #expect(only.sessionID == "orphan" && only.sourceReference == "u1@\(base)" && only.workingFolder == nil)
    }

    @Test func aLineWithoutAnIdUsesItsTimesAndTheSameEntryIdInTwoSessionsIsTwoRecords() throws {
        let anonymous = Pi.json([
            "type": "message", "timestamp": Pi.iso(base),
            "message": ["role": "user", "timestamp": base, "content": [["type": "text", "text": "no id here"]]]
        ])
        try pi.write([Pi.header("s1"), anonymous, Pi.user("same", "one", at: base + 1)], session: "s1")
        try pi.write([Pi.header("s2"), Pi.user("same", "two", at: base + 2)], session: "s2")
        try store.ingest(from: pi.adapter)
        let references = try Set(store.records().map(\.sourceReference))
        #expect(references == ["same@\(base + 1)", "same@\(base + 2)", "s1/~user@\(base).\(base)"])
    }

    // MARK: Guarantees

    @Test func reIngestingChangesNothing() throws {
        try pi.write(aSession)
        try pi.write([Pi.header("s2", cwd: "/work/beta"), Pi.user("u9", "second session", at: base + 5)], session: "s2", folder: "--work-beta--")
        let first = try store.ingest(from: pi.adapter)
        #expect(first.inserted == 6)
        let before = try store.records()
        #expect(try store.ingest(from: pi.adapter) == IngestReport())
        #expect(try store.records() == before)

        // Even with the saved cursors forgotten, reading again stores the same records.
        try store.resetCursors(of: "pi")
        let again = try store.ingest(from: pi.adapter)
        #expect(again.unchanged == 6 && again.inserted == 0 && again.updated == 0)
        #expect(try store.records() == before)
    }

    @Test func malformedLinesAreSkippedAndCountedAndTheRestIsRead() throws {
        try pi.write([
            Pi.header("s1"),
            "this is not json",
            "[1, 2, 3]",
            Pi.json(["id": "x1", "note": "an object without a type"]),
            Pi.json(["type": "message", "id": "m1", "timestamp": Pi.iso(base), "message": ["timestamp": base]]),
            Pi.json(["type": "message", "id": "m2", "message": ["role": "user", "content": [["type": "text", "text": "no time"]]]]),
            "   ",
            "",
            Pi.user("u1", "this one is fine", at: base + 1),
            "{\"type\":\"message\",\"id\":\"cut\",\"message\":{\"role\":\"us"
        ])
        let report = try store.ingest(from: pi.adapter)
        #expect(report.failed == 6 && report.inserted == 1 && report.skipped == 3 && report.failedInputs.isEmpty)
        #expect(try store.records().map(\.text) == ["this one is fine"])
        #expect(try store.ingest(from: pi.adapter) == IngestReport())
    }

    @Test func aTurnWithOddlyShapedBlocksStillCountsAndKeepsItsText() throws {
        let odd = Pi.json([
            "type": "message", "id": "a1", "timestamp": Pi.iso(base + 10),
            "message": [
                "role": "assistant", "timestamp": base,
                "content": [5, ["type": "text", "text": "kept"], ["type": "toolCall", "name": 7, "id": "c1"], "loose"]
            ]
        ])
        try pi.write([Pi.header("s1"), odd])
        let report = try store.ingest(from: pi.adapter)
        // Two parts that are not blocks, and a call whose tool has no name.
        #expect(report.failed == 3 && report.inserted == 1)
        #expect(try store.records().map(\.text) == ["kept"])
    }

    @Test func aGrowingFileResumesWhereItStoppedIncludingAHalfWrittenLine() throws {
        let lines = [
            Pi.header("s1", cwd: "/work/grow"),
            Pi.user("u1", "first question", at: base + 1_000),
            Pi.assistant("a1", text: "first answer", tools: [("c1", "bash")], at: base + 2_000, written: base + 3_000)
        ]
        let path = try pi.write(lines)
        let second = Pi.user("u2", "second question", at: base + 4_000)
        // The next write stops in the middle of a line.
        let cut = second.index(second.startIndex, offsetBy: second.count / 2)
        try pi.append(String(second[..<cut]), to: path)

        var report = try store.ingest(from: pi.adapter)
        #expect(report.inserted == 3 && report.failed == 0 && report.skipped == 1)
        let complete = Int64(lines.joined(separator: "\n").utf8.count + 1)
        #expect(try store.cursor(of: "pi", inputID: path)?.position == complete)
        // The state it carries is the session and the folder, nothing said by anyone.
        let state = try #require(try store.cursor(of: "pi", inputID: path)?.state)
        #expect(state.contains("s1") && state.contains("/work/grow") && !state.contains("question"))

        // The rest of the line and a new turn arrive. A new store handle proves the cursor came from disk.
        try pi.append(String(second[cut...]) + "\n", to: path)
        try pi.append(Pi.assistant("a2", text: "second answer", at: base + 5_000, written: base + 6_000) + "\n", to: path)
        report = try sandbox.store().ingest(from: pi.adapter)
        #expect(report.inserted == 2 && report.unchanged == 0 && report.updated == 0 && report.failed == 0)
        let records = try store.records()
        #expect(records.map(\.text) == ["first question", "first answer", "", "second question", "second answer"])
        #expect(records.allSatisfy { $0.workingFolder == "/work/grow" && $0.sessionID == "s1" })

        #expect(try store.ingest(from: pi.adapter) == IngestReport())
    }

    @Test func aLongFileIsReadInSeveralBatchesWithTheSameResult() throws {
        var lines = [Pi.header("s1")]
        for index in 0..<40 { lines.append(Pi.user("u\(index)", "question number \(index)", at: base + Int64(index))) }
        try pi.write(lines)
        let whole = try store.ingest(from: pi.adapter)

        let other = try ActivityStore(directory: sandbox.root.appendingPathComponent("second-store", isDirectory: true))
        let chunked = try other.ingest(from: PiSessionAdapter(sessionsFolder: pi.sessionsFolder, batchBytes: 100))
        #expect(whole.inserted == 40 && chunked.inserted == 40 && chunked.failed == 0)
        #expect(try other.records() == store.records())
    }

    @Test func aTruncatedOrReplacedFileIsReadAgainWithoutDuplicates() throws {
        let path = try pi.write(aSession)
        try store.ingest(from: pi.adapter)
        #expect(try store.count() == 5)

        // Truncated: cut back to its first three lines.
        let keep = Array(aSession.prefix(3))
        try Data((keep.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: path))
        var report = try store.ingest(from: pi.adapter)
        #expect(report.inserted == 0 && report.failed == 0 && report.failedInputs.isEmpty)
        #expect(report.unchanged == 1)
        #expect(try store.count() == 5)

        // Replaced: another file takes over the path, with an edited turn and a new one.
        try FileManager.default.removeItem(atPath: path)
        let replacement = Array(aSession.prefix(2)) + [
            Pi.user("u1", "please tidy the kitchen inventory today", at: base + 1_000),
            Pi.user("u7", "and the garage", at: base + 20_000)
        ]
        try pi.write(replacement)
        report = try store.ingest(from: pi.adapter)
        #expect(report.inserted == 1 && report.updated == 1)
        #expect(try store.records().filter { $0.kind == .ownerTurn }.map(\.text)
            == ["please tidy the kitchen inventory today", "and the garage"])
        #expect(try store.count() == 6)
        #expect(try store.ingest(from: pi.adapter) == IngestReport())
    }

    @Test func aCursorIsTrustedOnlyForTheFileItWasSavedFor() throws {
        let path = try pi.write(aSession)
        let adapter = pi.adapter
        let saved = try adapter.read(try .file(path: path), after: nil).next
        #expect(saved.position > 0)
        // The same file, read again from the cursor: nothing new.
        #expect(try adapter.read(try .file(path: path), after: saved).records.isEmpty)

        let edited = aSession.map { $0.replacingOccurrences(of: "pantry", with: "larder") }
        let longer = edited + [Pi.user("u3", "and one more thing", at: base + 30_000)]

        // Another file at the same path (a new inode), longer than the cursor.
        try FileManager.default.removeItem(atPath: path)
        try pi.write(longer)
        var batch = try adapter.read(try .file(path: path), after: saved)
        #expect(batch.records.count == 6 && batch.failed == 0)
        #expect(batch.records.contains { $0.text.contains("larder") })

        // The same file rewritten in place and grown past the saved offset: only the bytes
        // before the cursor tell it apart.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((aSession.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        let first = try adapter.read(try .file(path: path), after: nil).next
        let handle2 = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle2.truncate(atOffset: 0)
        try handle2.write(contentsOf: Data((longer.joined(separator: "\n") + "\n").utf8))
        try handle2.close()
        #expect(first.position < Int64(longer.joined(separator: "\n").utf8.count))
        batch = try adapter.read(try .file(path: path), after: first)
        #expect(batch.records.count == 6)

        // Cut shorter than the cursor, and a cursor with no state: both start over without failing.
        try Data((aSession[0] + "\n").utf8).write(to: URL(fileURLWithPath: path))
        #expect(try adapter.read(try .file(path: path), after: saved).failed == 0)
        try pi.write(aSession)
        batch = try adapter.read(try .file(path: path), after: SourceCursor(position: saved.position))
        #expect(batch.records.count == 5 && batch.records.allSatisfy { $0.workingFolder == "/work/alpha" })
    }

    @Test func aFileRewrittenInPlaceAndRegrownIsReadAgainWithoutDuplicates() throws {
        let path = try pi.write(aSession)
        try store.ingest(from: pi.adapter)
        #expect(try store.count() == 5)

        // Same inode, same session and line ids, edited text, longer than before.
        let edited = aSession.map { $0.replacingOccurrences(of: "pantry", with: "larder") }
            + [Pi.user("u3", "and one more thing", at: base + 30_000)]
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((edited.joined(separator: "\n") + "\n").utf8))
        try handle.close()

        let report = try store.ingest(from: pi.adapter)
        #expect(report.inserted == 1 && report.updated == 2 && report.failed == 0)
        #expect(try store.count() == 6)
        #expect(try store.search("pantry").isEmpty && store.search("larder").count == 2)
        #expect(try store.ingest(from: pi.adapter) == IngestReport())
    }

    @Test func theInputsAreByteIdenticalAfterIngest() throws {
        try pi.write(aSession)
        try pi.write([Pi.header("s2"), "garbage", Pi.user("u1", "x", at: base)], session: "s2", folder: "--work-beta--", terminated: false)
        let before = try pi.snapshot()
        #expect(before.count == 2)
        try store.ingest(from: pi.adapter)
        try store.ingest(from: pi.adapter)
        #expect(try pi.snapshot() == before)
        #expect(filesOpenForWriting(under: pi.sessionsFolder).isEmpty)
    }

    // MARK: Where the files are

    @Test func theEnvironmentFolderIsUsedWhenSetAndTheHomeDefaultOtherwise() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(PiSessionAdapter.defaultSessionsFolder(["PI_CODING_AGENT_DIR": "/custom/agent"]).path == "/custom/agent/sessions")
        #expect(PiSessionAdapter.defaultSessionsFolder(["PI_CODING_AGENT_DIR": "~/elsewhere"]).path == home.appendingPathComponent("elsewhere/sessions").path)
        #expect(PiSessionAdapter.defaultSessionsFolder([:]).path == home.appendingPathComponent(".pi/agent/sessions").path)
        #expect(PiSessionAdapter.defaultSessionsFolder(["PI_CODING_AGENT_DIR": ""]).path == home.appendingPathComponent(".pi/agent/sessions").path)
    }

    @Test func theAdapterReadsTheFolderTheEnvironmentNames() throws {
        try pi.write(aSession)
        let adapter = PiSessionAdapter(environment: ["PI_CODING_AGENT_DIR": pi.sessionsFolder.deletingLastPathComponent().path])
        #expect(try adapter.inputs().count == 1)
        #expect(try store.ingest(from: adapter).inserted == 5)
    }

    @Test func aMissingFolderHasNothingAndOnlySessionFilesAreInputs() throws {
        #expect(try PiSessionAdapter(sessionsFolder: sandbox.root.appendingPathComponent("nowhere")).inputs().isEmpty)
        #expect(try store.ingest(from: PiSessionAdapter(sessionsFolder: sandbox.root.appendingPathComponent("nowhere"))) == IngestReport())

        let path = try pi.write(aSession)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        try Data("{}".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        try Data("{}\n".utf8).write(to: pi.sessionsFolder.appendingPathComponent("loose.jsonl"))
        #expect(try pi.adapter.inputs().map(\.id) == [path])
    }
}
