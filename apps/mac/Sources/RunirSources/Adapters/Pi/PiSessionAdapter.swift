import Foundation

/// Reads Pi coding-agent session files: `<sessions>/<encoded folder>/*.jsonl`,
/// one JSON object per line. The sessions folder is `$PI_CODING_AGENT_DIR/sessions`
/// when that is set, otherwise `~/.pi/agent/sessions`.
///
/// What a record is made from (Pi session format version 3):
///
/// - The first line is the `session` header. Its `id` is the session and its
///   `cwd` is the working folder, exactly as Pi recorded it. The folder is never
///   guessed from the encoded directory name, which cannot be decoded reliably;
///   a header without a `cwd` leaves the working folder empty.
/// - `message` lines with role `user` become `owner-turn` records, or
///   `subagent-work` without text if the message says another agent sent it.
///   Pi does not record who sent a message or how it was started, so any other
///   prompt is `unknown`. One that is nothing but blocks in tags was written by
///   a program, such as a terminal manager passing on what another agent says.
///   It gives no record and counts as unsupported, unless the tag is in `filter`.
/// - `message` lines with role `assistant` become one `agent-turn` record if
///   they have text, plus one `tool-call` record per `toolCall` block, with the
///   tool's name in `detail`. A turn runs from the message's own creation time
///   to the time its line was written, which includes the time it took to save;
///   a tool call is a moment, at the end of its turn.
///
/// Never indexed: tool inputs and outputs, thinking, images, system prompts,
/// usage and cost. Pi writes attached files and expanded skills into the prompt;
/// those are cut out again, see `MessageText`. Piped input and expanded prompt
/// templates carry no mark, so they stay.
///
/// Skipped on purpose: the header, the message roles in `knownRoles` (tool
/// output and what Pi or an extension adds), and the line types in `knownTypes`.
/// Other roles, types and header versions are counted as unsupported. A message
/// without a role, content or time that can be read counts as failed.
///
/// A record's reference is the line's id and the time it was written: Pi's ids
/// are only eight digits, but the two together are enough, and a fork copies
/// both. So a copied line is the same item as its original, whose session and
/// folder it keeps. A header can name the session it was forked from. That path
/// is never opened; it only says that lines older than the header are copies.
/// A message without an id is named after its times instead.
public struct PiSessionAdapter: SourceAdapter {
    public let source: SourceID = "pi"

    package let sessionsFolder: URL
    private let batchBytes: Int

    /// `sessionsFolder` overrides where the session folders are, for tests.
    /// `batchBytes` is about how much of a file one `read` takes.
    public init(
        sessionsFolder: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
        batchBytes: Int = 1 << 20
    ) {
        self.sessionsFolder = sessionsFolder ?? Self.defaultSessionsFolder(environment)
        self.batchBytes = batchBytes
    }

