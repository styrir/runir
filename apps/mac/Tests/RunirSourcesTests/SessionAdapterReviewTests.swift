import CryptoKit
import Darwin
import Foundation
import Testing
import TestSupport
@testable import RunirSources

// One regression test or more for each finding of the session adapter review.
// All fixtures are invented.

/// The three session sources in one sandbox, each with its own root.
struct Sessions {
    let sandbox: Sandbox
    let store: ActivityStore
    init() throws {
        sandbox = try Sandbox()
        store = try sandbox.store()
    }

    var claudeRoot: URL { sandbox.claudeRoot }
    var codexRoot: URL { sandbox.root.appendingPathComponent("codex", isDirectory: true) }
    var piRoot: URL { sandbox.root.appendingPathComponent("pi", isDirectory: true) }
    var claude: ClaudeCodeAdapter { ClaudeCodeAdapter(root: claudeRoot) }
    var codex: CodexSessionAdapter { CodexSessionAdapter(root: codexRoot) }
    var pi: PiSessionAdapter { PiSessionAdapter(sessionsFolder: piRoot) }

    @discardableResult
    func write(_ lines: [String], _ name: String, in root: URL) throws -> String {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file.path
    }
    @discardableResult
    func writePi(_ lines: [String], session: String = "s1", folder: String = "--work-alpha--") throws -> String {
        try write(lines, "\(folder)/2026-12-15T10-00-00-000Z_\(session).jsonl", in: piRoot)
    }
    @discardableResult
    func writeClaude(_ lines: [String], _ name: String = "-work-alpha/s1.jsonl") throws -> String {
        try write(lines, name, in: claudeRoot)
    }
    @discardableResult
    func writeCodex(_ file: CodexFile, _ name: String = "rollout-a.jsonl") throws -> String {
        try write([String(file.text.dropLast())], name, in: codexRoot)
    }

    @discardableResult
    func ingestAll() throws -> IngestReport {
        var total = IngestReport()
        for report in [try store.ingest(from: claude), try store.ingest(from: codex), try store.ingest(from: pi)] {
            total.inserted += report.inserted
            total.updated += report.updated
            total.unchanged += report.unchanged
            total.forgotten += report.forgotten
            total.removed += report.removed
            total.skipped += report.skipped
            total.failed += report.failed
            total.unsupported += report.unsupported
            total.failedInputs += report.failedInputs
        }
        return total
    }

    /// What a store that never saw anything before would hold now.
    func freshRecords() throws -> [ActivityRecord] {
        let other = Self(sandbox: sandbox, store: try ActivityStore(
            directory: sandbox.root.appendingPathComponent("fresh-\(UUID().uuidString)", isDirectory: true)))
        try other.ingestAll()
        return try other.store.records()
    }
    private init(sandbox: Sandbox, store: ActivityStore) { (self.sandbox, self.store) = (sandbox, store) }

    /// Whether the word is anywhere a store file could show it.
    func leaks(_ word: String) throws -> Bool {
        try !store.search(word).isEmpty || sandbox.storeFilesContain(word.lowercased())
    }
}

/// Same file, same inode, other bytes.
func rewriteInPlace(_ path: String, _ text: String) throws {
    let handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
}

private let uuidA = "11111111-2222-4333-8444-555555555555"
private let uuidB = "66666666-7777-4888-9999-aaaaaaaaaaaa"
private let uuidC = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"

@Suite(.limited) struct SessionAdapterReviewTests {
    typealias F = ClaudeFixture
    let sessions: Sessions
    var store: ActivityStore { sessions.store }
    init() throws { sessions = try Sessions() }

    private func texts(_ kind: ActivityKind = .ownerTurn) throws -> [String] {
        try store.records().filter { $0.kind == kind }.map(\.text)
    }

    // MARK: 1. Attached files and skills in Pi

    private static let file = "<file name=\"/secret/pathword/notes.txt\">\nsentinelone body\n</file>\n"
    private static let skill = "<skill name=\"tidy\" location=\"/secret/pathword/SKILL.md\">\nReferences are relative to /secret.\n\nsentinelone\n</skill>"

