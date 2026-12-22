import Foundation

/// A session source, besides Claude Code, whose files the test data invents, in the shape that source's adapter
/// reads and in the folder a test run reads it from. A further source is one more value that conforms to this, and its
/// entry in `all`: what it writes, and where.
protocol InventedSessionSource: Sendable {
    /// The words the counts use.
    var name: String { get }
    /// What its adapter calls the source.
    var source: String { get }
    /// Where a test run reads this source from.
    func folder(in run: TestRunFolder) -> URL
    /// Writes the file or files of one session below `folder`. Returns how many records the adapter makes from it.
    func write(_ session: InventedSession, below folder: URL) throws -> Int
}

/// The sources there are, after Claude Code, which `TestRunFiller` writes itself. A further source is added here.
let inventedSessionSources: [any InventedSessionSource] = [InventedPiSource(), InventedCodexSource(), InventedGrokSource()]

extension InventedSessionSource {
    /// Invents this source's share of the test run: `turns` turns, in sessions of about thirty, on the days given.
    /// Its random numbers are its own, so another source's data does not move when one is added.
    func fill(_ run: TestRunFolder, turns: Int, days: [Int], seed: UInt64, now: Date) throws -> TestRunFiller.SourceCount {
        let own = name.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        var random = SplitMix(seed: seed ^ own)
        var count = TestRunFiller.SourceCount(name: name, source: source)
        let sessions = max(1, turns / 30)
        var made = 0
        for index in 0..<sessions {
            let project = TestRunFiller.projectNames[index % TestRunFiller.projectNames.count]
            let id = String(format: "00000000-0000-4000-%04x-%012d", own & 0xFFFF, index + 1)
            var moment = now.addingTimeInterval(-Double(days[random.below(days.count)]) * 86_400 + Double(-random.below(6 * 3600)) - 600)
            let target = made + (index == sessions - 1 ? turns - made : turns / sessions)
            var session = InventedSession(index: index, id: id, project: project, folder: run.root.appendingPathComponent("Projects/\(project)").path, turns: [])
            while made < target {
                let isOwner = session.turns.count % 2 == 0
                moment = min(now.addingTimeInterval(-2), moment.addingTimeInterval(Double(5 + random.below(isOwner ? 240 : 40))))
                let sentence = TestRunFiller.sentences[random.below(TestRunFiller.sentences.count)]
                let tool = !isOwner && random.below(3) == 0 ? ["bash", "read", "edit"][random.below(3)] : nil
                session.turns.append(.init(isOwner: isOwner, at: moment, tool: tool, text: isOwner
                    ? "Invented request \(index)-\(session.turns.count): \(sentence)" : "Invented reply \(index)-\(session.turns.count): \(sentence)"))
                made += 1
            }
            count.records += try write(session, below: folder(in: run))
            count.sessions += 1
        }
        return count
    }
}

/// One invented conversation, which a source writes in its own format.
struct InventedSession {
    struct Turn {
        let isOwner: Bool
        let at: Date
        /// The name of a tool the agent called in this turn.
        let tool: String?
        let text: String
    }
    let index: Int
    let id: String
    let project: String
    let folder: String
    var turns: [Turn]

    var start: Date { turns.first?.at ?? Date(timeIntervalSince1970: 0) }
    /// One record for each turn and one for each tool call.
    var records: Int { turns.count + turns.filter { $0.tool != nil }.count }
}

/// Lines of JSON, in an order that does not change from one run to the next.
enum InventedJSON {
    static func line(_ fields: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }

    static func iso(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1_000).rounded()) }

    /// `2026-12-15T10-00-00-000Z`, as Pi spells a time in a file name.
    static func fileStamp(_ date: Date) -> String {
        iso(date).replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-")
    }

    static func write(_ lines: [String], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    }
}

/// Pi: `<sessions>/--<folder>--/<start time>_<session>.jsonl`, a `session` line and then `message` lines.
struct InventedPiSource: InventedSessionSource {
    var name: String { "Pi" }
    var source: String { "pi" }
    func folder(in run: TestRunFolder) -> URL { run.piSessions }

    func write(_ session: InventedSession, below folder: URL) throws -> Int {
        var lines = [InventedJSON.line(["type": "session", "version": 3, "id": session.id, "timestamp": InventedJSON.iso(session.start), "cwd": session.folder])]
        var parent: Any = NSNull()
        for (number, turn) in session.turns.enumerated() {
            let id = String(format: "%04x%04x", session.index, number)
            let ms = InventedJSON.milliseconds(turn.at)
            var content: [[String: Any]] = [["type": "text", "text": turn.text]]
            if let tool = turn.tool { content.append(["type": "toolCall", "id": "call-\(id)", "name": tool, "arguments": ["command": "echo invented"]]) }
            var message: [String: Any] = ["role": turn.isOwner ? "user" : "assistant", "timestamp": ms, "content": content]
            if !turn.isOwner { message["model"] = "model-a"; message["stopReason"] = "stop" }
            lines.append(InventedJSON.line(["type": "message", "id": id, "parentId": parent, "timestamp": InventedJSON.iso(turn.at), "message": message]))
            parent = id
            if let tool = turn.tool {
                lines.append(InventedJSON.line(["type": "message", "id": id + "r", "parentId": parent, "timestamp": InventedJSON.iso(turn.at), "message": [
                    "role": "toolResult", "timestamp": ms, "toolCallId": "call-\(id)", "toolName": tool, "isError": false,
                    "content": [["type": "text", "text": "Invented output."]]] as [String: Any]]))
                parent = id + "r"
            }
        }
        try InventedJSON.write(lines, to: folder.appendingPathComponent("--\(session.project)--", isDirectory: true)
            .appendingPathComponent("\(InventedJSON.fileStamp(session.start))_\(session.id).jsonl"))
        return session.records
    }
}

