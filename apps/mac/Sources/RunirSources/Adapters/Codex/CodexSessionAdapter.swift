import Foundation

/// Reads Codex session files (`~/.codex/sessions/**/*.jsonl`) into activity
/// records. A line is `{timestamp, ordinal, type, payload}`.
///
/// ## What becomes a record
///
/// | Line | Record |
/// | --- | --- |
/// | `event_msg` / `item_completed`, item `UserMessage` | `owner-turn`, text = the message's text parts |
/// | `event_msg` / `item_completed`, item `AgentMessage` | `agent-turn`, text = the message's text parts |
/// | `response_item` / `function_call` or `custom_tool_call` | `tool-call`, `detail` = the tool's name, no text |
///
/// In a session a subagent ran, all three become `subagent-work` without text,
/// and the session is the root session it belongs to. So does a prompt that
/// says another agent sent it, and the prompt of an automated session. A prompt
/// that is nothing but blocks in unknown tags is a program's and gives none.
///
/// Never indexed: tool inputs and outputs, reasoning, base and developer
/// instructions, system context, images, files an app sent along, token counts.
///
/// ## Where a prompt came from
///
/// The header says it, for the whole session:
/// - parent agent: `thread_source` is `subagent`, or `source` has a `subagent`.
/// - typed: `source` is `cli`, the tool's own terminal.
/// - app: any other `source`. Automated if that is `exec` (a batch run), or if
///   `thread_source` names something that runs by itself (`automation`,
///   `code_review`, `memory_consolidation`).
/// - unknown: no `source`, or a `parent_thread_id` with nothing to say whether
///   the parent asked. Because it may have, such a session has no text either.
///
/// ## What is skipped on purpose
///
/// The header, the line types in `knownTypes`, the events, items and response
/// items in the sets beside it, and in a forked session every line before
/// `subagent_history_start_ordinal`: a copy of the parent's history. Other
/// types are counted as unsupported, so that a new or old layout is noticed.
///
/// ## Ids, times and folders
///
/// The reference is made of the item's id or the tool call's id. Both are unique
/// across sessions. Only a line without one uses its `ordinal` and time, within
/// its thread, or its file if there is no header.
///
/// A message spans the time Codex measured (`started_at_ms`, `completed_at_ms`),
/// else the moment its line was written. A tool call is the moment its line was
/// written. The folder is that of the latest `turn_context`, else the header's.
/// The branch is the one in the header, for as long as the folder is the
/// header's too; Codex does not record a later change.
public struct CodexSessionAdapter: SourceAdapter {
    public let source: SourceID = "codex"
    package let root: URL
    private let batchBytes: Int