    @Test(arguments: [
        (file + "what does this say", "what does this say"),
        (file + "<file name=\"/secret/pathword/two.png\"></file>\nand both", "and both"),
        (skill + "\n\nonly the hallway", "only the hallway"),
        (file, ""), (skill, ""),
        // The body has a closing tag of its own, so where it ends is a guess.
        ("<file name=\"/secret/pathword/a.xml\">\nx</file> sentinelone\n</file>\nquestion", ""),
        ("<file name=\"/secret/pathword/a.xml\">\nx</file> sentinelone <file name=\"b\">\n</file>\nquestion", ""),
        ("<skill name=\"tidy\" location=\"/secret/pathword\">\n</skill> sentinelone\n</skill>\n\nquestion", ""),
        // Cut short.
        ("<file name=\"/secret/pathword/a.txt\">\nsentinelone and no end", ""),
        // Ordinary markup is the owner's own.
        ("explain <file>this</file> tag", "explain <file>this</file> tag")
    ])
    func piIndexesNeitherAttachedFilesNorSkillBodies(_ prompt: String, _ kept: String) throws {
        try sessions.writePi([Pi.header("s1"), Pi.user("u1", prompt, at: base)])
        #expect(try store.ingest(from: sessions.pi).inserted == 1)
        #expect(try texts() == [kept])
        for word in ["sentinelone", "pathword"] { #expect(try !sessions.leaks(word), "\(word)") }
    }

    // MARK: 2. Harness text and delegated tasks

    @Test(arguments: [
        ("genuine question\n<system-reminder>sentinelone</system-reminder>", "genuine question"),
        ("<system-reminder>sentinelone</system-reminder>\ngenuine question", "genuine question"),
        ("<bash-input>ls docs</bash-input><bash-stdout>sentinelone</bash-stdout><bash-stderr></bash-stderr>", "ls docs"),
        ("genuine <task-notification>sentinelone", ""),
        ("<system-reminder>a </system-reminder> sentinelone</system-reminder> genuine", "")
    ])
    func claudeKeepsHarnessTextOutOfOwnerTurnsWhereverItIs(_ prompt: String, _ kept: String) throws {
        try sessions.writeClaude([F.user(prompt, uuid: "u1")])
        #expect(try store.ingest(from: sessions.claude).inserted == 1)
        #expect(try texts() == [kept])
        #expect(try !sessions.leaks("sentinelone"))
    }

    @Test func slashCommandsKeepOnlyWhatWasTyped() throws {
        try sessions.writeClaude([F.user(
            "<command-message>sentinelone</command-message>\n<command-name>/tidy</command-name>\n<command-args>the hallway</command-args>", uuid: "u1")])
        try store.ingest(from: sessions.claude)
        #expect(try texts().first?.split(whereSeparator: \.isWhitespace) == ["/tidy", "the", "hallway"])
    }

    @Test func harnessTextIsFilteredFromAgentRepliesToo() throws {
        try sessions.writeClaude([F.assistant(blocks: [F.text("reply words <system-reminder>sentinelone</system-reminder>")], uuid: "a1")])
        try sessions.writePi([Pi.header("s1"), Pi.assistant("a1", text: "reply words <t3_context version=\"1\">sentinelone</t3_context>", at: base, written: base)])
        try sessions.ingestAll()
        #expect(try texts(.agentTurn) == ["reply words", "reply words"])
        #expect(try !sessions.leaks("sentinelone"))
    }

    @Test(arguments: ["isMeta", "hookText", "isSidechain", "isCompactSummary"])
    func aProvenanceFlagOfTheWrongTypeIsNotReadAsFalse(_ flag: String) throws {
        try sessions.writeClaude([F.user("sentinelone", uuid: "u1", extra: [flag: "true"])])
        let report = try store.ingest(from: sessions.claude)
        #expect(report.failed == 1 && report.inserted == 0)
        #expect(try !sessions.leaks("sentinelone"))
    }

    @Test func delegatedTasksAndRepliesAreEventsWithoutText() throws {
        try sessions.writeClaude([F.assistant(blocks: [F.tool("Agent", id: "t1", input: ["prompt": "sentinelone"])], uuid: "a1")])
        try sessions.writeClaude([
            F.user("sentinelone", uuid: "g1", at: 1, sidechain: true),
            F.assistant(blocks: [F.text("sentineltwo"), F.tool("prompt", id: "t2")], uuid: "g2", at: 2, sidechain: true)
        ], "-work-alpha/s1/subagents/agent-one.jsonl")
        var child = CodexFile()
        child.header(id: "child", session: "root", parent: "root")
        child.owner("sentinelone", at: 1)
        child.agent("sentineltwo", at: 2)
        try sessions.writeCodex(child)
        try sessions.ingestAll()

        for word in ["sentinelone", "sentineltwo"] { #expect(try !sessions.leaks(word), "\(word)") }
        let work = try store.records().filter { $0.kind == .subagentWork }
        // A tool that happens to be called "prompt" is not taken for the task.
        #expect(work.filter { $0.source == "claude-code" }.map { $0.detail ?? "" }.sorted() == ["delegated prompt", "delegated reply", "prompt"])
        #expect(work.filter { $0.source == "codex" }.map(\.detail) == ["delegated prompt", "delegated reply"])
        #expect(work.allSatisfy { $0.text.isEmpty && $0.workingFolder != nil && $0.sessionID != nil })
    }

    // MARK: 3. Numbers that do not fit

    @Test func anAbsurdPiTimestampIsOneBadLineNotACrash() throws {
        func line(_ stamp: String) -> String {
            "{\"type\":\"message\",\"id\":\"x\",\"timestamp\":\"\(Pi.iso(base))\",\"message\":{\"role\":\"user\",\"timestamp\":\(stamp),\"content\":\"words\"}}"
        }
        try sessions.writePi([Pi.header("s1")] + ["1e100", "-1e100", "-5", "9223372036854775807", "true", "\"soon\""].map(line) + [Pi.user("u1", "fine", at: base)])
        let report = try store.ingest(from: sessions.pi)
        #expect(report.failed == 6 && report.inserted == 1)
    }

    @Test func aNegativeSavedPositionStartsOver() throws {
        try sessions.writeCodex(.session())
        try sessions.writePi(aSession)
        try sessions.writeClaude([F.user("words", uuid: "u1")])
        func check(_ adapter: some SourceAdapter) throws {
            let input = try #require(try adapter.inputs().first)
            let whole = try adapter.read(input, after: nil)
            var cursor = whole.next
            cursor = cursor.moved(to: -5)
            #expect(try adapter.read(input, after: cursor).records == whole.records)
        }
        try check(sessions.claude)
        try check(sessions.codex)
        try check(sessions.pi)
    }

    // MARK: 4. Only files inside the root

    @Test(arguments: ["file", "folder", "fifo"])
    func aFileSwappedAfterListingIsNotRead(_ swap: String) throws {
        func check(_ adapter: some SourceAdapter) throws {
            let input = try #require(try adapter.inputs().first)
            let outside = sessions.sandbox.path("outside-\(UUID().uuidString)")
            let folder = (input.id as NSString).deletingLastPathComponent
            switch swap {
            case "file":
                try FileManager.default.moveItem(atPath: input.id, toPath: outside)
                try FileManager.default.createSymbolicLink(atPath: input.id, withDestinationPath: outside)
            case "folder":
                // The very same file, but now reached through a link out of the root.
                try FileManager.default.moveItem(atPath: folder, toPath: outside)
                try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: outside)
            default:
                try FileManager.default.removeItem(atPath: input.id)
                #expect(mkfifo(input.id, 0o600) == 0)
            }
            #expect(throws: (any Error).self) { try adapter.read(input, after: nil) }
            #expect(try adapter.inputs().allSatisfy { $0.id != input.id })
        }
        try sessions.writeClaude([F.user("words", uuid: "u1")])
        try sessions.writeCodex(.session(), "2026/rollout-a.jsonl")
        try sessions.writePi(aSession)
        try check(sessions.claude)
        try check(sessions.codex)
        try check(sessions.pi)
    }

    // MARK: 5. Forks in Pi

    private func fork(of parent: String, in folder: String = "/work/beta", own: [String] = []) -> [String] {
        [Pi.json(["type": "session", "version": 3, "id": "child", "timestamp": Pi.iso(base + 5_000), "cwd": folder, "parentSession": parent]),
         Pi.user("u1", "walrus question", at: base + 1_000),
         Pi.assistant("a1", text: "heron answer", tools: [("c1", "bash")], at: base + 2_000, written: base + 3_000)] + own
    }
    private func parentSession(_ id: String = "parent") -> [String] {
        [Pi.header(id), Pi.user("u1", "walrus question", at: base + 1_000),
         Pi.assistant("a1", text: "heron answer", tools: [("c1", "bash")], at: base + 2_000, written: base + 3_000)]
    }

    @Test func aPiForkDoesNotBringBackWhatWasForgotten() throws {
        let parent = try sessions.writePi(parentSession(), session: "parent")
        try store.ingest(from: sessions.pi)
        #expect(try store.forget(.source("pi")).removed == 3)
        try sessions.writePi(fork(of: parent, own: [Pi.user("u2", "puffin followup", at: base + 6_000)]), session: "child", folder: "--work-beta--")
        let report = try store.ingest(from: sessions.pi)
        // Three from the parent, which is read again, and their three copies.
        #expect(report.inserted == 1 && report.forgotten == 6)
        #expect(try store.records().map(\.text) == ["puffin followup"])
    }

    /// Whichever file is read first, earlier work is counted once and belongs to the original.
    @Test(arguments: ["--a--", "--z--"], [true, false])
    func aPiForkOnlyAddsItsOwnWork(_ childFolder: String, _ childFirst: Bool) throws {
        let path = sessions.piRoot.appendingPathComponent("--m--/2026-12-15T10-00-00-000Z_parent.jsonl").path
        let child = fork(of: path, own: [Pi.user("u2", "puffin followup", at: base + 6_000)])
        if childFirst {
            try sessions.writePi(child, session: "child", folder: childFolder)
            try store.ingest(from: sessions.pi)
            // Without its parent the copy is all there is, and it counts once.
            #expect(try store.count() == 4)
        }
        try sessions.writePi(parentSession(), session: "parent", folder: "--m--")
        try sessions.writePi(child, session: "child", folder: childFolder)
        try store.ingest(from: sessions.pi)
        let records = try store.records()
        #expect(records.count == 4)
        #expect(records.filter { $0.sessionID == "parent" && $0.workingFolder == "/work/alpha" }.count == 3)
        #expect(records.filter { $0.sessionID == "child" }.map(\.text) == ["puffin followup"])
        #expect(try sessions.freshRecords() == records)
        try store.resetCursors(of: "pi")
        let replay = try store.ingest(from: sessions.pi)
        #expect(replay.updated == 0 && replay.inserted == 0)
    }

    @Test func aPathNamedInAHeaderIsNeverOpened() throws {
        // A named pipe would block whoever opened it, and a session would be read.
        let outside = sessions.sandbox.path("outside.jsonl")
        try Data((parentSession("elsewhere") + [Pi.user("u9", "sentinelone", at: base)]).joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: outside))
        try sessions.writePi(fork(of: outside), session: "child")
        try store.ingest(from: sessions.pi)
        #expect(try store.count() == 3 && store.search("sentinelone").isEmpty)
    }

    @Test func unrelatedPiSessionsMayUseTheSameShortId() throws {
        try sessions.writePi([Pi.header("s1"), Pi.user("same", "one", at: base)], session: "s1")
        try sessions.writePi([Pi.header("s2"), Pi.user("same", "two", at: base + 9)], session: "s2")
        #expect(try store.ingest(from: sessions.pi).inserted == 2)
    }

    // MARK: 6. Identity in Codex