/// Codex: `<sessions>/<year>/<month>/<day>/rollout-<start time>-<session>.jsonl`, lines of `{timestamp, ordinal, type, payload}`.
struct InventedCodexSource: InventedSessionSource {
    var name: String { "Codex" }
    var source: String { "codex" }
    func folder(in run: TestRunFolder) -> URL { run.codexSessions }

    func write(_ session: InventedSession, below folder: URL) throws -> Int {
        var lines: [String] = []
        func add(_ type: String, _ payload: [String: Any], at date: Date) {
            lines.append(InventedJSON.line(["timestamp": InventedJSON.iso(date), "ordinal": lines.count, "type": type, "payload": payload]))
        }
        add("session_meta", [
            "id": session.id, "session_id": session.id, "timestamp": InventedJSON.iso(session.start), "cwd": session.folder,
            // The first session names T3 Code, as Codex does when that starts it.
            "originator": session.index == 0 ? "T3 Code" : "Invented Terminal", "thread_source": "user", "source": "cli", "git": ["branch": "feature-\(session.index % 5)"]
        ], at: session.start)
        for (number, turn) in session.turns.enumerated() {
            let ms = InventedJSON.milliseconds(turn.at)
            add("event_msg", [
                "type": "item_completed", "thread_id": session.id, "turn_id": "turn-\(number)", "started_at_ms": ms - 400, "completed_at_ms": ms,
                "item": ["type": turn.isOwner ? "UserMessage" : "AgentMessage", "id": "\(session.id)-item-\(number)",
                         "content": [["type": turn.isOwner ? "text" : "Text", "text": turn.text]]] as [String: Any]
            ], at: turn.at)
            if let tool = turn.tool {
                add("response_item", ["type": "function_call", "name": tool, "call_id": "\(session.id)-call-\(number)", "id": "fc-\(number)",
                                      "arguments": "{\"command\":\"echo invented\"}"], at: turn.at)
            }
        }
        let day = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: session.start)
        try InventedJSON.write(lines, to: folder.appendingPathComponent(String(format: "%04d/%02d/%02d", day.year!, day.month!, day.day!), isDirectory: true)
            .appendingPathComponent("rollout-\(InventedJSON.fileStamp(session.start))-\(session.id).jsonl"))
        return session.records
    }
}

/// Grok Build: `<sessions>/<group>/<session>/updates.jsonl`, lines of `{timestamp, method, params}`, and `summary.json` beside it.
struct InventedGrokSource: InventedSessionSource {
    var name: String { "Grok Build" }
    var source: String { "grok-build" }
    func folder(in run: TestRunFolder) -> URL { run.grokSessions }

    func write(_ session: InventedSession, below folder: URL) throws -> Int {
        var lines: [String] = []
        func add(_ kind: String, _ fields: [String: Any], at date: Date) {
            let ms = InventedJSON.milliseconds(date)
            lines.append(InventedJSON.line(["timestamp": ms / 1000, "method": "session/update", "params": [
                "sessionId": session.id, "update": fields.merging(["sessionUpdate": kind]) { $1 },
                "_meta": ["eventId": "\(session.id)-\(lines.count)", "agentTimestampMs": ms]
            ] as [String: Any]]))
        }
        for (number, turn) in session.turns.enumerated() {
            var message: [String: Any] = ["content": ["type": "text", "text": turn.text]]
            if turn.isOwner { message["_meta"] = ["modelId": "model-a", "promptIndex": number / 2] }
            add(turn.isOwner ? "user_message_chunk" : "agent_message_chunk", message, at: turn.at)
            if let tool = turn.tool {
                let call = "\(session.id)-call-\(number)"
                add("tool_call", ["toolCallId": call, "title": "Invented title", "rawInput": ["command": "echo invented"],
                                  "_meta": ["x.ai/tool": ["name": tool]]], at: turn.at)
                add("tool_call_update", ["toolCallId": call, "status": "completed",
                                         "content": [["type": "content", "content": ["type": "text", "text": "Invented output."]]]], at: turn.at)
            }
        }
        let place = folder.appendingPathComponent(session.project, isDirectory: true).appendingPathComponent(session.id, isDirectory: true)
        try InventedJSON.write([InventedJSON.line(["info": ["id": session.id, "cwd": session.folder], "session_summary": "Invented session"])],
                               to: place.appendingPathComponent("summary.json"))
        try InventedJSON.write(lines, to: place.appendingPathComponent("updates.jsonl"))
        return session.records
    }
}
