import Foundation
import Testing
import TestSupport
@testable import RunirSources

@Suite(.limited) struct ClaudeCodeAdapterTests {
    typealias F = ClaudeFixture

    let sandbox: Sandbox
    let store: ActivityStore
    let adapter: ClaudeCodeAdapter
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
        adapter = ClaudeCodeAdapter(root: sandbox.claudeRoot)
    }

    private func records(kind: ActivityKind) throws -> [ActivityRecord] {
        try store.records().filter { $0.kind == kind }.sorted { $0.sourceReference < $1.sourceReference }
    }

    // MARK: What becomes a record

    /// A session with a subagent, plus lines that are not activity.
    private func writeSession() throws {
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [
            F.user("zebrafish question", uuid: "u1", at: 1),
            F.assistant(blocks: [F.thinking("thinkword")], uuid: "a0", at: 2),
            F.assistant(blocks: [F.tool("Read", id: "t1", input: ["file_path": "/x/inputword"])], uuid: "a1", at: 3),
            F.toolResult("resultword", uuid: "u2", toolID: "t1", at: 4),
            F.assistant(blocks: [F.thinking("thinkword"), F.text("narwhal answer"), F.tool("Bash", id: "t2"), F.tool("Edit", id: "t3")],
                        uuid: "a2", at: 5),
            F.user("metaword", uuid: "u3", extra: ["isMeta": true]),
            F.user("<system-reminder>reminderword</system-reminder>", uuid: "u4"),
            F.user("compactword", uuid: "u5", extra: ["isCompactSummary": true, "isVisibleInTranscriptOnly": true]),
            F.user("notifyword", uuid: "u6", extra: ["origin": ["kind": "task-notification"]]),
            F.user("peerword", uuid: "u7", extra: ["turnOrigin": "peer"]),
            F.user("systemword", uuid: "u8", extra: ["promptSource": "system"]),
            F.assistant(blocks: [F.text("errorword")], uuid: "a3", extra: ["isApiErrorMessage": true]),
            F.assistant(blocks: [F.text("syntheticword")], uuid: "a4", model: "<synthetic>"),
            F.other("attachment", ["attachment": ["type": "file", "content": "noiseword"]]), F.other("system"), F.other("queue-operation"), F.other("last-prompt"),
            F.other("file-history-snapshot"), F.other("some-future-type"),
            ""
        ])
        try sandbox.writeClaude("-work-alpha/s1/subagents/agent-one.jsonl", [
            F.user("delegatedword", uuid: "g1", at: 6, sidechain: true),
            F.assistant(blocks: [F.tool("Grep", id: "gt1")], uuid: "g2", at: 7, sidechain: true),
            F.toolResult("subresultword", uuid: "g3", toolID: "gt1", at: 8, sidechain: true),
            F.assistant(blocks: [F.thinking("subthinkword"), F.text("subagent reply words")], uuid: "g4", at: 9, sidechain: true)
        ])
    }

    @Test func everyKindOfActivityBecomesARecordWithItsContext() throws {
        try writeSession()
        let report = try store.ingest(from: adapter)
        #expect(report.failed == 0 && report.failedInputs.isEmpty)
        // Main file: 10 user or assistant lines that are not activity, 5 lines of
        // known types and one blank line; plus the subagent's tool result.
        #expect(report.skipped == 17 && report.unsupported == 1 && report.inserted == 8)

        let owner = try records(kind: .ownerTurn)
        #expect(owner.map(\.sourceReference) == [F.reference("u1", at: 1)])
        #expect(owner[0].text == "zebrafish question" && owner[0].detail == nil)
        #expect(owner[0].sessionID == "s1" && owner[0].workingFolder == F.folder && owner[0].branch == F.branch)
        #expect(owner[0].startedFrom == "cli")
        #expect(owner[0].startMs == F.milliseconds(1) && owner[0].endMs == F.milliseconds(1))
        #expect(owner[0].original == .file(path: sandbox.claudeRoot.appendingPathComponent("-work-alpha/s1.jsonl").path, offset: 0))

        let agent = try records(kind: .agentTurn)
        #expect(agent.map(\.sourceReference) == [F.reference("a2", at: 5)] && agent[0].text == "narwhal answer")

        // One line, one text and two tools: three records with their own references.
        let tools = try records(kind: .toolCall)
        #expect(tools.map(\.sourceReference) == [F.reference("a1", at: 3) + "/t1", F.reference("a2", at: 5) + "/t2", F.reference("a2", at: 5) + "/t3"])
        #expect(tools.map(\.detail) == ["Read", "Bash", "Edit"])
        #expect(tools.allSatisfy { $0.text.isEmpty && $0.startedFrom == "cli" && $0.branch == F.branch })

        let subagent = try records(kind: .subagentWork)
        #expect(subagent.map(\.sourceReference) == [F.reference("g1", at: 6), F.reference("g2", at: 7) + "/gt1", F.reference("g4", at: 9)])
        #expect(subagent.map(\.detail) == ["delegated prompt", "Grep", "delegated reply"])
        #expect(subagent.allSatisfy { $0.text.isEmpty })
        #expect(subagent.allSatisfy { $0.sessionID == "s1" && $0.workingFolder == F.folder })
    }

    @Test func onlyTheOwnersAndTheAgentsMessageTextIsIndexed() throws {
        try writeSession()
        try store.ingest(from: adapter)
        for word in ["zebrafish", "narwhal"] {
            #expect(try store.search(word).count == 1, "\(word)")
        }
        for word in ["thinkword", "subthinkword", "inputword", "resultword", "subresultword", "metaword", "reminderword",
                     "compactword", "notifyword", "peerword", "systemword", "errorword", "syntheticword", "noiseword",
                     "delegatedword", "subagent"] {
            #expect(try store.search(word).isEmpty, "\(word)")
        }
        // Not even the tool call's own label is searchable.
        #expect(try store.search("Read").isEmpty)
    }

    @Test func promptsThroughAnAppAndImageOnlyPromptsAreOwnerTurns() throws {
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [
            F.user("sdkword prompt", uuid: "u1", entrypoint: "some-app", extra: ["promptSource": "sdk", "turnOrigin": "sdk"]),
            F.user(blocks: [F.text("first part"), ["type": "image", "source": ["type": "base64"]], F.text("second part")], uuid: "u2", at: 1),
            F.user(blocks: [["type": "image", "source": ["type": "base64"]]], uuid: "u3", at: 2),
            F.user(blocks: [F.text("<system-reminder>reminderword</system-reminder>"), F.text("kept text")], uuid: "u4", at: 3),
            F.user(blocks: [F.text("with a result"), ["type": "tool_result", "tool_use_id": "t", "content": "x"]], uuid: "u5", at: 4),
            F.user("humanword", uuid: "u6", at: 5, extra: ["origin": ["kind": "human"], "turnOrigin": "human"])
        ])
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 5 && report.skipped == 1)
        let byReference = Dictionary(uniqueKeysWithValues: try store.records().map { (String($0.sourceReference.prefix(5)), $0) })
        #expect(byReference["s1/u1"]?.startedFrom == "some-app" && byReference["s1/u1"]?.text == "sdkword prompt")
        #expect(byReference["s1/u2"]?.text == "first part\nsecond part")
        #expect(byReference["s1/u3"]?.text == "" && byReference["s1/u3"]?.kind == .ownerTurn)
        #expect(byReference["s1/u4"]?.text == "kept text")
        #expect(byReference["s1/u5"] == nil)
        #expect(byReference["s1/u6"]?.kind == .ownerTurn)
    }

    @Test func aMissingFolderBranchOrEntrypointStaysMissing() throws {
        let line = F.json([
            "type": "user", "uuid": "u1", "sessionId": "s1", "timestamp": F.stamp(0), "cwd": "", "isSidechain": false,
            "message": ["role": "user", "content": "plainword"]
        ])
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [line])
        try store.ingest(from: adapter)
        let record = try #require(try store.records().first)
        #expect(record.workingFolder == nil && record.branch == nil && record.startedFrom == nil)
    }

    @Test func timestampsAreReadWithFractionsAndOffsets() {
        let parse = SessionTime.milliseconds
        #expect(parse("1970-01-01T00:00:00Z") == 0)
        #expect(parse("2026-03-01T10:00:00.250Z") == 1_772_359_200_250)
        #expect(parse("2026-03-01T10:00:00.5+02:00") == 1_772_352_000_500)
        #expect(parse("2024-02-29T23:59:59.999Z") == 1_709_251_199_999)
        #expect(parse("2026-03-01T10:00:00.1239-00:30") == 1_772_361_000_123)
        #expect(parse("0001-01-01T00:00:00Z") == -62_135_596_800_000)
        #expect(parse("9999-12-31T23:59:59.999Z") == 253_402_300_799_999)
        for bad in ["", "yesterday", "2026-13-01T00:00:00Z", "2026-03-01T10:00:00", "2026-03-01T10:00:00.Z", "2026-03-01T10:00:00Zx",
                    "2025-02-29T00:00:00Z", "1900-02-29T00:00:00Z", "2026-04-31T00:00:00Z", "2026-03-00T00:00:00Z", "2026-03-01T10:00:00+24:00"] {
            #expect(parse(bad) == nil, "\(bad)")
        }
    }

    // MARK: Finding files

    @Test func itFindsSessionsAndSubagentFilesAndNothingElse() throws {
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [F.user("a", uuid: "u1")])
        try sandbox.writeClaude("-work-alpha/s2.jsonl", [F.user("b", uuid: "u1", session: "s2")])
        try sandbox.writeClaude("-work-beta/s3.jsonl", [F.user("c", uuid: "u1", session: "s3")])
        try sandbox.writeClaude("-work-alpha/s1/subagents/agent-a.jsonl", [F.user("d", uuid: "g1", sidechain: true)])
        try sandbox.writeClaude("-work-alpha/s1/subagents/workflows/wf_1/agent-b.jsonl", [F.user("e", uuid: "g2", sidechain: true)])
        try sandbox.writeClaude("-work-alpha/subagents/agent-c.jsonl", [F.user("f", uuid: "g3", sidechain: true)])
        // Not session files.
        try sandbox.writeClaude("-work-alpha/s1/subagents/workflows/wf_1/journal.jsonl", [F.other("started")])
        try sandbox.writeClaude("-work-alpha/s1/tool-results/agent-x.jsonl", [F.other("started")])
        try sandbox.writeClaude("-work-alpha/notes.txt", ["words"])
        try sandbox.writeClaude("stray.jsonl", [F.other("started")])
        let outside = sandbox.path("outside.jsonl")
        try sandbox.appendClaude(F.user("g", uuid: "x") + "\n", toPath: outside)
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.claudeRoot.appendingPathComponent("-work-alpha/linked.jsonl").path, withDestinationPath: outside)

        let found = try adapter.inputs().map { String($0.id.dropFirst(sandbox.claudeRoot.path.count + 1)) }
        #expect(found == [
            "-work-alpha/s1.jsonl", "-work-alpha/s1/subagents/agent-a.jsonl",
            "-work-alpha/s1/subagents/workflows/wf_1/agent-b.jsonl", "-work-alpha/s2.jsonl",
            "-work-alpha/subagents/agent-c.jsonl", "-work-beta/s3.jsonl"
        ])
        #expect(try adapter.inputs().allSatisfy { $0.identity != nil && $0.size != nil })
    }

    @Test func aMissingRootHasNothingToRead() throws {
        #expect(try adapter.inputs().isEmpty)
        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    // MARK: Ids

    @Test func theSameItemIdInTwoSessionsKeepsBothRecords() throws {
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [
            F.user("first session", uuid: "same", session: "s1"),
            F.assistant(blocks: [F.tool("Read", id: "tool")], uuid: "same-a", session: "s1")
        ])
        try sandbox.writeClaude("-work-beta/s2.jsonl", [
            F.user("second session", uuid: "same", session: "s2"),
            F.assistant(blocks: [F.tool("Read", id: "tool")], uuid: "same-a", session: "s2")
        ])
        #expect(try store.ingest(from: adapter).inserted == 4)
        #expect(Set(try store.records().map(\.sourceReference)) 
            == [F.reference("same"), F.reference("same", session: "s2"), F.reference("same-a") + "/tool", F.reference("same-a", session: "s2") + "/tool"])
        #expect(try store.search("second").first?.sessionID == "s2")
    }

    @Test func aResumedSessionRepeatingEarlierLinesIsOneRecordEach() throws {
        let earlier = [F.user("original words", uuid: "u1"), F.assistant(blocks: [F.text("reply words")], uuid: "a1", at: 1)]
        try sandbox.writeClaude("-work-alpha/s1.jsonl", earlier)
        try sandbox.writeClaude("-work-alpha/s1-resumed.jsonl", earlier + [F.user("new words", uuid: "u2", at: 2)])
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 3)
        #expect(try store.count() == 3)
        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    // MARK: Re-reading and resuming

    @Test func ingestingAgainChangesNothing() throws {
        try writeSession()
        try store.ingest(from: adapter)
        let first = try store.records()
        #expect(try store.ingest(from: adapter) == IngestReport())
        #expect(try sandbox.store().ingest(from: ClaudeCodeAdapter(root: sandbox.claudeRoot)) == IngestReport())
        #expect(try store.records() == first)

        // Even after the saved positions are thrown away, the same records come out.
        try store.resetCursors(of: "claude-code")
        let again = try store.ingest(from: adapter)
        #expect(again.unchanged == first.count && again.inserted == 0 && again.updated == 0)
        #expect(try store.records() == first)
    }

    @Test func malformedLinesAreSkippedAndCountedNotFatal() throws {
        let noSession = F.json(["type": "user", "uuid": "u2", "timestamp": F.stamp(0), "message": ["role": "user", "content": "x"]])
        let noUUID = F.json(["type": "user", "sessionId": "s1", "timestamp": F.stamp(0), "message": ["role": "user", "content": "x"]])
        let badTime = F.json(["type": "user", "uuid": "u3", "sessionId": "s1", "timestamp": "noon", "message": ["role": "user", "content": "x"]])
        let noMessage = F.json(["type": "assistant", "uuid": "u4", "sessionId": "s1", "timestamp": F.stamp(0)])
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [
            F.user("first words", uuid: "u1"),
            "this is not json", "{\"type\": \"user\", \"uuid\": ", "[1, 2, 3]", "\"just a string\"", "{\"uuid\": \"u9\"}",
            noSession, noUUID, badTime, noMessage,
            "   ",
            F.other("system"),
            F.user("last words", uuid: "u5", at: 5)
        ])
        let report = try store.ingest(from: adapter)
        #expect(report.failed == 9 && report.skipped == 2 && report.inserted == 2 && report.failedInputs.isEmpty)
        #expect(try store.records().map(\.text) == ["first words", "last words"])
        // The bad lines are not counted again on the next run.
        #expect(try store.ingest(from: adapter) == IngestReport())
    }

    @Test func aGrowingFileResumesWhereItStoppedIncludingAHalfWrittenLine() throws {
        let first = F.user("first words", uuid: "u1")
        let second = F.assistant(blocks: [F.text("second words"), F.tool("Read", id: "t1")], uuid: "a1", at: 1)
        let third = F.user("third words", uuid: "u2", at: 2)
        let path = try sandbox.writeClaude("-work-alpha/s1.jsonl", [first, second])
        // The agent is in the middle of writing the third line.
        let split = third.index(third.startIndex, offsetBy: third.count / 2)
        try sandbox.appendClaude(String(third[..<split]), toPath: path)

        var report = try store.ingest(from: adapter)
        #expect(report.inserted == 3 && report.skipped == 0 && report.failed == 0)
        let stored = try #require(try store.cursor(of: "claude-code", inputID: path))
        #expect(stored.position == Int64((first + "\n" + second + "\n").utf8.count))

        try sandbox.appendClaude(String(third[split...]) + "\n" + F.other("last-prompt") + "\n", toPath: path)
        let other = try sandbox.store()
        report = try other.ingest(from: adapter)
        // Only what is new was read: nothing earlier counts as unchanged.
        #expect(report.inserted == 1 && report.unchanged == 0 && report.skipped == 1 && report.failed == 0)
        #expect(try other.records().map(\.text).filter { !$0.isEmpty } == ["first words", "second words", "third words"])

        try sandbox.appendClaude(F.user("fourth words", uuid: "u3", at: 3) + "\n", toPath: path)
        report = try other.ingest(from: adapter)
        #expect(report.inserted == 1 && report.unchanged == 0)
        #expect(try other.ingest(from: adapter) == IngestReport())
        #expect(try other.count() == 5)
    }

    @Test func aFileReplacedAtTheSamePathIsReadFromTheStartWithoutDuplicates() throws {
        let path = try sandbox.writeClaude("-work-alpha/s1.jsonl", [F.user("one words", uuid: "u1"), F.user("two words", uuid: "u2", at: 1)])
        try store.ingest(from: adapter)

        // A different file at the path: longer, so only its identity can tell.
        try FileManager.default.moveItem(atPath: path, toPath: sandbox.path("moved.jsonl"))
        try sandbox.writeClaude("-work-alpha/s1.jsonl", [
            F.user("one words", uuid: "u1"), F.user("two words", uuid: "u2", at: 1), F.user("three words", uuid: "u3", at: 2),
            F.user("four words", uuid: "u4", at: 3)
        ])
        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 2 && report.unchanged == 2)
        #expect(try store.count() == 4)
    }

    @Test func theAdapterStartsOverWhenTheSavedCursorDoesNotFitTheFile() throws {
        let lines = [F.user("one words", uuid: "u1"), F.user("two words", uuid: "u2", at: 1), F.user("three words", uuid: "u3", at: 2)]
        let path = try sandbox.writeClaude("-work-alpha/s1.jsonl", lines)
        var input = try SourceInput.file(path: path)
        let whole = try adapter.read(input, after: nil)
        #expect(whole.records.count == 3 && !whole.hasMore)
        let cursor = whole.next

        // Same file, nothing new: carries on and reads nothing.
        #expect(try adapter.read(input, after: cursor).records.isEmpty)

        // Another file at the path, longer than the saved position.
        try FileManager.default.removeItem(atPath: path)
        try sandbox.writeClaude("-work-alpha/s1.jsonl", lines + [F.user("four words", uuid: "u4", at: 3)])
        #expect(throws: (any Error).self) { try adapter.read(input, after: cursor) }
        input = try SourceInput.file(path: path)
        #expect(try adapter.read(input, after: cursor).records.count == 4)

        // The same file shortened: the saved position is past its end.
        let shortened = try sandbox.writeClaude("-work-alpha/s2.jsonl", lines)
        let shortInput = try SourceInput.file(path: shortened)
        let shortCursor = try adapter.read(shortInput, after: nil).next
        try Data().write(to: URL(fileURLWithPath: shortened))
        try sandbox.appendClaude(lines[0] + "\n", toPath: shortened)
        #expect(try ReadOnlyFile(path: shortened).identity == shortInput.identity)
        #expect(try adapter.read(shortInput, after: shortCursor).records.count == 1)

        // A cursor that does not say what it was saved for is not trusted either.
        #expect(try adapter.read(input, after: SourceCursor(position: 10)).records.count == 4)
    }

    @Test func aFileTruncatedAndRegrownPastTheSavedOffsetIsReadAgain() throws {
        let path = try sandbox.writeClaude("-work-alpha/s1.jsonl", [F.user("one words", uuid: "u1"), F.user("two words", uuid: "u2", at: 1)])
        try store.ingest(from: adapter)
        let saved = try #require(try store.cursor(of: "claude-code", inputID: path)).position
        let identityBefore = try ReadOnlyFile(path: path).identity

        // Emptied in place (same file, same inode) and written again with other
        // lines until it is longer than before.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 0)
        try handle.close()
        try sandbox.appendClaude([
            F.user("alpha words", uuid: "n1", at: 10), F.user("beta words", uuid: "n2", at: 11),
            F.user("gamma words", uuid: "n3", at: 12), F.user("delta words", uuid: "n4", at: 13)
        ].joined(separator: "\n") + "\n", toPath: path)
        #expect(try ReadOnlyFile(path: path).identity == identityBefore)
        #expect(try ReadOnlyFile(path: path).size() > saved)

        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 4 && report.failed == 0)
        #expect(try store.count() == 6)
        #expect(try store.search("delta").count == 1)
    }

    @Test func aLargeFileIsReadInSeveralBatches() throws {
        let filler = String(repeating: "lorem ipsum ", count: 120_000)
        let path = try sandbox.writeClaude("-work-alpha/s1.jsonl", (0..<6).map { F.user("word\($0) " + filler, uuid: "u\($0)", at: Double($0)) })
        let input = try SourceInput.file(path: path)
        let first = try adapter.read(input, after: nil)
        #expect(first.hasMore && first.records.count < 6)

        let report = try store.ingest(from: adapter)
        #expect(report.inserted == 6 && report.failed == 0)
        #expect(try store.ingest(from: adapter) == IngestReport())
        #expect(try store.search("word5").count == 1)
    }

    // MARK: Read-only

    @Test func theInputsAreByteIdenticalAfterIngest() throws {
        try writeSession()
        // Including a half-written last line and a file the adapter cannot parse.
        try sandbox.appendClaude("{\"type\": \"user\", \"uuid\"", toPath: sandbox.claudeRoot.appendingPathComponent("-work-alpha/s1.jsonl").path)
        try sandbox.writeClaude("-work-alpha/other.jsonl", ["garbage"])
        let before = try sandbox.claudeSnapshot()

        try store.ingest(from: adapter)
        try store.ingest(from: adapter)
        try store.resetCursors(of: "claude-code")
        try store.ingest(from: adapter)

        #expect(try sandbox.claudeSnapshot() == before)
        #expect(filesOpenForWriting(under: sandbox.claudeRoot).isEmpty)
        // And nothing was created beside them.
        #expect(Set(try sandbox.claudeSnapshot().keys) == Set(before.keys))
    }
}