    /// Nothing but the file tells these apart: the same name in two folders,
    /// the same line numbers and times, and no ids anywhere.
    @Test(arguments: [true, false]) func codexFilesWithoutASessionIdStayApart(_ hasHeader: Bool) throws {
        for folder in ["one", "two"] {
            var file = CodexFile()
            hasHeader ? file.line("session_meta", ["cwd": "/work/\(folder)"], at: 0) : file.line("world_state", [:], at: 0)
            file.owner("question \(folder)", at: 1)
            file.line("response_item", ["type": "function_call", "name": "shell"], at: 2)
            file.line("event_msg", ["type": "item_completed", "item": ["type": "UserMessage", "content": [["type": "text", "text": "nameless \(folder)"]]]], at: 3)
            try sessions.writeCodex(file, "\(folder)/rollout-a.jsonl")
        }
        let report = try store.ingest(from: sessions.codex)
        #expect(report.inserted == 6 && report.updated == 0 && report.unchanged == 0 && report.failed == (hasHeader ? 2 : 0))
        let bySession = Dictionary(grouping: try store.records(), by: \.sessionID)
        #expect(bySession.count == 2 && bySession.values.allSatisfy { $0.count == 3 } && bySession[nil] == nil)
        #expect(try store.forget(.timeMs(CodexFile.ms(0)..<CodexFile.ms(9))).removed == 6)
        try store.resetCursors(of: "codex")
        #expect(try store.ingest(from: sessions.codex).forgotten == 6)
    }

    @Test func aBadCodexHeaderDoesNotBlockAGoodOne() throws {
        var file = CodexFile()
        file.line("session_meta", ["id": "two\nlines", "cwd": "/work/bad"], at: 0)
        file.header(id: "good")
        file.owner("words", at: 1)
        try sessions.writeCodex(file)
        let report = try store.ingest(from: sessions.codex)
        #expect(report.failed == 1)
        let record = try #require(try store.records().first)
        #expect(record.sessionID == "good" && record.workingFolder == "/work/alpha")
    }

    @Test func aRenumberedCodexItemStaysForgotten() throws {
        func file(extra: Bool) -> CodexFile {
            var file = CodexFile()
            file.header(id: "thread")
            if extra { file.line("event_msg", ["type": "token_count"], at: 0) }
            file.line("event_msg", [
                "type": "item_completed", "thread_id": "thread", "started_at_ms": CodexFile.ms(1), "completed_at_ms": CodexFile.ms(2),
                "item": ["type": "UserMessage", "id": "item-x", "content": [["type": "text", "text": "walrus question"]]]
            ], at: 2)
            return file
        }
        try sessions.writeCodex(file(extra: false))
        try store.ingest(from: sessions.codex)
        #expect(try store.forget(.source("codex")).removed == 1)
        try sessions.writeCodex(file(extra: true))
        let report = try store.ingest(from: sessions.codex)
        #expect(report.forgotten == 1 && report.inserted == 0)
    }

    // MARK: 7. Files rewritten in place

