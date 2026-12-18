import Foundation

/// Reads Claude Code session files and turns them into activity records.
///
/// Input: `<root>/<encoded folder>/<session>.jsonl`, and the work of that
/// session's subagents in `<root>/<encoded folder>/**/subagents/**/agent-*.jsonl`.
/// Every line is one JSON object.
///
/// What becomes a record (a line yields none, one or several):
/// - `user` line with a prompt: `owner-turn`, text = what was written.
/// - `attachment` of type `queued_command` with `commandMode` `prompt`: the same.
///   That is how a prompt sent while the agent was still at work is kept.
/// - `assistant` text block(s): `agent-turn`, text = what was written.
/// - `assistant` `tool_use` / `server_tool_use` / `mcp_tool_use` block:
///   `tool-call`, `detail` is the tool's name and the text is empty.
/// - Anything a subagent was told or did (`isSidechain`, an `agentId`, or a file
///   in `subagents`), and a prompt that says another agent sent it:
///   `subagent-work` without text.
///
/// What is indexed: only what the person and the main agent wrote. Never
/// indexed: tool inputs and outputs, what a subagent was told and answered,
/// `thinking` blocks, attachments, hook and system output, harness text such as
/// `<system-reminder>` wherever it is in a message, compaction summaries, images.
/// Of a `!command` or a slash command only what was typed is kept. Text the
/// person pasted is part of what they sent.
///
/// Where a prompt came from:
/// - typed: `origin.kind` or `turnOrigin` is `human`, or `promptSource` is `typed`.
/// - app: `turnOrigin` or `promptSource` is `sdk`, or `entrypoint` is anything but
///   `cli`, the tool's own terminal. `startedFrom` has the `entrypoint`.
/// - unknown: none of these (older versions), or both typed and `turnOrigin` `sdk`.
/// - automated: `entrypoint` is `sdk-cli`, which means a command ran Claude Code,
///   and nothing says a person wrote it. It is `subagent-work` without text.
/// What ran by itself (`turnOrigin` `scheduled`, `task_notification`,
/// `host_synthetic`, `auto_continuation` and so on) is not a prompt at all.
///
/// Skipped on purpose: `user` lines that carry a `tool_result`, are flagged
/// `isMeta`, `isCompactSummary`, `isVisibleInTranscriptOnly`, `hookText`,
/// `isVirtual` or `textNotTyped`, come from anything but a person, an app or a
/// parent agent, or hold nothing but harness text; `assistant` lines with
/// neither text nor a tool call, and synthetic error replies; and the line types
/// in `knownTypes`. Any other type is counted as unsupported, and so is a kind of
/// attachment or a sender that is not in the lists here.
///
/// A prompt that is nothing but blocks in tags was written by a program, also if
/// Claude Code says it was typed: terminal managers type into it. It gives no
/// record and counts as unsupported, unless the tag is in `filter`.
///
/// Copies: a resumed session repeats earlier lines in a file of another name,
/// and a fork repeats them under a new `sessionId`. A repeated line keeps its
/// `uuid` and `timestamp`, which together are the reference. The file named for
/// its session is the original; see `copyRank`.
///
/// Times are the moment a line was written, or for a prompt that had to wait,
/// the moment it was sent (`sentAtMs`, or the queued prompt's own `timestamp`).
public struct ClaudeCodeAdapter: SourceAdapter {
    public let source: SourceID = "claude-code"
    public let root: URL

    /// `root` defaults to `~/.claude/projects`; tests pass a temporary folder.
    public init(root: URL? = nil) {
        self.root = root ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects", isDirectory: true)
    }

    public func inputs() throws -> [SourceInput] { inputs(below: nil) }

    /// `home`: see `SourceInput.home`.
    package func inputs(below home: String?) -> [SourceInput] {
        SessionFolder(root, below: home).inputs { path in
            guard let name = path.last, name.hasSuffix(".jsonl") else { return false }
            // Workflow runs nest their agents one level further down.
            return path.count == 2 || path.count > 2 && path.dropFirst().dropLast().contains("subagents") && name.hasPrefix("agent-")
        }
    }