    static func defaultSessionsFolder(_ environment: [String: String]) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var agent = home.appendingPathComponent(".pi/agent", isDirectory: true)
        if let configured = environment["PI_CODING_AGENT_DIR"], !configured.isEmpty {
            if configured == "~" {
                agent = home
            } else if configured.hasPrefix("~/") {
                agent = home.appendingPathComponent(String(configured.dropFirst(2)), isDirectory: true)
            } else {
                agent = URL(fileURLWithPath: configured, isDirectory: true)
            }
        }
        return agent.appendingPathComponent("sessions", isDirectory: true)
    }

    public func inputs() throws -> [SourceInput] { inputs(below: nil) }

    /// `home`: see `SourceInput.home`.
    package func inputs(below home: String?) -> [SourceInput] {
        SessionFolder(sessionsFolder, below: home).inputs(descend: { $0.count == 1 }) { $0.count == 2 && $0[1].hasSuffix(".jsonl") }
    }

    /// What later lines need from the header.
    private struct Context: Codable {
        var session: String?
        var folder: String?
        /// In a fork, the time it was made.
        var forkedAt: Int64?
    }

    /// See `SessionReader.format`.
    static let format = 1

    public func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let reader = SessionReader(source: source, format: Self.format, batchBytes: batchBytes, start: Context())
        return try reader.read(input, after: cursor) { line, offset, context, output in
            guard let type = line.string("type").value else { return output.fail() }
            switch type {
            case "session":
                if line.count("version").value != 3 { output.doNotKnow() }
                let id = output.optional(line.id("id"))
                context.session = id ?? context.session
                context.folder = output.optional(line.folder("cwd"))
                if !line.any("parentSession").isMissing { context.forkedAt = output.optional(line.time("timestamp")) ?? .max }
            case "message":
                try message(line, in: input, at: offset, context, &output)
            default:
                if !Self.knownTypes.contains(type) { output.doNotKnow() }
            }
        }
    }

    private typealias Output = SessionReader<Context>.Output

    private static let knownTypes: Set<String> = [
        "model_change", "thinking_level_change", "session_info", "custom_message", "custom", "compaction", "branch_summary",
        "usage", "context_edit", "label"
    ]
    private static let knownRoles: Set<String> = [
        "toolResult", "system", "bashExecution", "custom", "branchSummary", "compactionSummary"
    ]

    private static let filter = MessageText(wrappers: MessageText.common + [
        .init("file", .attachment, attribute: "name", isAdjacent: true), .init("skill", .attachment, attribute: "name")
    ])

    private func message(
        _ line: JSONObject, in input: SourceInput, at offset: Int64, _ context: Context, _ output: inout Output
    ) throws {
        guard let message = line.object("message").value, let role = message.string("role").value else { return output.fail() }
        guard role == "user" || role == "assistant" else {
            if !Self.knownRoles.contains(role) { output.doNotKnow() }
            return
        }
        let written = line.time("timestamp"), made = message.milliseconds("timestamp"), id = line.id("id")
        guard !written.isMalformed, !made.isMalformed, !id.isMalformed, let created = made.value ?? written.value else { return output.fail() }
        let saved = written.value ?? created

        // Pi names a file `<start time>_<session id>.jsonl`.
        // As text: a URL asks the disk what is at the path.
        let name = ((input.id as NSString).lastPathComponent as NSString).deletingPathExtension
        let session = context.session ?? name.split(separator: "_", maxSplits: 1).last.map(String.init) ?? name
        let reference = id.value.map { SessionReference(id: $0, at: saved, in: nil) }
            ?? SessionReference(
                standIn: "\(role)@\(saved).\(created)",
                in: context.session.map(SessionReference.scope(session:)) ?? SessionReference.scope(file: input))
        let isCopy = context.forkedAt.map { saved < $0 } ?? false

        func add(
            _ kind: ActivityKind, _ detail: String? = nil, as name: String? = nil,
            from start: Int64, to end: Int64? = nil, origin: PromptOrigin? = nil, text: String = ""
        ) throws {
            output.add(try ActivityRecord(
                source: source, sourceReference: name ?? reference.text, sessionID: session, kind: kind, detail: detail,
                startMs: start, endMs: end, workingFolder: context.folder, original: .file(path: input.id, offset: offset),
                promptOrigin: origin, isAutomatedPrompt: origin == .parentAgent, text: text
            ), copyRank: isCopy ? 1 : 0)
        }

        var words = MessageWords(isPrompt: role == "user")
        let finished = max(saved, created)
        if let text = message.string("content").value {
            words.add(text, Self.filter)
        } else if let blocks = message.array("content").value {
            for (index, item) in blocks.enumerated() {
                guard let block = JSONObject(item), let type = block.string("type").value else {
                    output.fail()
                    continue
                }
                switch type {
                case "text":
                    if let text = block.string("text").value { words.add(text, Self.filter) } else { output.fail() }
                case "toolCall" where role == "assistant":
                    let id = block.id("id")
                    guard let name = block.label("name").value, !id.isMalformed else {
                        output.fail()
                        continue
                    }
                    try add(.toolCall, name, as: reference.part(id: id.value, index: index), from: finished)
                case "image" where role == "user": words.addAttachment()
                case "thinking", "image": break
                default: output.doNotKnow()
                }
            }
        } else {
            return output.fail()
        }
        for _ in 0..<words.unknownBlocks { output.doNotKnow() }
        guard words.isMessage else { return }
        if role == "assistant" {
            try add(.agentTurn, from: created, to: finished, text: words.text)
        } else if words.isFromAgent {
            try add(.subagentWork, ActivityRecord.delegatedPrompt, from: created, origin: .parentAgent)
        } else {
            try add(.ownerTurn, from: created, origin: .unknown, text: words.text)
        }
    }
}