    /// The header and an early item change while every length, and the end of
    /// what was read, stay the same.
    @Test func anEarlyEditUnderAnUnchangedEndIsNoticed() throws {
        let tail = String(repeating: "z", count: 9_000)
        func pi(_ name: String) -> [String] {
            [Pi.header(name, cwd: "/\(name)"), Pi.user("e1", "early \(name)", at: base), Pi.user("e2", tail, at: base + 1)]
        }
        func claude(_ name: String) -> [String] {
            [F.other("system"), F.user("head", uuid: "u0"), F.user(tail, uuid: "t0"), F.user("early \(name)", uuid: "u1", at: 1), F.user(tail, uuid: "u2", at: 2)]
        }
        func codex(_ name: String) -> [String] {
            var file = CodexFile()
            file.header(id: "thread")
            file.owner(tail, at: 1)
            file.owner("early \(name)", at: 2)
            file.owner(tail, at: 3)
            return [String(file.text.dropLast())]
        }
        let files = [(try sessions.writePi(pi("AA")), pi), (try sessions.writeClaude(claude("AA")), claude),
                     (try sessions.writeCodex(CodexFile()), codex)]
        try rewriteInPlace(files[2].0, codex("AA").joined() + "\n")
        try sessions.ingestAll()

        let added = [Pi.user("c", "added", at: base + 2), F.user("added", uuid: "u3", at: 3), nil]
        for ((path, lines), more) in zip(files, added) {
            try rewriteInPlace(path, (lines("BB") + [more].compactMap { $0 }).joined(separator: "\n") + "\n")
        }
        try sessions.ingestAll()
        let fresh = try sessions.freshRecords()
        // Everything a fresh scan finds is there, and the same.
        let stored = Dictionary(uniqueKeysWithValues: try store.records().map { ($0.id, $0) })
        for record in fresh { #expect(stored[record.id] == record) }
        #expect(try store.search("BB").count == 3)
        #expect(try store.search("added").allSatisfy { $0.workingFolder != "/AA" })
    }

    // MARK: 8. Fingerprints after Forget

    @Test func noHashOfForgottenWordsIsLeftBehind() throws {
        let paths = [
            try sessions.writeClaude([F.user("short secret", uuid: "u1")]),
            try sessions.writePi([Pi.header("s1"), Pi.user("u1", "short secret", at: base)]),
            try sessions.writeCodex({ var f = CodexFile(); f.header(id: "t"); f.owner("short secret", at: 1); return f }())
        ]
        try sessions.ingestAll()
        for source in ["claude-code", "codex", "pi"] as [SourceID] { #expect(try store.forget(.source(source)).removed == 1) }

        /// Hashes someone could make who guesses the message and knows the rest.
        func guesses(_ path: String) throws -> [String] {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            return [bytes.suffix(256), bytes.prefix(256), bytes].map { SHA256.hash(data: $0).prefix(16).map { String(format: "%02x", $0) }.joined() }
        }
        for round in ["right after", "after reading the sources again"] {
            for path in paths {
                for guess in try guesses(path) { #expect(try !sessions.sandbox.storeFilesContain(guess), "\(round)") }
            }
            #expect(try sessions.ingestAll().inserted == 0)
        }
    }

    @Test func afterForgetACursorKeepsNothingFromItsFile() throws {
        let kept = try sessions.writePi([Pi.header("s1", cwd: "/work/keptfolder"), Pi.user("u1", "kept", at: base)], session: "s1")
        let touched = try sessions.writePi([Pi.header("s2", cwd: "/work/gonefolder"), Pi.user("u2", "secret", at: base + 60_000)], session: "s2")
        try store.ingest(from: sessions.pi)
        func cursor(_ path: String) throws -> SourceCursor? { try store.cursor(of: "pi", inputID: path) }
        /// Known by device and inode alone, with nothing else from the file.
        func isBare(_ path: String) throws -> Bool {
            guard let bare = try SourceInput.file(path: path).bareID, try cursor(path) == nil, let found = try cursor(bare) else { return false }
            return found.stamp != nil && found.state == nil && found.digest == nil
        }
        func rows() throws -> String { try store.reading { try $0.query("SELECT * FROM cursors") { row in (0..<8).map { row.text($0) ?? "" }.joined(separator: " ") } }.joined(separator: "\n") }
        #expect(try cursor(kept)?.digest != nil && sessions.sandbox.storeFilesContain("gonefolder"))

        #expect(try store.forget(.timeMs(base + 60_000..<base + 60_001)).removed == 1)
        #expect(try cursor(touched) == nil && !isBare(touched) && isBare(kept))
        #expect(try !rows().contains("_s1") && !rows().contains("_s2") && !rows().contains("work-alpha"))
        #expect(try !sessions.sandbox.storeFilesContain("gonefolder"))
        // Only the file it came from is read again, and that brings nothing back.
        let replay = try store.ingest(from: sessions.pi)
        #expect(replay.forgotten == 1 && replay.unchanged == 0 && replay.inserted == 0)
        #expect(try isBare(touched) && !sessions.sandbox.storeFilesContain("gonefolder"))
        #expect(try !rows().contains("_s2") && !rows().contains("work-alpha") && !sessions.sandbox.storeFilesContain("z_s2"))
        #expect(try store.ingest(from: sessions.pi) == IngestReport())

        for (path, id) in [(kept, "u3"), (touched, "u4")] {
            try sessions.sandbox.appendClaude(Pi.user(id, "more", at: base + 90_000) + "\n", toPath: path)
        }
        let report = try store.ingest(from: sessions.pi)
        #expect(report.inserted == 2 && report.unchanged == 1 && report.forgotten == 1)
        #expect(try store.records().map(\.workingFolder) == ["/work/keptfolder", "/work/keptfolder", "/work/gonefolder"]
            || store.records().map(\.workingFolder) == ["/work/keptfolder", "/work/gonefolder", "/work/keptfolder"])
        #expect(try cursor(kept)?.digest != nil && cursor(kept)?.state != nil && isBare(touched))
        // One cursor per file, whichever name it goes by.
        #expect(try store.reading { try $0.integer("SELECT count(*) FROM cursors") } == 2)
    }

    // MARK: 9. Copies in Claude Code

    @Test(arguments: ["-work-alpha/a.jsonl", "-work-alpha/z.jsonl"])
    func aClaudeForkUnderANewSessionIsNotNewWork(_ forkFile: String) throws {
        let fork = String(forkFile.dropFirst("-work-alpha/".count).dropLast(".jsonl".count))
        func history(_ session: String) -> [String] {
            [F.user("walrus question", uuid: uuidA, session: session), F.assistant(blocks: [F.text("heron answer"), F.tool("Read", id: "t1")], uuid: uuidB, session: session, at: 1)]
        }
        try sessions.writeClaude(history("m"), "-work-alpha/m.jsonl")
        try sessions.writeClaude(
            [F.json(["type": "derived-from", "sessionId": fork, "v": 1, "sessions": [["type": "claude_code_session", "id": "m", "via": "fork"]]])]
                + history(fork) + [F.user("puffin followup", uuid: uuidC, session: fork, at: 2)], forkFile)
        try store.ingest(from: sessions.claude)
        let records = try store.records()
        #expect(records.count == 4)
        #expect(records.filter { $0.sessionID == "m" }.count == 3 && records.filter { $0.sessionID == fork }.map(\.text) == ["puffin followup"])

        try store.resetCursors(of: "claude-code")
        let replay = try store.ingest(from: sessions.claude)
        #expect(replay.updated == 0 && replay.inserted == 0)
        #expect(try store.records() == records)
    }

    @Test func aSidechainCopyNeverTurnsTheOwnersTurnIntoSubagentWork() throws {
        // The copy sorts before the original in one project, and after it in the other.
        for (project, copy) in [("-a", "s1/subagents/agent-x.jsonl"), ("-b", "0/subagents/agent-x.jsonl")] {
            let session = "s\(project)"
            let name = project == "-a" ? "s1.jsonl" : "\(session).jsonl"
            try sessions.writeClaude([F.user("sentinelone", uuid: "u1", session: session)], "\(project)/\(name)")
            try sessions.writeClaude([F.user("sentinelone", uuid: "u1", session: session, sidechain: true)], "\(project)/\(copy)")
        }
        try store.ingest(from: sessions.claude)
        #expect(try store.records().map(\.kind) == [.ownerTurn, .ownerTurn])
        #expect(try store.records().allSatisfy { if case .file(let path, _)? = $0.original { !path.contains("agent-") } else { false } })
        try store.resetCursors(of: "claude-code")
        #expect(try store.ingest(from: sessions.claude).updated == 0)
    }

    @Test func repeatedLinesPointAtTheOriginalHoweverTheyAreRead() throws {
        let line = F.user("walrus question", uuid: "u1")
        try sessions.writeClaude([line, F.user("second", uuid: "u2", at: 1), line], "-work-alpha/s1.jsonl")
        try sessions.writeClaude([line], "-work-alpha/0-resumed.jsonl")
        try store.ingest(from: sessions.claude)
        let cold = try store.records()
        #expect(cold[0].original == .file(path: sessions.claudeRoot.appendingPathComponent("-work-alpha/s1.jsonl").path, offset: 0))
        // The same line once more, later on.
        try sessions.sandbox.appendClaude(line + "\n", toPath: sessions.claudeRoot.appendingPathComponent("-work-alpha/s1.jsonl").path)
        #expect(try store.ingest(from: sessions.claude).updated == 0)
        try store.resetCursors(of: "claude-code")
        #expect(try store.ingest(from: sessions.claude).updated == 0)
        #expect(try store.records() == cold)
    }

    @Test func unrelatedClaudeSessionsMayReuseAnId() throws {
        try sessions.writeClaude([F.user("one", uuid: uuidA, session: "s1")], "-a/s1.jsonl")
        try sessions.writeClaude([F.user("two", uuid: uuidA, session: "s2", at: 60)], "-b/s2.jsonl")
        #expect(try store.ingest(from: sessions.claude).inserted == 2)
    }

    // MARK: 10. Who a prompt came from

    @Test func claudePromptsSayWhereTheyCameFrom() throws {
        try sessions.writeClaude([
            F.user("typed", uuid: "u1", at: 1, extra: ["promptSource": "typed"]),
            F.user("typed", uuid: "u2", at: 2, entrypoint: "some-app", extra: ["origin": ["kind": "human"], "turnOrigin": "human", "promptSource": "sdk"]),
            F.user("app", uuid: "u3", at: 3, entrypoint: "some-app", extra: ["turnOrigin": "sdk", "promptSource": "sdk"]),
            F.user("app", uuid: "u4", at: 4, entrypoint: "sdk-ts"),
            F.user("unknown", uuid: "u5", at: 5),
            F.user("unknown", uuid: "u6", at: 6, extra: ["origin": ["kind": "human"], "turnOrigin": "sdk"]),
            F.user("[T3 Code: the agent in T3 thread \"x\" sent this message, not the user.]\n\nsentinelone", uuid: "u7", at: 7, extra: ["turnOrigin": "sdk"]),
            F.user("Act as the review sub-agent for this task.\n\nsentinelone", uuid: "u8", at: 8, extra: ["turnOrigin": "sdk"])
        ])
        try store.ingest(from: sessions.claude)
        let records = try store.records()
        #expect(records.prefix(6).allSatisfy { $0.kind == .ownerTurn && $0.promptOrigin?.rawValue == $0.text && !$0.isAutomatedPrompt })
        #expect(records.suffix(2).allSatisfy { $0.kind == .subagentWork && $0.promptOrigin == .parentAgent && $0.isAutomatedPrompt && $0.text.isEmpty })
        #expect(try !sessions.leaks("sentinelone"))
        // A consumer can still tell which app it was.
        #expect(records[2].startedFrom == "some-app")
    }

    /// A prompt sent while the agent is at work is not a `user` line.
    @Test func claudePromptsThatHadToWaitAreNotLost() throws {
        func queued(_ text: String, _ uuid: String, at seconds: Double, _ more: [String: Any] = [:], line: [String: Any] = [:]) -> String {
            F.json([
                "type": "attachment", "uuid": uuid, "sessionId": "s1", "timestamp": F.stamp(seconds), "cwd": F.folder,
                "isSidechain": false, "entrypoint": "some-app",
                "attachment": ["type": "queued_command", "commandMode": "prompt", "prompt": text, "timestamp": F.stamp(seconds - 5)].merging(more) { $1 }
            ].merging(line) { $1 })
        }
        try sessions.writeClaude([
            queued("unknown", "q0", at: 10, line: ["entrypoint": "cli"]),
            F.user("app", uuid: "u1", at: 20, entrypoint: "some-app", extra: ["turnOrigin": "sdk"]),
            queued("app", "q1", at: 30),
            queued("typed", "q2", at: 40, ["origin": ["kind": "human"], "humanTurn": true]),
            queued("sentinelone", "q3", at: 50, ["commandMode": "task-notification", "origin": ["kind": "task-notification"]]),
            queued("sentinelone", "q4", at: 60, ["origin": ["kind": "peer"], "isMeta": true]),
            queued("sentinelone", "q5", at: 70, line: ["agentId": "a", "isSidechain": true]),
            queued("sentinelone", "q6", at: 80, ["commandMode": "a-new-mode"]),
            F.other("attachment", ["attachment": ["type": "date"]])
        ])
        let report = try store.ingest(from: sessions.claude)
        #expect(report.inserted == 5 && report.skipped == 3 && report.unsupported == 1 && report.failed == 0)
        let records = try store.records()
        #expect(records.prefix(4).allSatisfy { $0.kind == .ownerTurn && $0.promptOrigin?.rawValue == $0.text })
        // From when it was sent, not from when the agent got to it.
        #expect(records.map(\.startMs) == [5, 20, 25, 35, 65].map(F.milliseconds))
        #expect(records.last?.kind == .subagentWork && records.last?.promptOrigin == .parentAgent)
        #expect(try !sessions.leaks("sentinelone"))
    }

    /// An agent's file with no sidechain flag is still an agent's.
    @Test func anAgentFileWithoutTheFlagIsNotTheOwner() throws {
        let line = F.user("sentinelone", uuid: "u1").replacingOccurrences(of: "\"isSidechain\":false,", with: "")
        #expect(!line.contains("isSidechain"))
        try sessions.writeClaude([line], "-work-alpha/s1/subagents/agent-one.jsonl")
        try store.ingest(from: sessions.claude)
        #expect(try store.records().map(\.kind) == [.subagentWork])
        #expect(try store.records().map(\.promptOrigin) == [.parentAgent])
    }

    /// Header fields, the expected origin, whether it is automated, and whether
    /// what was said may be searched.
    @Test(arguments: [
        (["source": "cli", "thread_source": "user"], "typed", false, true),
        (["source": "vscode", "thread_source": "user"], "app", false, true),
        (["source": "vscode"], "app", false, true),
        (["source": "exec"], "app", true, false),
        (["source": "vscode", "thread_source": "automation"], "app", true, false),
        ([:], "unknown", false, true),
        (["thread_source": "subagent"], "parent-agent", true, false),
        (["nested": "subagent"], "parent-agent", true, false),
        // A parent on its own does not say who asked.
        (["parent_thread_id": "p", "source": "vscode"], "unknown", false, false)
    ] as [([String: String], String, Bool, Bool)])
    func codexPromptsSayWhereTheyCameFrom(_ fields: [String: String], _ origin: String, _ automated: Bool, _ searchable: Bool) throws {
        var header: [String: Any] = ["id": "t", "session_id": "t", "cwd": "/work/alpha", "originator": "Some App"]
        for (key, value) in fields { if key == "nested" { header["source"] = [value: ["thread_spawn": ["depth": 1]]] } else { header[key] = value } }
        var file = CodexFile()
        file.line("session_meta", header, at: 0)
        file.owner("sentinelone", at: 1)
        file.agent("sentineltwo", at: 2)
        try sessions.writeCodex(file)
        try store.ingest(from: sessions.codex)
        let records = try store.records()
        #expect(records.map { $0.promptOrigin?.rawValue } == [origin, nil])
        #expect(records[0].isAutomatedPrompt == automated)
        #expect(records[0].kind == (automated ? .subagentWork : .ownerTurn))
        #expect(records[0].startedFrom == "Some App")
        #expect(try sessions.leaks("sentinelone") == searchable)
        // What an automated run answered is the agent's own work, unless another agent asked.
        #expect(try sessions.leaks("sentineltwo") == (origin != "parent-agent" && (searchable || automated)))
    }

    @Test func piCannotTellWhoTypedExceptWhenAnAgentSaysSo() throws {
        try sessions.writePi([
            Pi.header("s1"), Pi.user("u1", "plain words", at: base),
            Pi.user("u2", "[T3 Code: the agent in T3 thread \"x\" sent this message, not the user.]\n\nsentinelone", at: base + 1)
        ])
        try store.ingest(from: sessions.pi)
        let records = try store.records()
        #expect(records.map(\.promptOrigin) == [.unknown, .parentAgent])
        #expect(records.map(\.kind) == [.ownerTurn, .subagentWork])
        #expect(try !sessions.leaks("sentinelone"))
    }

    /// What the adapters found reaches the timeline, through both ways of reading it.
    @Test func theTimelineCountsAllPromptsButDelegatedAndAutomatedOnes() throws {
        for (index, source) in ["cli", "vscode", "exec"].enumerated() {
            var file = CodexFile()
            file.line("session_meta", ["id": source, "source": source, "originator": source], at: 0)
            file.owner("words", at: 600 * index)
            try sessions.writeCodex(file, "\(source).jsonl")
        }
        try sessions.writePi([
            Pi.header("s1"), Pi.user("u1", "words", at: CodexFile.ms(1800)),
            Pi.user("u2", "[App: another agent sent this message, not the user.]\nwords", at: CodexFile.ms(2400))
        ])
        let folder = sessions.sandbox.root.appendingPathComponent("timeline", isDirectory: true)
        let range = Date(timeIntervalSince1970: 1_767_312_000)..<Date(timeIntervalSince1970: 1_767_398_400)
        func check(_ records: [ActivityRecord]) throws {
            #expect(records.sorted { $0.startMs < $1.startMs }.map(StretchBuilder.PromptOrigin.inferred) == [.owner, .app, .automated, .unknown, .parentAgent])
            var builder = StretchBuilder(timeZone: .gmt)
            try builder.replace(range: range, with: records)
            let summary = builder.day(containing: range.lowerBound).summary
            #expect(summary.ownerMinutesByOrigin == [.owner: 5, .app: 5, .unknown: 5] && summary.excludedPrompts == 0)
            #expect(summary.ownerMinutesByStartedFrom == ["cli": 5, "vscode": 5, nil: 5])
        }
        do {
            let store = try ActivityStore(directory: folder)
            try store.ingest(from: sessions.codex)
            try store.ingest(from: sessions.pi)
            try check(store.timelineRecords(in: range))
        }
        try check(ActivityStore.timelineSnapshot(directory: folder, time: range).0)
    }

    // MARK: Second review, must-fix 1: messages that are one wrapped block

    private static let note = "<agent-note from=\"w3\">sentinelone worker 3 is done</agent-note>"

    /// Two prompts and ten messages from a tool nobody listed, in each source.
    /// Claude Code even calls them typed: the tool types into its terminal.
    @Test(arguments: ["pi", "claude-code", "codex"]) func messagesAToolWroteAreNotPrompts(_ source: String) throws {
        let start = Int64(1_772_359_200_000)
        func text(_ index: Int) -> String { index == 0 ? "walrus question" : index == 11 ? "heron question" : Self.note }
        switch source {
        case "pi": try sessions.writePi([Pi.header("s1")] + (0..<12).map { Pi.user("u\($0)", text($0), at: start + Int64($0) * 600_000) })
        case "claude-code":
            try sessions.writeClaude((0..<12).map {
                F.user(text($0), uuid: "u\($0)", at: Double($0) * 600, extra: ["origin": ["kind": "human"], "turnOrigin": "human", "promptSource": "typed"])
            })
        default:
            var file = CodexFile()
            file.header(id: "t")
            for index in 0..<12 { file.owner(text(index), at: index * 299) }
            try sessions.writeCodex(file)
        }
        let report = source == "pi" ? try store.ingest(from: sessions.pi) : source == "codex" ? try store.ingest(from: sessions.codex) : try store.ingest(from: sessions.claude)
        #expect(report.inserted == 2 && report.unsupported == 10 && report.failed == 0)
        #expect(try texts() == ["walrus question", "heron question"])
        #expect(try !sessions.leaks("sentinelone"))

        var builder = StretchBuilder(timeZone: .gmt)
        let records = try store.records(), day = Date(timeIntervalSince1970: source == "codex" ? 1_767_312_000 : 1_772_323_200)
        try builder.replace(range: day..<day.addingTimeInterval(86_400), with: records)
        let summary = builder.day(containing: day).summary
        #expect(summary.ownerTurns == 2 && summary.ownerMinutesByOrigin.values.reduce(0, +) == 10)
    }

    /// What was sent, what is kept (nil: not a prompt), and whether it is
    /// reported as something unknown.
    @Test(arguments: [
        ("<new-tag>sentinelone</new-tag>", nil, true),
        ("  <a:b-c.d x=\"1\" y='2'>\nsentinelone\n</a:b-c.d>\n", nil, true),
        // It talks about itself, closed or not.
        ("<note>sentinelone <note>x</note> y</note>", nil, true), ("<note>sentinelone <note from=1> y</note>", nil, true),
        ("<one>sentinelone</one>\n<two>sentinelone</two>", nil, true),
        ("<system-reminder>x</system-reminder>\n<new-tag>sentinelone</new-tag>", nil, true),
        // Known ones are skipped without being reported.
        ("<system-reminder>sentinelone</system-reminder>", nil, false),
        // Beside real words there is a prompt, but whose words are whose is a guess.
        ("<new-tag>sentinelone</new-tag>\nand why?", "", true), ("and why?\n<new-tag>sentinelone</new-tag>", "", true),
        ("<one>sentinelone</one> against <one>sentinelone</one>", "", true),
        // A person's own markup.
        ("make <b>this</b> bold", "make <b>this</b> bold", false), ("a < b and b > c", "a < b and b > c", false),
        ("<T> is a type parameter", "<T> is a type parameter", false), ("<br> or <br/>?", "<br> or <br/>?", false),
        ("func id<T>(x: T)", "func id<T>(x: T)", false),
        // Typed wrappers stay typed, whatever is in them.
        ("<bash-input>echo '<b>x</b>'</bash-input>", "echo '<b>x</b>'", false), ("<bash-input><b>x</b></bash-input>", "<b>x</b>", false)
    ] as [(String, String?, Bool)])
    func aWrappedBlockIsNotThePersonsWords(_ prompt: String, _ kept: String?, _ isReported: Bool) throws {
        try sessions.writeClaude([F.user(prompt, uuid: "u1")])
        let report = try store.ingest(from: sessions.claude)
        #expect(try texts() == (kept.map { [$0] } ?? []))
        #expect(report.unsupported == (isReported ? 1 : 0) && report.failed == 0)
        #expect(try !sessions.leaks("sentinelone"))
    }

    @Test func wrappedRepliesAndTasksKeepTheirEvents() throws {
        try sessions.writeClaude([F.assistant(blocks: [F.text("<answer>walrus</answer>")], uuid: "a1")])
        try sessions.writeClaude([F.user("<task>sentinelone</task>", uuid: "g1", at: 1, sidechain: true)], "-work-alpha/s1/subagents/agent-one.jsonl")
        let report = try store.ingest(from: sessions.claude)
        #expect(report.inserted == 2 && report.unsupported == 0)
        #expect(try store.search("walrus").count == 1 && !sessions.leaks("sentinelone"))
    }

    // MARK: Second review: prompts nobody sent by hand

    /// The way the session was started says that no person was at it.
    @Test func promptsOfScriptedRunsAreNotTheOwners() throws {
        try sessions.writeClaude([
            F.user("sentinelone", uuid: "u1", at: 1, entrypoint: "sdk-cli", extra: ["turnOrigin": "sdk", "promptSource": "sdk"]),
            F.user("sentinelone", uuid: "u2", at: 2, entrypoint: "sdk-cli"),
            // A person, says the tool; and an app that people type into.
            F.user("walrus", uuid: "u3", at: 3, entrypoint: "sdk-cli", extra: ["origin": ["kind": "human"]]),
            F.user("heron", uuid: "u4", at: 4, entrypoint: "some-app", extra: ["turnOrigin": "sdk"])
        ])
        var file = CodexFile()
        file.line("session_meta", ["id": "t", "source": "exec", "originator": "some-app"], at: 0)
        file.owner("sentinelone", at: 1)
        file.agent("tern", at: 2)
        try sessions.writeCodex(file)
        try sessions.ingestAll()
        #expect(try !sessions.leaks("sentinelone"))
        let automated = try store.records().filter(\.isAutomatedPrompt)
        #expect(automated.count == 3 && automated.allSatisfy {
            $0.kind == .subagentWork && $0.detail == "automated prompt" && $0.promptOrigin == .app && $0.startedFrom != nil
        })
        #expect(try texts() == ["walrus", "heron"] && texts(.agentTurn) == ["tern"])
    }

