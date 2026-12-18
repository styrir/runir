import Foundation
import Testing
import TestSupport
@testable import RunirSources

// Every session file here is invented. The lines have the shape of a Codex
// session file (`timestamp`, `ordinal`, `type`, `payload`) and carry made-up
// words, so a test can look for them anywhere they must not appear.

/// Builds invented session files one line at a time.
struct CodexFile {
    var ordinal = 0
    private(set) var text = ""

    mutating func line(_ type: String, _ payload: [String: Any], at second: Int, ordinal explicit: Int? = nil) {
        var object: [String: Any] = [
            "timestamp": Self.stamp(second), "type": type, "payload": payload,
            "ordinal": explicit ?? ordinal
        ]
        if explicit == nil { ordinal += 1 }
        object["metadata"] = ["client_authored": false, "history_sequence": 1]
        raw(String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
    }

    mutating func raw(_ line: String) { text += line + "\n" }

    /// 2026-01-02T03:00:00.250Z plus `second` seconds (under an hour).
    static func stamp(_ second: Int) -> String {
        String(format: "2026-01-02T03:%02d:%02d.250Z", second / 60, second % 60)
    }
    static func ms(_ second: Int) -> Int64 { 1_767_322_800_250 + Int64(second) * 1000 }

    mutating func header(
        id: String, session: String? = nil, cwd: String? = "/work/alpha", originator: String? = "Example Desktop",
        parent: String? = nil, historyStart: Int? = nil, at second: Int = 0
    ) {
        var payload: [String: Any] = [
            "id": id, "session_id": session ?? id, "timestamp": Self.stamp(second),
            "base_instructions": ["text": "BASEINSTRUCTIONSWORD"],
            "git": ["branch": "branchword"]
        ]
        payload["cwd"] = cwd
        payload["originator"] = originator
        if let parent {
            payload["parent_thread_id"] = parent
            payload["thread_source"] = "subagent"
            payload["source"] = ["subagent": ["thread_spawn": ["depth": 1]]]
        } else {
            payload["thread_source"] = "user"
            payload["source"] = "desktop"
        }
        payload["subagent_history_start_ordinal"] = historyStart
        line("session_meta", payload, at: second)
    }

    mutating func owner(_ words: String, at second: Int) {
        message("UserMessage", words, at: second, type: "text")
    }
    mutating func agent(_ words: String, at second: Int) {
        message("AgentMessage", words, at: second, type: "Text")
    }
    private mutating func message(_ item: String, _ words: String, at second: Int, type: String) {
        line("event_msg", [
            "type": "item_completed", "thread_id": "t", "turn_id": "u",
            "started_at_ms": Self.ms(second) - 400, "completed_at_ms": Self.ms(second) + 600,
            "item": ["type": item, "id": "item-\(ordinal)", "content": [["type": type, "text": words]]]
        ], at: second)
    }
    mutating func tool(_ name: String, at second: Int) {
        line("response_item", [
            "type": "function_call", "name": name, "call_id": "call-\(ordinal)", "id": "i",
            "arguments": "{\"path\":\"TOOLINPUTWORD\"}"
        ], at: second)
    }

    /// Lines Codex writes that are not activity, with words that must never be indexed.
    mutating func noise(at second: Int) {
        line("turn_context", ["cwd": "/work/alpha", "model": "m", "summary": "TURNCONTEXTWORD"], at: second)
        line("event_msg", ["type": "task_started", "turn_id": "u"], at: second)
        line("event_msg", ["type": "token_count", "info": NSNull()], at: second)
        line("token_usage_record", ["thread_id": "t", "usage": ["total": 1]], at: second)
        line("world_state", ["full": true, "state": ["note": "WORLDSTATEWORD"]], at: second)
        line("compacted", ["message": "COMPACTEDWORD", "replacement_history": []], at: second)
        line("response_item", ["type": "reasoning", "summary": [["text": "REASONINGWORD"]]], at: second)
        line("response_item", ["type": "function_call_output", "call_id": "c", "output": "TOOLOUTPUTWORD"], at: second)
        line("response_item", ["type": "message", "role": "developer", "content": [["type": "input_text", "text": "DEVELOPERWORD"]]], at: second)
        line("response_item", ["type": "message", "role": "user", "content": [["type": "input_text", "text": "DUPLICATEWORD"]]], at: second)
        line("response_item", ["type": "agent_message", "content": [["type": "text", "text": "INTERAGENTWORD"]]], at: second)
        line("event_msg", [
            "type": "item_completed", "started_at_ms": 1, "completed_at_ms": 2,
            "item": ["type": "CommandExecution", "command": "COMMANDWORD", "aggregated_output": "COMMANDOUTPUTWORD"]
        ], at: second)
        line("event_msg", [
            "type": "item_completed", "item": ["type": "Reasoning", "summary_text": "ITEMREASONINGWORD"]
        ], at: second)
        line("future_line_type", ["type": "whatever"], at: second)
    }

    /// Six activity lines, with `noiseLines` lines that are not activity twice over, and a header.
    static func session(id: String = "aaaa-1") -> CodexFile {
        var file = CodexFile()
        file.header(id: id)
        file.noise(at: 1)
        file.owner("walrus question", at: 2)
        file.agent("heron answer", at: 3)
        file.tool("shell", at: 4)
        file.tool("apply_patch", at: 5)
        file.noise(at: 6)
        file.owner("puffin followup", at: 7)
        file.agent("tern reply", at: 8)
        return file
    }
    static let noiseLines = 14
}

@Suite(.limited) struct CodexAdapterTests {
    let sandbox: Sandbox
    let store: ActivityStore
    let sessions: URL
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        sessions = sandbox.root.appendingPathComponent("sessions/2026/01/02", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    }