    private struct Context: Codable {
        /// The file says it continues another session.
        var isFork = false
    }

    /// See `SessionReader.format`.
    static let format = 1

    public func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let reader = SessionReader(source: source, format: Self.format, batchBytes: 4 << 20, start: Context())
        return try reader.read(input, after: cursor) { line, offset, context, output in
            guard let type = line.string("type").value else { return output.fail() }
            switch type {
            case "user", "assistant":
                guard let message = line.object("message").value,
                      let entry = Entry(line, in: input, at: offset, context, &output) else { return output.fail() }
                try type == "user"
                    ? prompt(message, "content", from: line, waitingSince: line.milliseconds("sentAtMs"), entry, &output)
                    : reply(message, from: line, entry, &output)
            case "attachment":
                let attachment = line.object("attachment").value, kind = attachment?.string("type").value
                guard let queued = attachment, kind == "queued_command" else {
                    if !Self.knownAttachments.contains(kind ?? "") { output.doNotKnow() }
                    return
                }
                // Most of them are the tool's own messages to the agent.
                let mode = queued.string("commandMode").value ?? "prompt"
                guard mode == "prompt" else { return mode == "task-notification" ? () : output.doNotKnow() }
                guard let entry = Entry(line, in: input, at: offset, context, &output) else { return output.fail() }
                try prompt(queued, "prompt", from: queued, waitingSince: queued.time("timestamp"), entry, &output)
            case "derived-from":
                let parents = (line.array("sessions").value ?? []).compactMap { JSONObject($0)?.string("via").value }
                if parents.contains("fork") || parents.contains("resume") { context.isFork = true }
            default:
                let isKnown = Self.knownTypes.contains(type) || Self.knownFamilies.contains(where: type.hasPrefix)
                if !isKnown { output.doNotKnow() }
            }
        }
    }

    private typealias Output = SessionReader<Context>.Output

    private static let knownTypes: Set<String> = [
        "system", "progress", "summary", "queue-operation", "last-prompt", "custom-title", "ai-title",
        "agent-name", "mode", "permission-mode", "file-history-snapshot", "file-history-delta", "atis-latch", "tools-used",
        "cost-state", "session-owner", "bridge-session", "frame-link", "pr-link", "relocated", "worktree-state",
        "denial-counts"
    ]
    private static let knownFamilies = ["api-request", "data-flow-", "artifact-"]
    private static let knownAttachments: Set<String> = [
        "advisor_tool", "agent_listing_delta", "async_hook_response", "auto_mode", "auto_mode_exit", "auto_mode_rules",
        "bash_output_audience_note", "batching_reminder_sent", "command_permissions", "compact_file_reference", "credential_org",
        "date", "date_change", "deferred_tools_delta", "deferred_tools_record", "diagnostics", "directory", "edited_text_file",
        "environment", "file", "goal_status", "hook_additional_context", "hook_blocking_error", "hook_cancelled",
        "hook_non_blocking_error", "hook_success", "hook_system_message", "instructions", "invoked_skills",
        "mcp_instructions_delta", "model", "nested_memory", "pdf_reference", "prompt_snapshot", "read_truncation_notice",
        "remote_session_change", "session_context", "silent_turn_reminder", "skill_listing", "skill_mention", "structured_output",
        "task_reminder", "task_status", "thinking_drop", "total_tokens_reminder"
    ]
    /// Values of `origin.kind` and `turnOrigin` that mean the tool itself or
    /// another session sent it.
    private static let knownSenders: Set<String> = [
        "task-notification", "task_notification", "peer", "coordinator", "scheduled", "host_synthetic", "auto_continuation", "system"
    ]

    // MARK: Messages

    private static let filter = MessageText(wrappers: MessageText.common + [
        "task-notification", "local-command-caveat", "local-command-stdout", "local-command-stderr", "bash-stdout", "bash-stderr",
        "command-message", "agent-message", "cross-session-message", "teammate-message", "side-sessions-event",
        "tools-used-before-summary", "recent-project-folders", "ci-monitor-event", "user-prompt-submit-hook"
    ].map { .init($0, .notice) } + ["bash-input", "command-name", "command-args"].map { .init($0, .typed) })

    /// A line of a conversation and what applies to every record made from it.
    private struct Entry {
        let session: String
        let ms: Int64
        let reference: SessionReference
        let original: OriginalPointer
        let isSubagent: Bool
        /// 0: in the file named for its session. 1: repeated when the session was
        /// resumed. 2: repeated in a fork. 3: handed to a subagent.
        let copyRank: Int
        let folder: String?
        let branch: String?
        let program: String?

        /// Nil if the line does not say what it is.
        init?(_ line: JSONObject, in input: SourceInput, at offset: Int64, _ context: Context, _ output: inout Output) {
            guard let uuid = line.id("uuid").value, let session = line.id("sessionId").value, let ms = line.time("timestamp").value
            else { return nil }
            let sidechain = line.flag("isSidechain"), agent = line.id("agentId")
            if sidechain.isMalformed || agent.isMalformed { return nil }
            (self.session, self.ms) = (session, ms)
            let forked = line.object("forkedFrom")
            reference = SessionReference(
                id: uuid, at: ms, in: SessionReference.scope(session: forked.value?.id("sessionId").value ?? session))
            original = .file(path: input.id, offset: offset)
            let isAgentFile = input.id.split(separator: "/").dropLast().contains("subagents")
            isSubagent = sidechain.value == true || agent.value != nil || isAgentFile
            copyRank = isAgentFile ? 3 : !forked.isMissing || context.isFork ? 2 : input.id.hasSuffix("/\(session).jsonl") ? 0 : 1
            folder = output.optional(line.folder("cwd"))
            branch = output.optional(line.branch("gitBranch"))
            program = output.optional(line.program("entrypoint"))
        }
    }

    private func add(
        _ entry: Entry, _ kind: ActivityKind, _ detail: String? = nil, as reference: String? = nil,
        from start: Int64? = nil, origin: PromptOrigin? = nil, isAutomated: Bool = false, text: String = "", _ output: inout Output
    ) throws {
        output.add(try ActivityRecord(
            source: source, sourceReference: reference ?? entry.reference.text, sessionID: entry.session, kind: kind, detail: detail,
            startMs: start ?? entry.ms, workingFolder: entry.folder, branch: entry.branch, startedFrom: entry.program,
            original: entry.original, promptOrigin: origin, isAutomatedPrompt: isAutomated, text: text
        ), copyRank: entry.copyRank)
    }

    /// `holder` says who sent the prompt; `message` has what it says, under `key`.
    private func prompt(
        _ message: JSONObject, _ key: String, from holder: JSONObject, waitingSince sent: Field<Int64>, _ entry: Entry, _ output: inout Output
    ) throws {
        var origin = PromptOrigin.unknown, isAutomated = false
        switch Self.sender(of: holder, program: entry.program) {
        case .malformed: return output.fail()
        case .unknown: return output.doNotKnow()
        case .notAPrompt: return
        case .prompt(let found): origin = found
        case .script: (origin, isAutomated) = (.app, true)
        }
        // A subagent's task is kept as an event without its words, so what they look like does not matter.
        guard let words = Self.words(message, key, isPrompt: !entry.isSubagent, &output) else { return }
        let start = output.optional(sent).flatMap { (entry.ms - 86_400_000...entry.ms).contains($0) ? $0 : nil }
        if entry.isSubagent || words.isFromAgent {
            try add(entry, .subagentWork, ActivityRecord.delegatedPrompt, from: start, origin: .parentAgent, isAutomated: true, &output)
        } else if isAutomated {
            try add(entry, .subagentWork, ActivityRecord.automatedPrompt, from: start, origin: origin, isAutomated: true, &output)
        } else {
            try add(entry, .ownerTurn, from: start, origin: origin, text: words.text, &output)
        }
    }

    private func reply(_ message: JSONObject, from line: JSONObject, _ entry: Entry, _ output: inout Output) throws {
        if line.flag("isApiErrorMessage").value == true || message.string("model").value == "<synthetic>" { return }
        guard let blocks = message.array("content").value else { return output.fail() }
        var words = MessageWords(isPrompt: false)
        for (index, item) in blocks.enumerated() {
            guard let block = JSONObject(item), let type = block.string("type").value else {
                output.fail()
                continue
            }
            switch type {
            case "text":
                if let text = block.string("text").value { words.add(text, Self.filter) } else { output.fail() }
            case "tool_use", "server_tool_use", "mcp_tool_use":
                let id = block.id("id")
                guard let name = block.label("name").value, !id.isMalformed else {
                    output.fail()
                    continue
                }
                try add(entry, entry.isSubagent ? .subagentWork : .toolCall, name, as: entry.reference.part(id: id.value, index: index), &output)
            case "thinking", "redacted_thinking", "fallback": break
            case let result where result.hasSuffix("_tool_result"): break
            default: output.doNotKnow()
            }
        }
        guard words.isMessage else { return }
        if entry.isSubagent {
            try add(entry, .subagentWork, ActivityRecord.delegatedReply, &output)
        } else {
            try add(entry, .agentTurn, text: words.text, &output)
        }
    }

    private enum Sender {
        case prompt(PromptOrigin)
        /// Claude Code was run by a command, and nothing says a person wrote this.
        case script
        /// The tool itself or another session.
        case notAPrompt
        /// A value that is new to this adapter. It may mean a person.
        case unknown
        case malformed
    }

    private static func sender(of line: JSONObject, program: String?) -> Sender {
        for key in ["isMeta", "isCompactSummary", "isVisibleInTranscriptOnly", "hookText", "isVirtual", "textNotTyped"] {
            let flag = line.flag(key)
            if flag.isMalformed { return .malformed }
            if flag.value == true { return .notAPrompt }
        }
        let origin = line.object("origin"), kind = origin.value?.string("kind")
        let turn = line.string("turnOrigin"), prompt = line.string("promptSource")
        if origin.isMalformed || turn.isMalformed || prompt.isMalformed { return .malformed }
        if let kind, kind.value == nil { return .malformed }
        let senders = [kind?.value, turn.value].compactMap { $0 }
        if prompt.value == "system" || senders.contains(where: knownSenders.contains) { return .notAPrompt }
        if !senders.allSatisfy({ $0 == "human" || $0 == "sdk" }) { return .unknown }

        if senders.contains("human") || prompt.value == "typed" { return .prompt(senders.contains("sdk") ? .unknown : .typed) }
        if program == "sdk-cli" { return .script }
        let isThroughApp = senders.contains("sdk") || prompt.value == "sdk" || (program != nil && program != "cli")
        return .prompt(isThroughApp ? .app : .unknown)
    }

    /// What the person wrote, or nil if this is not a message of theirs.
    private static func words(_ message: JSONObject, _ key: String, isPrompt: Bool, _ output: inout Output) -> MessageWords? {
        var words = MessageWords(isPrompt: isPrompt)
        if let text = message.string(key).value {
            words.add(text, filter)
        } else if let blocks = message.array(key).value {
            for item in blocks {
                guard let block = JSONObject(item), let type = block.string("type").value else {
                    output.fail()
                    continue
                }
                switch type {
                case "tool_result": return nil
                case "text":
                    if let text = block.string("text").value { words.add(text, filter) } else { output.fail() }
                case "image", "document": words.addAttachment()
                default: output.doNotKnow()
                }
            }
        } else {
            output.fail()
            return nil
        }
        for _ in 0..<words.unknownBlocks { output.doNotKnow() }
        // What the tool writes when the person stops it.
        if words.texts.allSatisfy({ $0.hasPrefix("[Request interrupted by user") && $0.hasSuffix("]") }) && !words.texts.isEmpty { return nil }
        return words.isMessage ? words : nil
    }
}