    // MARK: Second review: new values in known places

    @Test func aSenderOrAttachmentNobodyKnowsIsReported() throws {
        func attachment(_ type: String?, _ uuid: String) -> String {
            var line: [String: Any] = ["type": "attachment", "uuid": uuid, "sessionId": "s1", "timestamp": F.stamp(0), "attachment": ["prompt": "sentinelone"]]
            if let type { line["attachment"] = ["type": type, "prompt": "sentinelone"] }
            return F.json(line)
        }
        try sessions.writeClaude([
            F.user("sentinelone", uuid: "u1", extra: ["turnOrigin": "person"]), F.user("sentinelone", uuid: "u2", extra: ["origin": ["kind": "owner"]]),
            attachment("queued_prompt", "q1"), attachment(nil, "q2"),
            // These are known not to be prompts.
            F.user("sentinelone", uuid: "u3", extra: ["turnOrigin": "scheduled"]), F.user("sentinelone", uuid: "u4", extra: ["origin": ["kind": "peer"]]),
            attachment("hook_success", "q3")
        ])
        let report = try store.ingest(from: sessions.claude)
        #expect(report.unsupported == 4 && report.skipped == 3 && report.inserted == 0 && report.failed == 0)
        #expect(try !sessions.leaks("sentinelone"))
    }