    private var adapter: CodexSessionAdapter { CodexSessionAdapter(root: sandbox.root.appendingPathComponent("sessions")) }
    private func path(_ name: String) -> String { sessions.appendingPathComponent(name).path }
    private func write(_ text: String, to name: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path(name))) }
    private func append(_ text: String, to name: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path(name)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Same file, same inode, other bytes.
    private func rewriteInPlace(_ text: String, at url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    @Test func ownerTurnsAgentTurnsAndToolCallsBecomeRecords() throws {
        try write(CodexFile.session().text, to: "rollout-a.jsonl")
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 6 && report.failed == 0 && report.failedInputs.isEmpty)
        // The header and every noise line are counted, not stored.
        #expect(report.skipped == 1 + 2 * (CodexFile.noiseLines - 1) && report.unsupported == 2)

        let records = try store.records()
        #expect(records.map(\.kind) == [.ownerTurn, .agentTurn, .toolCall, .toolCall, .ownerTurn, .agentTurn])
        #expect(records.map(\.detail) == [nil, nil, "shell", "apply_patch", nil, nil])
        #expect(records.map(\.text) == ["walrus question", "heron answer", "", "", "puffin followup", "tern reply"])
        #expect(records.allSatisfy { $0.source == "codex" && $0.sessionID == "aaaa-1" })
        #expect(records.allSatisfy { $0.workingFolder == "/work/alpha" && $0.startedFrom == "Example Desktop" && $0.branch == "branchword" })

        // A message spans the time the line says it did; a tool call is a moment.
        #expect(records[0].startMs == CodexFile.ms(2) - 400 && records[0].endMs == CodexFile.ms(2) + 600)
        #expect(records[2].startMs == CodexFile.ms(4) && records[2].endMs == CodexFile.ms(4))
        // The reference is the item's or the call's own id, never an offset.
        #expect(records.map(\.sourceReference) == [
            "aaaa-1/item:item-15", "aaaa-1/item:item-16", "aaaa-1/call:call-17", "aaaa-1/call:call-18",
            "aaaa-1/item:item-33", "aaaa-1/item:item-34"])
        guard case .file(let file, let offset)? = records[0].original else { Issue.record("no pointer"); return }
        #expect(file == path("rollout-a.jsonl") && offset > 0)

        #expect(try store.search("walrus").count == 1)
        #expect(try store.search("tern").map(\.kind) == [.agentTurn])
    }

    @Test func onlyMessageTextIsIndexed() throws {
        try write(CodexFile.session().text, to: "rollout-a.jsonl")
        try store.ingest(from: adapter)
        let everything = try store.records().map { [$0.text, $0.detail ?? "", $0.workingFolder ?? "", $0.sessionID ?? ""].joined(separator: " ") }
            .joined(separator: " ")
        for word in ["TOOLINPUTWORD", "TOOLOUTPUTWORD", "REASONINGWORD", "ITEMREASONINGWORD", "BASEINSTRUCTIONSWORD",
                     "DEVELOPERWORD", "DUPLICATEWORD", "INTERAGENTWORD", "COMMANDWORD", "COMMANDOUTPUTWORD",
                     "COMPACTEDWORD", "WORLDSTATEWORD", "TURNCONTEXTWORD"] {
            #expect(!everything.contains(word))
            #expect(try store.search(word).isEmpty)
        }
        let cursor = try #require(try store.cursor(of: "codex", inputID: path("rollout-a.jsonl")))
        let state = try #require(cursor.state)
        for word in ["walrus", "heron", "TOOLINPUTWORD", "BASEINSTRUCTIONSWORD"] { #expect(!state.contains(word)) }
        // The names of the tools are the only trace of a tool call.
        #expect(try store.search("shell").isEmpty)
    }

    @Test func aSecondIngestChangesNothing() throws {
        try write(CodexFile.session().text, to: "rollout-a.jsonl")
        try store.ingest(from: adapter)
        let before = try store.records()
        let cursor = try store.cursor(of: "codex", inputID: path("rollout-a.jsonl"))

        #expect(try store.ingest(from: adapter) == IngestReport())
        #expect(try store.records() == before)
        #expect(try store.cursor(of: "codex", inputID: path("rollout-a.jsonl")) == cursor)

        // Even from the beginning again, nothing is added or changed.
        try store.resetCursors(of: "codex")
        let again = try store.ingest(from: adapter)
        #expect(again.unchanged == 6 && again.inserted == 0 && again.updated == 0)
        #expect(try store.records() == before)
    }

    @Test func malformedLinesAreSkippedAndCounted() throws {
        var file = CodexFile()
        file.header(id: "bbbb-2")
        file.owner("walrus question", at: 1)
        file.raw("this is not json")
        file.raw("{\"type\":\"event_msg\",\"payload\":{\"type\":")           // cut off, but with its newline
        file.raw("[1,2,3]")                                                  // JSON, but not a line
        file.raw("{\"timestamp\":\"x\",\"ordinal\":9,\"payload\":{}}")       // no type
        file.raw("{\"timestamp\":\"x\",\"ordinal\":9,\"type\":5,\"payload\":{}}")   // type is not text
        file.line("response_item", ["type": "function_call", "name": "shell"], at: 2, ordinal: 40)   // fine
        file.raw("{\"timestamp\":\"not a time\",\"ordinal\":41,\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"shell\"}}")
        file.raw("{\"timestamp\":\"\(CodexFile.stamp(3))\",\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"shell\"}}")
        file.raw("")
        file.raw("   ")
        file.agent("heron answer", at: 4)
        try write(file.text, to: "rollout-b.jsonl")

        let report = try store.ingest(from: adapter)
        #expect(report.failed == 7)
        #expect(report.skipped == 3)   // the header and two blank lines
        #expect(report.inserted == 3 && report.failedInputs.isEmpty)
        #expect(try store.records().map(\.text) == ["walrus question", "", "heron answer"])
        // Going on reading after a bad line is not a failure of the file; running again finds the same.
        let again = try store.ingest(from: adapter)
        #expect(again == IngestReport())
    }

    @Test func aGrowingFileResumesWhereItStoppedIncludingAHalfWrittenLine() throws {
        let whole = CodexFile.session(id: "cccc-3").text
        let lines = whole.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Stop in the middle of the third activity line.
        let cut = lines.firstIndex { $0.contains("apply_patch") }!
        let first = lines[..<cut].joined(separator: "\n") + "\n" + String(lines[cut].prefix(30))
        let rest = String(lines[cut].dropFirst(30)) + "\n" + lines[(cut + 1)...].joined(separator: "\n")
        try write(first, to: "rollout-c.jsonl")

        var report = try store.ingest(from: adapter)
        #expect(report.inserted == 3 && report.failed == 0)
        let cursor = try #require(try store.cursor(of: "codex", inputID: path("rollout-c.jsonl")))
        // The cursor stops before the unfinished line, not after it.
        #expect(cursor.position == Int64(lines[..<cut].joined(separator: "\n").utf8.count + 1))

        try append(rest, to: "rollout-c.jsonl")
        report = try store.ingest(from: adapter)
        #expect(report.inserted == 3 && report.unchanged == 0 && report.failed == 0)
        // Records that came after the pause carry the folder, originator and session from the header.
        let records = try store.records()
        #expect(records.count == 6)
        #expect(records.allSatisfy { $0.workingFolder == "/work/alpha" && $0.startedFrom == "Example Desktop" && $0.sessionID == "cccc-3" })

        // The same as reading the finished file in one go, into another store.
        let fresh = try ActivityStore(directory: sandbox.root.appendingPathComponent("fresh", isDirectory: true))
        try fresh.ingest(from: adapter)
        #expect(try fresh.records() == records)
        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    @Test func theWorkingFolderSurvivesAResumeInTheMiddleOfAFileInSmallBatches() throws {
        var file = CodexFile.session(id: "dddd-4")
        for n in 0..<30 { file.owner("owner words \(n)", at: 10 + n) }
        try write(file.text, to: "rollout-d.jsonl")
        // Batches of a few lines each, so most of the file is read after a cursor.
        let small = CodexSessionAdapter(root: sandbox.root.appendingPathComponent("sessions"), batchBytes: 1024)
        let report = try store.ingest(from: small)
        #expect(report.inserted == 36 && report.failed == 0)
        #expect(try store.records().allSatisfy { $0.workingFolder == "/work/alpha" && $0.startedFrom == "Example Desktop" })
        // The same file read in big batches gives the same records.
        let fresh = try ActivityStore(directory: sandbox.root.appendingPathComponent("fresh", isDirectory: true))
        try fresh.ingest(from: adapter)
        #expect(try fresh.records() == store.records())
    }

    @Test func aTruncatedOrReplacedFileIsReadAgainWithoutDuplicates() throws {
        let whole = CodexFile.session(id: "eeee-5").text
        try write(whole, to: "rollout-e.jsonl")
        try store.ingest(from: adapter)
        let before = try store.records()
        #expect(before.count == 6)

        // Shorter: only the first lines remain.
        let lines = whole.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let cut = lines.firstIndex { $0.contains("heron") }! + 1
        try write(lines[..<cut].joined(separator: "\n") + "\n", to: "rollout-e.jsonl")
        var report = try store.ingest(from: adapter)
        #expect(report.inserted == 0 && report.failed == 0)
        #expect(report.unchanged == 2)           // read from the start; nothing new
        #expect(try store.records().count == 6)  // what was ingested before stays

        // Replaced by another file at the same path, with the same lines and one more.
        let moved = path("moved.txt")
        try FileManager.default.moveItem(atPath: path("rollout-e.jsonl"), toPath: moved)
        var longer = CodexFile.session(id: "eeee-5")
        longer.owner("kestrel last", at: 20)
        try write(longer.text, to: "rollout-e.jsonl")
        report = try store.ingest(from: adapter)
        #expect(report.inserted == 1 && report.unchanged == 6 && report.failed == 0)
        #expect(try store.records().count == 7)
        #expect(try store.records().filter { $0.sourceReference.hasPrefix("eeee-5/") }.count == 7)
    }

    @Test func theSameOrdinalInTwoSessionsIsTwoRecords() throws {
        try write(CodexFile.session(id: "jjjj-1").text, to: "rollout-j1.jsonl")
        try write(CodexFile.session(id: "jjjj-2").text, to: "rollout-j2.jsonl")
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 12 && report.updated == 0 && report.unchanged == 0)
        let records = try store.records()
        #expect(Set(records.map(\.sourceReference)).count == 12 && Set(records.map(\.id)).count == 12)
        #expect(records.filter { $0.sourceReference == "jjjj-1/item:item-15" || $0.sourceReference == "jjjj-2/item:item-15" }.count == 2)
        #expect(try store.search("walrus").count == 2)
    }

    @Test func aCursorIsOnlyResumedOnTheFileItWasSavedFor() throws {
        let original = CodexFile.session(id: "kkkk-1").text
        let url = URL(fileURLWithPath: path("rollout-k.jsonl"))
        try write(original, to: "rollout-k.jsonl")
        var input = try SourceInput.file(path: url.path)
        let first = try adapter.read(input, after: nil)
        #expect(first.records.count == 6 && !first.hasMore)
        let saved = first.next

        // Untouched, or only grown: resumes where it stopped.
        #expect(try adapter.read(input, after: saved).records.isEmpty)
        var grown = CodexFile.session(id: "kkkk-1")
        grown.owner("kestrel last", at: 30)
        try append(String(grown.text.dropFirst(original.count)), to: "rollout-k.jsonl")
        input = try .file(path: url.path)
        #expect(try adapter.read(input, after: saved).records.map(\.text) == ["kestrel last"])

        // A different file at the same path, longer than the first and starting
        // the same way. Nobody listed that one, so it is not read...
        try Data(grown.text.utf8).write(to: url, options: .atomic)
        #expect(throws: (any Error).self) { try adapter.read(input, after: saved) }
        // ...until it is, and then from its start.
        input = try .file(path: url.path)
        var batch = try adapter.read(input, after: saved)
        #expect(batch.records.count == 7 && batch.failed == 0)
        #expect(batch.records.first?.sourceReference == "kkkk-1/item:item-15")

        // The same file cut short: read from the start, up to what is left.
        try Data(original.utf8).write(to: url)
        var cursor = try adapter.read(try SourceInput.file(path: url.path), after: nil).next
        let handle = try FileHandle(forUpdating: url)
        try handle.truncate(atOffset: UInt64(cursor.position / 4 * 3))
        try handle.close()
        batch = try adapter.read(input, after: cursor)
        #expect(batch.failed == 0 && batch.records.first?.sourceReference == "kkkk-1/item:item-15")
        #expect(batch.next.position <= cursor.position / 4 * 3)

        // Cut short and grown past where it was, with other lines there. Without
        // the check, reading would carry on from the middle of the new lines.
        try Data(original.utf8).write(to: url)
        cursor = try adapter.read(try SourceInput.file(path: url.path), after: nil).next
        var other = CodexFile()
        other.header(id: "kkkk-2")
        for n in 0..<40 { other.owner("lapwing again \(n)", at: n) }
        try rewriteInPlace(other.text, at: url)
        input = try .file(path: url.path)
        #expect(Int64(other.text.utf8.count) > cursor.position)
        batch = try adapter.read(input, after: cursor)
        #expect(batch.failed == 0 && batch.records.count == 40)
        #expect(batch.records.first?.sourceReference == "kkkk-2/item:item-1")
        #expect(batch.records.allSatisfy { $0.sessionID == "kkkk-2" })

        // The same, with the very same bytes just before the old offset: the
        // start of the file still gives it away.
        var twin = CodexFile.session(id: "kkkk-3")
        twin.owner("kestrel last", at: 30)
        try rewriteInPlace(CodexFile.session(id: "kkkk-1").text, at: url)
        cursor = try adapter.read(try SourceInput.file(path: url.path), after: nil).next
        try rewriteInPlace(twin.text, at: url)
        input = try .file(path: url.path)
        batch = try adapter.read(input, after: cursor)
        #expect(batch.failed == 0 && batch.records.count == 7 && batch.records.allSatisfy { $0.sessionID == "kkkk-3" })

        // Through the store, each record is there once however the file changed.
        try store.ingest(from: adapter)
        #expect(try store.records().count == 7)
    }

    @Test func aSubagentsWorkIsGroupedWithTheSessionItBelongsTo() throws {
        var child = CodexFile()
        child.header(id: "ffff-child", session: "ffff-root", cwd: "/work/beta", originator: "Example Desktop", parent: "ffff-root")
        child.owner("delegated task", at: 1)
        child.tool("shell", at: 2)
        child.agent("child answer", at: 3)
        try write(child.text, to: "rollout-child.jsonl")
        try store.ingest(from: adapter)
        let records = try store.records()
        #expect(records.map(\.kind) == [.subagentWork, .subagentWork, .subagentWork])
        #expect(records.map(\.detail) == ["delegated prompt", "shell", "delegated reply"])
        #expect(records.allSatisfy { $0.sessionID == "ffff-root" && $0.workingFolder == "/work/beta" })
        #expect(Set(records.map(\.sourceReference)).count == 3)
        #expect(records.allSatisfy { $0.sourceReference.hasPrefix("ffff-child/") })
    }

    @Test func aForkedSessionDoesNotRepeatItsParentsHistory() throws {
        var parent = CodexFile()
        parent.header(id: "gggg-root", cwd: "/work/alpha")
        parent.owner("walrus question", at: 1)
        parent.agent("heron answer", at: 2)
        try write(parent.text, to: "rollout-parent.jsonl")

        // The fork's file replays the parent's lines, header included, before its own.
        var fork = CodexFile()
        fork.header(id: "gggg-fork", session: "gggg-root", cwd: "/work/alpha", parent: "gggg-root", historyStart: 5)
        fork.header(id: "gggg-root", cwd: "/work/replayed")
        fork.owner("walrus question", at: 1)
        fork.agent("heron answer", at: 2)
        fork.line("turn_context", ["cwd": "/work/alpha"], at: 3)
        fork.owner("forked question", at: 4)
        try write(fork.text, to: "rollout-fork.jsonl")

        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 3 && report.failed == 0)
        #expect(try store.search("walrus").count == 1)
        let forked = try #require(try store.records().last)
        #expect(forked.kind == .subagentWork && forked.workingFolder == "/work/alpha" && forked.sourceReference == "gggg-fork/item:item-5")
    }

    @Test func linesBeforeAnyHeaderStillGetAStableReference() throws {
        var file = CodexFile()
        file.owner("walrus question", at: 1)
        try write(file.text, to: "rollout-orphan.jsonl")
        try store.ingest(from: adapter)
        let record = try #require(try store.records().first)
        #expect(record.sourceReference == "~2026%2F01%2F02%2Frollout-orphan.jsonl/item:item-0" && record.workingFolder == nil && record.startedFrom == nil)
        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    @Test func onlySessionFilesUnderTheRootAreListed() throws {
        try write(CodexFile.session(id: "hhhh-8").text, to: "rollout-h.jsonl")
        try write("notes", to: "notes.txt")
        try write(CodexFile.session(id: "hhhh-9").text, to: ".hidden.jsonl")
        let target = sandbox.root.appendingPathComponent("outside.jsonl")
        try Data(CodexFile.session(id: "hhhh-10").text.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: sessions.appendingPathComponent("link.jsonl"), withDestinationURL: target)
        #expect(try adapter.inputs().map(\.id) == [path("rollout-h.jsonl")])
        #expect(try CodexSessionAdapter(root: sandbox.root.appendingPathComponent("missing")).inputs().isEmpty)
        #expect(try store.ingest(from: CodexSessionAdapter(root: sandbox.root.appendingPathComponent("missing"))) == IngestReport())
    }

    @Test func theInputsAreByteIdenticalAfterIngest() throws {
        var file = CodexFile.session(id: "iiii-9")
        file.raw("broken line")
        try write(file.text, to: "rollout-i.jsonl")
        try write(String(file.text.dropLast(5)), to: "rollout-j.jsonl")   // ends in a half-written line
        let urls = ["rollout-i.jsonl", "rollout-j.jsonl"].map { URL(fileURLWithPath: path($0)) }
        func snapshot() throws -> [Data] { try urls.map { try Data(contentsOf: $0) } }
        func modified() throws -> [Date?] { try urls.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } }
        let (bytes, times) = (try snapshot(), try modified())

        try store.ingest(from: adapter)
        try store.ingest(from: adapter)
        try store.resetCursors(of: "codex")
        try store.ingest(from: adapter)

        #expect(try snapshot() == bytes)
        #expect(try modified() == times)
        #expect(filesOpenForWriting(under: sessions).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sessions.path).sorted() == ["rollout-i.jsonl", "rollout-j.jsonl"])
    }
}