    /// `root` is the folder holding the session files; it defaults to
    /// `~/.codex/sessions`. A folder that does not exist has no inputs.
    public init(root: URL? = nil, batchBytes: Int = 2 << 20) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
        self.batchBytes = batchBytes
    }

    public func inputs() throws -> [SourceInput] { inputs(below: nil) }

    /// `home`: see `SourceInput.home`.
    package func inputs(below home: String?) -> [SourceInput] {
        SessionFolder(root, below: home).inputs { $0.last?.hasSuffix(".jsonl") == true }
    }

    /// What later lines need from the header and the latest turn.
    private struct Context: Codable {
        var header: Header?
        /// The folder of the latest turn, if that was said.
        var folder: String?
    }

    private struct Header: Codable {
        enum Delegation: String, Codable { case none, subagent, unclear }
        var thread: String
        var session: String
        var folder: String?
        var branch: String?
        var originator: String?
        var delegation = Delegation.none
        var origin: String
        var isAutomated = false
        /// In a forked session, the first ordinal that is the session's own.
        var historyStart: Int64?
        var isFork = false
    }

    /// See `SessionReader.format`.
    static let format = 1

    public func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let reader = SessionReader(source: source, format: Self.format, batchBytes: batchBytes, start: Context())
        return try reader.read(input, after: cursor) { line, offset, context, output in
            guard let type = line.string("type").value else { return output.fail() }
            if type == "session_meta" {
                // The first good header is the session's. A forked session has its
                // parent's header further down, inside the copied history.
                guard context.header == nil else { return }
                guard let payload = line.object("payload").value else { return output.fail() }
                context.header = Self.header(payload, &output)
                return
            }
            let ordinal = line.count("ordinal")
            if let start = context.header?.historyStart {
                guard let ordinal = ordinal.value else { return output.fail() }
                if ordinal < start { return }
            }
            switch type {
            case "turn_context":
                guard let payload = line.object("payload").value else { return output.fail() }
                let folder = payload.folder("cwd")
                if folder.isMalformed { output.fail() }
                if !folder.isMissing { context.folder = folder.value }
            case "event_msg", "response_item":
                guard let payload = line.object("payload").value, let kind = payload.string("type").value else { return output.fail() }
                let place = Place(input: input, offset: offset, ordinal: ordinal, time: line.time("timestamp"), context: context)
                switch (type, kind) {
                case ("event_msg", "item_completed"): try item(payload, place, &output)
                case ("response_item", "function_call"), ("response_item", "custom_tool_call"): try toolCall(payload, place, &output)
                default:
                    if !(type == "event_msg" ? Self.knownEvents : Self.knownResponses).contains(kind) { output.doNotKnow() }
                }
            default:
                if !Self.knownTypes.contains(type) { output.doNotKnow() }
            }
        }
    }

    private typealias Output = SessionReader<Context>.Output

    private static let knownTypes: Set<String> = ["world_state", "token_usage_record", "inter_agent_communication_metadata", "compacted"]
    private static let knownEvents: Set<String> = ["token_count", "task_started", "task_complete", "thread_settings_applied", "turn_aborted"]
    /// `message` is the same messages again, plus what Codex injects.
    /// `agent_message` is what agents write to each other.
    private static let knownResponses: Set<String> = [
        "message", "reasoning", "function_call_output", "custom_tool_call_output", "agent_message", "additional_tools", "configuration_update"
    ]
    /// Tool calls are taken from their `response_item`, which always names the tool.
    private static let knownItems: Set<String> = [
        "Reasoning", "CommandExecution", "McpToolCall", "FileChange", "SubAgentActivity", "CollabAgentToolCall", "Extension",
        "HookPrompt", "ContextCompaction", "FunctionCallOutput", "ImageView"
    ]

    // MARK: The header

    private static func header(_ payload: JSONObject, _ output: inout Output) -> Header? {
        let id = payload.id("id"), root = payload.id("session_id")
        guard !id.isMalformed, !root.isMalformed, let thread = id.value ?? root.value else {
            output.fail()
            return nil
        }
        let from = payload.string("thread_source"), parent = payload.any("parent_thread_id")
        // `source` is a word, or an object for a subagent.
        let program = payload.string("source"), details = payload.object("source").value
        var header = Header(thread: thread, session: root.value ?? thread, origin: PromptOrigin.unknown.rawValue)
        if from.isMalformed || (program.isMalformed && details == nil) {
            output.fail()
            header.delegation = .unclear
        } else if from.value == "subagent" || details.map({ !$0.any("subagent").isMissing }) == true {
            header.delegation = .subagent
            header.origin = PromptOrigin.parentAgent.rawValue
        } else if !parent.isMissing || details != nil {
            header.delegation = .unclear
        } else if let program = program.value {
            header.origin = (program == "cli" ? PromptOrigin.typed : .app).rawValue
        }
        header.isAutomated = header.delegation == .subagent || program.value == "exec"
            || ["automation", "code_review", "memory_consolidation"].contains(from.value)
        if header.isAutomated, header.origin == PromptOrigin.typed.rawValue { header.origin = PromptOrigin.app.rawValue }
        header.folder = output.optional(payload.folder("cwd"))
        header.branch = output.optional(payload.object("git")).flatMap { output.optional($0.branch("branch")) }
        header.originator = output.optional(payload.program("originator"))
        header.historyStart = output.optional(payload.count("subagent_history_start_ordinal"))
        header.isFork = !payload.any("forked_from_id").isMissing
        return header
    }

    // MARK: Items

    /// Where a line is and what applies to it.
    private struct Place {
        let input: SourceInput
        let offset: Int64
        let ordinal: Field<Int64>
        let time: Field<Int64>
        let context: Context

        /// The session, or a name of its own for a file that does not say.
        /// Two such files never share one, whatever they are called.
        var session: String { context.header?.session ?? SessionReference.scope(file: input) }
        var isSearchable: Bool { context.header.map { $0.delegation == .none } ?? true }
        var isSubagent: Bool { context.header?.delegation == .subagent }

        /// Nil if nothing names the item.
        func reference(id: String?, type: String, at ms: Int64) -> String? {
            let scope = context.header.map { SessionReference.scope(session: $0.thread) } ?? SessionReference.scope(file: input)
            if let id { return SessionReference(id: id, type: type, in: scope).text }
            return ordinal.value.map { SessionReference(standIn: "line:\($0)@\(ms)", in: scope).text }
        }
    }

    private static let filter = MessageText(wrappers: MessageText.common + [
        "environment_context", "user_instructions", "turn_aborted", "subagent_notification", "user_shell_command"
    ].map { .init($0, .notice) } + ["skill", "send_user_message_question_reply"].map { .init($0, .attachment) })

    private func item(_ payload: JSONObject, _ place: Place, _ output: inout Output) throws {
        guard let item = payload.object("item").value, let type = item.string("type").value else { return output.fail() }
        guard type == "UserMessage" || type == "AgentMessage" else {
            if !Self.knownItems.contains(type) { output.doNotKnow() }
            return
        }
        let id = item.id("id"), started = payload.milliseconds("started_at_ms"), completed = payload.milliseconds("completed_at_ms")
        guard let parts = item.array("content").value, !id.isMalformed, !started.isMalformed, !completed.isMalformed else { return output.fail() }
        let isPrompt = type == "UserMessage"
        var words = MessageWords(isPrompt: isPrompt && !place.isSubagent)
        for part in parts {
            guard let part = JSONObject(part), let type = part.string("type").value else {
                output.fail()
                continue
            }
            switch type.lowercased() {
            case "text":
                guard let text = part.string("text").value else {
                    output.fail()
                    continue
                }
                if let text = Self.withoutAppHeading(text) { words.add(text, Self.filter) } else { words.withhold() }
            case "image", "local_image", "skill", "mention": words.addAttachment()
            default: output.doNotKnow()
            }
        }
        for _ in 0..<words.unknownBlocks { output.doNotKnow() }
        guard words.isMessage else { return }

        var span: (Int64, Int64)
        if let started = started.value, let completed = completed.value, completed >= started {
            span = (started, completed)
        } else {
            guard let ms = place.time.value else { return output.fail() }
            span = (ms, ms)
        }
        let header = place.context.header
        let isDelegated = place.isSubagent || words.isFromAgent && isPrompt
        let isAutomated = isPrompt && (isDelegated || header?.isAutomated == true)
        var origin: PromptOrigin?
        if isPrompt { origin = words.isFromAgent ? .parentAgent : header.flatMap { PromptOrigin(rawValue: $0.origin) } ?? .unknown }
        let detail = isPrompt
            ? (isDelegated ? ActivityRecord.delegatedPrompt : isAutomated ? ActivityRecord.automatedPrompt : nil)
            : (isDelegated ? ActivityRecord.delegatedReply : nil)
        try add(
            kind: detail != nil ? .subagentWork : isPrompt ? .ownerTurn : .agentTurn, detail: detail,
            reference: place.reference(id: id.value, type: "item", at: span.0), span, place, &output,
            origin: origin, isAutomated: isAutomated, text: detail != nil || !place.isSearchable ? "" : words.text)
    }

    private func toolCall(_ payload: JSONObject, _ place: Place, _ output: inout Output) throws {
        let id = payload.id("call_id")
        guard let name = payload.label("name").value, !id.isMalformed, let ms = place.time.value else { return output.fail() }
        try add(
            kind: place.isSubagent ? .subagentWork : .toolCall, detail: name,
            reference: place.reference(id: id.value, type: "call", at: ms), (ms, ms), place, &output)
    }

    private func add(
        kind: ActivityKind, detail: String?, reference: String?, _ span: (Int64, Int64), _ place: Place, _ output: inout Output,
        origin: PromptOrigin? = nil, isAutomated: Bool = false, text: String = ""
    ) throws {
        guard let reference else { return output.fail() }
        let header = place.context.header
        let folder = place.context.folder ?? header?.folder
        output.add(try ActivityRecord(
            source: source, sourceReference: reference, sessionID: place.session, kind: kind, detail: detail,
            startMs: span.0, endMs: span.1, workingFolder: folder, branch: folder == header?.folder ? header?.branch : nil,
            startedFrom: header?.originator, original: .file(path: place.input.id, offset: place.offset),
            promptOrigin: origin, isAutomatedPrompt: isAutomated, text: text
        ), copyRank: header?.isFork == true ? 1 : 0)
    }

    /// Editors put a list of open files or attachments before the message, under
    /// fixed headings. Only what follows the last heading was written by a
    /// person. Nil if it cannot be told which heading that is.
    private static func withoutAppHeading(_ text: String) -> String? {
        guard text.hasPrefix("# Context from my IDE setup:") || text.hasPrefix("# Files mentioned by the user:") else { return text }
        let parts = text.components(separatedBy: "\n## My request for Codex:\n")
        return parts.count == 2 ? parts[1] : nil
    }
}