    // MARK: 11. What could not be read is counted

    @Test func aLayoutNobodyKnowsIsReportedNotHidden() throws {
        // The shape of an older Codex: no completed items, only plain messages.
        var old = CodexFile()
        old.header(id: "t")
        old.line("event_msg", ["type": "user_message", "message": "words"], at: 1)
        old.line("event_msg", ["type": "agent_message", "message": "words"], at: 2)
        try sessions.writeCodex(old)
        try sessions.writePi([Pi.json(["type": "session", "version": 9, "id": "s1", "timestamp": Pi.iso(base)]),
                              Pi.other("turn"), Pi.message("x", ["role": "robot", "timestamp": base, "content": "words"], base)])
        try sessions.writeClaude([F.other("message-v2")])
        #expect(try store.ingest(from: sessions.codex).unsupported == 2)
        #expect(try store.ingest(from: sessions.pi).unsupported == 3)
        #expect(try store.ingest(from: sessions.claude).unsupported == 1)
        #expect(try store.count() == 0)
    }

    @Test func aBrokenPartCostsOnlyItself() throws {
        var file = CodexFile()
        file.header(id: "t")
        func item(_ content: Any) -> [String: Any] {
            ["type": "item_completed", "started_at_ms": CodexFile.ms(1), "completed_at_ms": CodexFile.ms(2),
             "item": ["type": "UserMessage", "id": "i\(file.ordinal)", "content": content]]
        }
        file.line("event_msg", item([5, ["type": "text", "text": "kept one"]] as [Any]), at: 1)
        file.line("event_msg", item("not a list"), at: 2)
        file.line("response_item", ["type": "function_call", "call_id": "c"], at: 3)
        file.line("event_msg", item([["type": "image", "image_url": "x"]]), at: 4)
        try sessions.writeCodex(file)
        var report = try store.ingest(from: sessions.codex)
        #expect(report.failed == 3 && report.inserted == 2)

        try sessions.writePi([
            Pi.header("s1"), Pi.message("a", ["role": "user", "timestamp": base], base),
            Pi.message("b", ["role": "user", "timestamp": base, "content": [["type": "image", "data": "x"]]], base),
            Pi.message("c", ["role": "assistant", "timestamp": base, "content": [7, ["type": "text", "text": "kept two"]]], base)
        ])
        report = try store.ingest(from: sessions.pi)
        #expect(report.failed == 2 && report.inserted == 2)

        try sessions.writeClaude([
            F.user("x", uuid: "u1", extra: ["message": ["role": "user", "content": 5]]),
            F.user("x", uuid: "u2", extra: ["message": ["role": "user", "content": [7, ["type": "text", "text": "kept three"]]]])
        ])
        report = try store.ingest(from: sessions.claude)
        #expect(report.failed == 2 && report.inserted == 1)
        #expect(try store.search("kept").count == 3)
    }

    @Test(arguments: [#""unused":"\x""#, #""unused":1e"#, #""unused":01"#])
    func badJSONInAFieldNobodyReadsIsStillBad(_ broken: String) throws {
        let line = "{\"type\":\"model_change\",\"ordinal\":1,\"payload\":{},\(broken)}"
        for root in [(sessions.codexRoot, "a.jsonl"), (sessions.piRoot, "p/a.jsonl"), (sessions.claudeRoot, "p/a.jsonl")] { try sessions.write([line], root.1, in: root.0) }
        #expect(try sessions.ingestAll().failed == 3)
    }

    // MARK: 13. Folders that cannot be listed

    @Test func aFolderThatCannotBeListedIsReportedAndTheRestIsRead() throws {
        for name in ["shut", "open"] {
            try sessions.writeClaude([F.user(name, uuid: "u", session: name)], "\(name)/\(name).jsonl")
            try sessions.writeCodex({ var f = CodexFile(); f.header(id: name); f.owner(name, at: 1); return f }(), "\(name)/a.jsonl")
            try sessions.writePi([Pi.header(name), Pi.user("u", name, at: base + Int64(name.utf8.first!))], session: name, folder: name)
        }
        let shut = [sessions.claudeRoot, sessions.codexRoot, sessions.piRoot].map { $0.appendingPathComponent("shut").path }
        for path in shut { chmod(path, 0) }
        defer { for path in shut { chmod(path, 0o700) } }
        let report = try sessions.ingestAll()
        #expect(report.inserted == 3 && report.failedInputs == shut)

        for path in shut { chmod(path, 0o700) }
        #expect(try sessions.ingestAll().inserted == 3)
    }

    // MARK: 14. Times and folders

    @Test(arguments: ["2026-02-30T10:00:00.000Z", "2026-02-03T10:00:00.000+99:99", "2026-02-03T24:00:00Z", "2026-02-03T10:00:60Z", "2026-02-03 10:00:00Z", "2026-2-3T10:00:00Z"])
    func aDateThatDoesNotExistIsNotATime(_ stamp: String) throws {
        try sessions.writeClaude([F.user("x", uuid: "u1", extra: ["timestamp": stamp])])
        try sessions.writePi([Pi.header("s1"), Pi.json(["type": "message", "id": "u1", "timestamp": stamp, "message": ["role": "user", "content": "x"]])])
        var file = CodexFile()
        file.header(id: "t")
        file.raw(F.json(["type": "response_item", "ordinal": 1, "timestamp": stamp, "payload": ["type": "function_call", "name": "shell", "call_id": "c"]]))
        try sessions.writeCodex(file)
        let report = try sessions.ingestAll()
        #expect(report.failed == 3 && report.inserted == 0)
    }

    @Test func codexFollowsTheSessionToAnotherFolderAndKeepsTheBranch() throws {
        var file = CodexFile()
        file.header(id: "t", cwd: "/work/alpha")
        file.owner("first", at: 1)
        file.line("turn_context", ["cwd": "/work/beta", "turn_id": "u"], at: 2)
        file.owner("second", at: 3)
        file.line("turn_context", ["cwd": "/work/alpha", "turn_id": "v"], at: 4)
        file.owner("third", at: 5)
        // No time on the line itself, but the message has its own.
        file.raw(F.json(["type": "event_msg", "ordinal": 90, "payload": [
            "type": "item_completed", "started_at_ms": CodexFile.ms(6), "completed_at_ms": CodexFile.ms(7),
            "item": ["type": "AgentMessage", "id": "late", "content": [["type": "Text", "text": "fourth"]]]]]))
        try sessions.writeCodex(file)
        try store.ingest(from: sessions.codex)
        let records = try store.records()
        #expect(records.map(\.text) == ["first", "second", "third", "fourth"])
        #expect(records.map(\.workingFolder) == ["/work/alpha", "/work/beta", "/work/alpha", "/work/alpha"])
        // The branch is the first folder's.
        #expect(records.map(\.branch) == ["branchword", nil, "branchword", "branchword"])
        #expect(records.last?.startMs == CodexFile.ms(6) && records.last?.endMs == CodexFile.ms(7))
    }

    @Test func aTurnThatOnlyCallsToolsIsItsToolCallsInEverySource() throws {
        try sessions.writePi([Pi.header("s1"), Pi.assistant("a1", thinking: "x", tools: [("c1", "bash")], at: base, written: base + 1), Pi.assistant("a2", thinking: "x", at: base, written: base + 1)])
        try sessions.writeClaude([F.assistant(blocks: [F.thinking("x"), F.tool("Read", id: "t1")], uuid: "a1"), F.assistant(blocks: [F.thinking("x")], uuid: "a2")])
        let report = try sessions.ingestAll()
        #expect(report.inserted == 2 && report.failed == 0)
        #expect(try store.records().allSatisfy { $0.kind == .toolCall })
    }

    // MARK: 15. Labels

    @Test(arguments: ["two\nlines sentinelone", "with spaces sentinelone", String(repeating: "sentinelone", count: 40), ""])
    func aToolNameThatIsNotANameIsCountedNotCopied(_ name: String) throws {
        try sessions.writeClaude([F.assistant(blocks: [F.tool(name, id: "t1"), F.text("kept")], uuid: "a1")])
        try sessions.writePi([Pi.header("s1"), Pi.assistant("a1", text: "kept", tools: [("c1", name)], at: base, written: base)])
        var file = CodexFile()
        file.header(id: "t")
        file.tool(name, at: 1)
        file.agent("kept", at: 2)
        try sessions.writeCodex(file)
        let report = try sessions.ingestAll()
        #expect(report.failed == 3 && report.inserted == 3)
        #expect(try store.records().allSatisfy { $0.kind == .agentTurn } && !sessions.leaks("sentinelone"))
    }

    @Test func aFolderOrAppNameWithControlCharactersIsLeftOut() throws {
        try sessions.writeClaude([F.user("words", uuid: "u1", entrypoint: "app\nsentinelone", extra: ["cwd": "/work\u{0}sentinelone"])])
        let report = try store.ingest(from: sessions.claude)
        let record = try #require(try store.records().first)
        #expect(report.failed == 2 && record.workingFolder == nil && record.startedFrom == nil)
    }

    // MARK: 16. References

    @Test func oneItemsIdCannotPassForAnothers() throws {
        try sessions.writeClaude([
            // A line's id that looks like another line's tool call, and a call id
            // that looks like the stand-in for a missing one.
            F.assistant(blocks: [F.tool("Read", id: "t1")], uuid: "u1"),
            F.user("words", uuid: "u1#t1"),
            F.assistant(blocks: [["type": "tool_use", "name": "Read"], F.tool("Edit", id: "block0")], uuid: "u2", at: 1)
        ])
        try sessions.writePi([
            Pi.header("s1"),
            Pi.json(["type": "message", "id": "a1", "timestamp": Pi.iso(base), "message": [
                "role": "assistant", "timestamp": base,
                "content": [["type": "toolCall", "name": "read"], ["type": "toolCall", "name": "edit", "id": "0"]]]])
        ])
        let report = try sessions.ingestAll()
        #expect(report.inserted == 6 && report.updated == 0 && report.unchanged == 0)
    }

    @Test func aPiMessageWithoutAnIdStaysForgottenWhenTheHeaderChanges() throws {
        let message = Pi.json(["type": "message", "timestamp": Pi.iso(base), "message": ["role": "user", "timestamp": base, "content": "walrus"]])
        let path = try sessions.writePi([Pi.header("s1"), message])
        try store.ingest(from: sessions.pi)
        #expect(try store.forget(.source("pi")).removed == 1)
        try rewriteInPlace(path, Pi.header("s1", cwd: "/a/longer/folder/than/before") + "\n" + message + "\n")
        #expect(try store.ingest(from: sessions.pi).forgotten == 1)
        #expect(try store.count() == 0)
    }

    @Test func piMessagesWithoutAnyIdStayApartByFile() throws {
        let message = Pi.json(["type": "message", "timestamp": Pi.iso(base), "message": ["role": "user", "timestamp": base, "content": "walrus"]])
        for folder in ["one", "two"] { try sessions.writePi([message], folder: folder) }
        #expect(try store.ingest(from: sessions.pi).inserted == 2)
    }

    // MARK: 17. Work per scan

    @Test func aFileThatKeepsGrowingDoesNotHoldUpTheOthers() throws {
        func check(_ adapter: some SourceAdapter, _ path: String, _ line: String) throws {
            let input = try #require(try adapter.inputs().first)
            let before = try adapter.read(input, after: nil)
            try sessions.sandbox.appendClaude(line + "\n", toPath: path)
            // Listed before it grew, so it is read only that far.
            let batch = try adapter.read(input, after: nil)
            #expect(batch.records == before.records && !batch.hasMore)
            #expect(try adapter.read(try #require(try adapter.inputs().first), after: batch.next).records.count == 1)
        }
        try check(sessions.claude, try sessions.writeClaude([F.user("one", uuid: "u1")]), F.user("two", uuid: "u2", at: 1))
        try check(sessions.pi, try sessions.writePi([Pi.header("s1"), Pi.user("u1", "one", at: base)]), Pi.user("u2", "two", at: base + 1))
        var codex = CodexFile.session()
        let path = try sessions.writeCodex(codex), length = codex.text.count
        codex.owner("two", at: 9)
        try check(sessions.codex, path, String(codex.text.dropFirst(length).dropLast()))
    }

    // MARK: Gaps in the earlier tests

    @Test func aChangeBetweenReadingAndSavingIsNoticedNextTime() throws {
        let path = try sessions.writePi([Pi.header("s1", cwd: "/AA"), Pi.user("u1", "words", at: base)])
        let before = try adapterRead(path, after: nil)
        // The batch is in hand, but not saved yet, when the file changes under it.
        try rewriteInPlace(path, [Pi.header("s1", cwd: "/BB"), Pi.user("u1", "words", at: base), Pi.user("u2", "more", at: base + 1)].joined(separator: "\n") + "\n")
        let after = try adapterRead(path, after: before.next)
        #expect(after.start == 0 && after.records.map(\.workingFolder) == ["/BB", "/BB"])
    }
    private func adapterRead(_ path: String, after cursor: SourceCursor?) throws -> SourceBatch {
        try sessions.pi.read(.file(path: path, root: sessions.piRoot.path), after: cursor)
    }

    /// Reads a file of several hash blocks in pieces of every awkward size.
    @Test func anyChangeBeforeThePositionIsFoundWhateverTheSizes() throws {
        let block = 1 << 16
        for length in [1, block - 1, block, block + 1, 3 * block, 3 * block + 5] {
            let path = sessions.sandbox.path("log-\(length)")
            var bytes = Data((0..<length).map { UInt8($0 % 251) == 0x0A ? 0x0B : UInt8($0 % 251) })
            for index in stride(from: 999, to: length, by: 1000) { bytes[index] = 0x0A }
            bytes.append(0x0A)
            try bytes.write(to: URL(fileURLWithPath: path))
            func read(_ byteLimit: Int) throws -> SourceCursor {
                var cursor: SourceCursor?, more = true
                while more {
                    let scan = try ReadOnlyFile(path: path).scan(after: cursor, byteLimit: byteLimit)
                    #expect(scan.start == cursor?.position ?? 0)
                    (cursor, more) = (scan.cursor(), scan.hasMore)
                }
                return try #require(cursor)
            }
            let whole = try read(1 << 22)
            for limit in [7_000, block, block + 3] { #expect(try read(limit) == whole) }
            #expect(whole.position == Int64(length + 1))

            for index in Set([0, length / 2, length - 1]) {
                var changed = bytes
                changed[index] ^= 0x80
                try rewriteInPlace(path, "")
                try changed.write(to: URL(fileURLWithPath: path))
                #expect(try ReadOnlyFile(path: path).scan(after: whole).start == 0)
                // Put back as it was, only the times differ, and it is carried on from.
                try bytes.write(to: URL(fileURLWithPath: path))
                #expect(try ReadOnlyFile(path: path).scan(after: whole).start == whole.position)
                #expect(try ReadOnlyFile(path: path).scan(after: whole, format: 2).start == 0)
            }
        }
    }

    @Test func textOverTheLimitIsCutOnceAndTheSameWay() throws {
        let limit = ActivityRecord.maximumTextBytes
        // Two bytes each, starting at an odd place, so the limit falls inside one.
        let long = "x" + String(repeating: "é", count: limit)
        try sessions.writePi([Pi.header("s1"), Pi.user("u1", long, at: base)])
        try store.ingest(from: sessions.pi)
        let text = try #require(try store.records().first).text
        #expect(text.utf8.count == limit - 1 && long.hasPrefix(text))
        try store.resetCursors(of: "pi")
        #expect(try store.ingest(from: sessions.pi).unchanged == 1)
        #expect(try record("short", text: String(repeating: "y", count: limit)).text.utf8.count == limit)
    }

    /// Looked at while the file is open, not after.
    @Test func aFileIsOnlyEverOpenForReading() throws {
        let path = try sessions.writePi(aSession)
        let file = try ReadOnlyFile(.file(path: path, root: sessions.piRoot.path))
        #expect(try file.lines(from: 0).lines.count == aSession.count)
        let modes = openFiles().filter { $0.path == path }.map { fcntl($0.descriptor, F_GETFL) & O_ACCMODE }
        withExtendedLifetime(file) {}
        #expect(modes == [O_RDONLY])
    }

    @Test func aLineLongerThanABatchIsReadWhole() throws {
        let long = "walrus " + String(repeating: "lorem ", count: 1_000_000)
        try sessions.writeClaude([F.user(long, uuid: "u1"), F.user("after", uuid: "u2", at: 1)])
        try sessions.writePi([Pi.header("s1"), Pi.user("u1", long, at: base), Pi.user("u2", "after", at: base + 1)])
        var file = CodexFile()
        file.header(id: "t")
        file.owner(long, at: 1)
        file.owner("after", at: 2)
        try sessions.writeCodex(file)
        #expect(try sessions.ingestAll().inserted == 6)
        #expect(try store.search("walrus").count == 3 && store.search("after").count == 3)
        #expect(try sessions.ingestAll() == IngestReport())
    }

    @Test func aMovedSessionFileFollowsItsNewPlace() throws {
        let old = try sessions.writeClaude([F.user("words", uuid: "u1")], "-a/s1.jsonl")
        try store.ingest(from: sessions.claude)
        let new = sessions.claudeRoot.appendingPathComponent("-b/s1.jsonl").path
        try FileManager.default.createDirectory(atPath: (new as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: old, toPath: new)
        try store.ingest(from: sessions.claude)
        #expect(try store.records().map(\.original) == [.file(path: new, offset: 0)])
    }
}

extension SourceCursor {
    fileprivate func moved(to position: Int64) -> SourceCursor {
        SourceCursor(position: position, state: state, stamp: stamp, digest: digest)
    }
}
