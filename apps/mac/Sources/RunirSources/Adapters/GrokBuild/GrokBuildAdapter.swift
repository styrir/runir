import Foundation

/// Reads Grok Build sessions: `<sessions>/<group>/<session>/updates.jsonl`, the log that Grok Build replays a
/// session from, with `summary.json` beside it. The sessions folder is `~/.grok/sessions`; a `GROK_HOME` elsewhere is
/// not looked for. Nothing else in a session's folder is opened, and never a lock file.
///
/// A line is `{timestamp, method, params: {sessionId, update: {sessionUpdate, …}, _meta: {eventId, agentTimestampMs}}}`.
///
/// | `sessionUpdate` | Record |
/// | --- | --- |
/// | `user_message_chunk` | `owner-turn`, text = what was typed |
/// | `agent_message_chunk` | `agent-turn`, text = the reply |
/// | `tool_call` | `tool-call`, `detail` = the tool's name if the line gives one, no text |
///
/// Never indexed: tool titles, inputs and outputs, thoughts, hook output, plans, images, expanded skills (what was
/// typed is in `displayText`), and prompts Grok Build made up, which it hides from its own screen.
/// `knownUpdates` are skipped on purpose. Other kinds, lines without a `method`, as older versions wrote them, and
/// messages without an `eventId` are counted as unsupported. A rewind takes nothing back: it was said.
///
/// ## The summary
///
/// It alone says whose session this is and in which folder, so without one that can be read the session is not read,
/// and what was read is dropped if it says something else afterwards. `session_kind` decides:
/// - none, `fork` or `worktree`: a person's. Nothing says who sent a prompt, so its origin is `unknown`.
/// - `subagent…`: all of it is `subagent-work` without text.
/// - `headless`: a command ran it. Its prompts are `subagent-work` without text.
/// - anything else, a hidden session, or a parent without a kind: items without text.
///
/// What that keeps an item from (`Restrictions`) is in its `sourceRevision`, and only ever grows: an item that was once
/// kept without its words stays so, whatever is said later. The store holds every stored item of a session to what
/// its summary says now (`SessionStanding`), also those whose lines are gone, and erases what they held. The kind is part of
/// the cursor's format too, so that a file is read again when only that changed.
///
/// The group's name is never decoded, and the branch is left out: the summary has the current one only.
///
/// ## Ids
///
/// An `eventId` is `<session>-<count>`. A fork copies lines with their event ids and times, so the two together name
/// an item wherever it is, and a copy is known by the other session in the id. A count can start again, so the id alone
/// will not do. A tool call is named by its own id in the session that made it.
///
/// A copy does not say whose the original was, and its own session's summary does not either. So it gives an item of the
/// session in its id, without text and without a folder, and only while there is none from the original. What is said
/// of the item itself meanwhile, by its own session or its own words, the original is kept from too.
///
/// The parts of a prompt are lines with the same `promptIndex` one after the other, with at most `betweenParts` in
/// between. They are one record, at the first of them.
public struct GrokBuildAdapter: SourceAdapter {
    public let source: SourceID = "grok-build"
    package let root: URL

    /// `root` is the folder of the groups; tests pass a temporary one. A folder that does not exist has no inputs.
    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/sessions", isDirectory: true)
    }

    public func inputs() throws -> [SourceInput] { inputs(below: nil) }

    /// `home`: see `SourceInput.home`.
    package func inputs(below home: String?) -> [SourceInput] {
        SessionFolder(root, below: home).inputs(descend: { $0.count < 3 }) { $0.count == 3 && $0[2] == "updates.jsonl" }
    }

    // MARK: The summary

    private enum Kind: Int, CaseIterable { case ordinary, headless, subagent, unclear }

    /// What it says that a record depends on. Its title and counts change all the time and mean nothing here.
    private struct Summary: Equatable {
        let session: String
        let folder: String?
        let kind: Kind
    }

    /// Many times the size of any that was seen.
    private static let summaryLimit: Int64 = 4 << 20

    private static func summary(beside input: SourceInput) throws -> Summary {
        let folder = input.id.split(separator: "/", omittingEmptySubsequences: false).dropLast()
        guard let root = input.root, let name = folder.last else { throw CocoaError(.fileReadUnknown) }
        let file = try ReadOnlyFile(path: folder.joined(separator: "/") + "/summary.json", root: root, home: input.home)
        let size = try file.size()
        guard size <= summaryLimit, let summary = JSONObject(try file.bytes(at: 0, count: Int(size))),
              let info = summary.object("info").value, let session = info.id("id").value, session == name else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Summary(session: session, folder: info.folder("cwd").value, kind: kind(summary))
    }

    private static func kind(_ summary: JSONObject) -> Kind {
        let stamp = summary.string("session_kind"), hidden = summary.flag("hidden")
        if stamp.value?.hasPrefix("subagent") == true { return .subagent }
        if stamp.isMalformed || hidden.isMalformed || hidden.value == true { return .unclear }
        switch stamp.value {
        case "headless": return .headless
        case "fork", "worktree": return .ordinary
        case nil where summary.any("parent_session_id").isMissing: return .ordinary
        default: return .unclear
        }
    }

    private struct Restrictions: OptionSet {
        let rawValue: Int
        /// All of it is a subagent's work, without words.
        static let delegated = Self(rawValue: 1)
        /// Nobody sent the prompts by hand.
        static let automated = Self(rawValue: 2)
        /// No words.
        static let withheld = Self(rawValue: 4)
        /// Made from a copy, so without words, and if a subagent's session has the copy, as its work. That is all that is
        /// known of it, and says nothing of the item: it goes with the record.
        static let copied = Self(rawValue: 8), copiedBySubagent = Self(rawValue: 16)

        private static let names: [(String, Self)] = [
            ("delegated", delegated), ("automated", automated), ("withheld", withheld),
            ("copied", copied), ("copied-by-subagent", copiedBySubagent)
        ]
        init(rawValue: Int) { self.rawValue = rawValue }
        init(revision: String?) {
            let said = (revision ?? "").split(separator: " ").map(String.init)
            self = Self.names.reduce([]) { said.contains($1.0) ? $0.union($1.1) : $0 }
        }
        var revision: String? { isEmpty ? nil : Self.names.filter { contains($0.1) }.map(\.0).joined(separator: " ") }
    }

    private static func restrictions(of kind: Kind) -> Restrictions {
        switch kind {
        case .ordinary: []
        case .headless: .automated
        case .subagent: .delegated
        case .unclear: .withheld
        }
    }

    /// The item as one that is kept from all this.
    private static func record(_ record: ActivityRecord, in folder: String?, keptFrom all: Restrictions) throws -> ActivityRecord {
        var (kind, detail, origin, isAutomated, text) = (record.kind, record.detail, record.promptOrigin, record.isAutomatedPrompt, record.text)
        if !all.isDisjoint(with: [.delegated, .copiedBySubagent]) {
            if origin != nil {
                (detail, origin, isAutomated) = (ActivityRecord.delegatedPrompt, .parentAgent, true)
            } else if kind == .agentTurn {
                detail = ActivityRecord.delegatedReply
            }
            (kind, text) = (.subagentWork, "")
        } else if all.contains(.automated), kind == .ownerTurn {
            (kind, detail, origin, isAutomated, text) = (.subagentWork, ActivityRecord.automatedPrompt, .app, true, "")
        }
        return try ActivityRecord(
            source: record.source, sourceReference: record.sourceReference, sessionID: record.sessionID, kind: kind, detail: detail,
            startMs: record.startMs, endMs: record.endMs, workingFolder: folder, original: record.original, promptOrigin: origin,
            isAutomatedPrompt: isAutomated, text: all.isDisjoint(with: [.withheld, .copied]) ? text : "", sourceRevision: all.revision)
    }

    /// The references begin with the session and then `-`, or `/` for a tool call. What else does is told by the session.
    private static func standing(_ summary: Summary) -> SessionStanding {
        let name = SessionReference.scope(session: summary.session)
        return SessionStanding(
            id: summary.session, references: name + "-"..<name + "0", folder: summary.folder,
            revision: restrictions(of: summary.kind).revision
        ) { record, folder, revision in
            let said = Restrictions(revision: revision).subtracting([.copied, .copiedBySubagent])
            return try self.record(record, in: folder, keptFrom: Restrictions(revision: record.sourceRevision).union(said))
        }
    }

    /// See `SessionReader.format`. Raise the 1.
    private static func format(of kind: Kind) -> Int { 1 * 10 + kind.rawValue }
    static var formats: [Int] { Kind.allCases.map(format) }

    // MARK: Reading

    private struct Context: Codable {
        var folder: String?
        /// The prompt that more parts can still follow.
        var prompt: Prompt?
    }
    private struct Prompt: Codable {
        let index: Int64
        /// The parts before this are in its record.
        let end: Int64
    }

    public func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let summary = try Self.summary(beside: input)
        let saved = cursor?.state.flatMap { try? JSONDecoder().decode(Context.self, from: Data($0.utf8)) }
        var batch = try read(input, after: saved.map { $0.folder == summary.folder } ?? true ? cursor : nil, summary)
        if batch.isBehind { batch = try read(input, after: nil, summary) }
        // Without records nothing was said about anybody, and the next reading sees the other summary.
        guard try batch.batch.records.isEmpty || Self.summary(beside: input) == summary else { throw CocoaError(.fileReadUnknown) }
        batch.batch.session = Self.standing(summary)
        return batch.batch
    }

    /// `isBehind`: a prompt that is stored has got another part since. Only a reading from the start replaces a record.
    private func read(_ input: SourceInput, after cursor: SourceCursor?, _ summary: Summary) throws -> (batch: SourceBatch, isBehind: Bool) {
        let reader = SessionReader(
            source: source, format: Self.format(of: summary.kind), batchBytes: 2 << 20, start: Context(folder: summary.folder))
        var isBehind = false
        let batch = try reader.read(input, after: cursor) { line, offset, context, output in
            let open = context.prompt
            context.prompt = nil
            let method = line.string("method"), params = line.object("params")
            if method.isMalformed || params.isMalformed { return output.fail() }
            guard Self.methods.contains(method.value ?? ""), !params.isMissing else { return output.doNotKnow() }
            guard let update = Self.update(line, of: summary), let kind = update.string("sessionUpdate").value else { return output.fail() }
            let place = Place(input: input, offset: offset, summary: summary)
            switch kind {
            case "user_message_chunk":
                guard let flags = Self.flags(update, &output), !flags.isHidden else { return }
                if let open, open.index == flags.promptIndex {
                    context.prompt = open
                    if offset >= open.end { isBehind = true }
                    return
                }
                guard let event = Event(line, of: summary, &output) else { return }
                var parts = [update]
                if let index = flags.promptIndex {
                    let rest = try Self.rest(of: index, after: offset, in: input, summary)
                    parts += rest.parts
                    context.prompt = Prompt(index: index, end: rest.end)
                }
                try prompt(parts, event, place, &output)
            case "agent_message_chunk":
                // What Grok Build itself answers to a command.
                guard let flags = Self.flags(update, &output), !flags.isHost, let event = Event(line, of: summary, &output) else { return }
                try reply(update, event, place, &output)
            case "tool_call":
                guard let event = Event(line, of: summary, &output) else { return }
                try toolCall(update, event, place, &output)
            default:
                if Self.betweenParts.contains(kind) { context.prompt = open }
                if !Self.knownUpdates.contains(kind), !Self.betweenParts.contains(kind) { output.doNotKnow() }
            }
        }
        return (batch, isBehind)
    }

    private typealias Output = SessionReader<Context>.Output

    private static let methods: Set<String> = ["session/update", "_x.ai/session/update"]
    /// What is noted between the parts of a prompt.
    private static let betweenParts: Set<String> = ["hook_execution", "hook_run_started", "hook_annotation", "image_compressed", "image_dropped"]
    private static let knownUpdates: Set<String> = [
        "agent_thought_chunk", "tool_call_update", "tool_call_delta_chunk", "plan", "plan_kept", "plan_cleared", "plan_executing",
        "available_commands_update", "current_mode_update", "config_option_update", "session_info_update", "usage_update",
        "turn_completed", "turn_usage", "response_started", "reasoning_completed", "response_completed", "retry_state",
        "auto_compact_started", "auto_compact_completed", "auto_compact_failed", "auto_compact_cancelled", "auto_continue_completed",
        "auto_recovery_started", "auto_recovery_exhausted", "compaction_checkpoint", "rewind_marker",
        "memory_flush_started", "memory_flush_completed", "memory_capture_activity", "memory_dream_queued", "memory_dream_started",
        "memory_dream_completed", "memory_session_saved", "memory_files", "hooks_changed", "plugins_changed", "plugin_updates_installed",
        "session_status", "session_summary_generated", "session_recap", "session_recap_unavailable", "last_turn_summary",
        "task_backgrounded", "task_completed", "background_tasks", "scheduled_task_created", "scheduled_task_fired",
        "scheduled_task_deleted", "monitor_event", "subagent_spawned", "subagent_progress", "subagent_finished", "workflow_updated",
        "goal_updated", "model_auto_switched", "model_changed", "served_model", "pending_interaction", "interaction_resolved",
        "diff_review", "feedback_request", "relay_sync_status"
    ]

    /// Nil if the line is not an update of this session.
    private static func update(_ line: JSONObject, of summary: Summary) -> JSONObject? {
        guard methods.contains(line.string("method").value ?? ""), let params = line.object("params").value,
              params.id("sessionId").value == summary.session else { return nil }
        return params.object("update").value
    }

    /// What a message says about itself.
    private struct Flags {
        var promptIndex: Int64?
        var isHidden = false
        var isHost = false
    }

    private static func flags(_ update: JSONObject, _ output: inout Output) -> Flags? {
        let meta = update.object("_meta")
        guard let fields = meta.value else {
            if meta.isMalformed { output.fail() }
            return meta.isMalformed ? nil : Flags()
        }
        let index = fields.count("promptIndex"), host = fields.flag("hostTurn")
        let hidden = ["hideFromScrollback", "syntheticPrompt"].map(fields.flag)
        guard !index.isMalformed, !host.isMalformed, !hidden.contains(where: \.isMalformed) else {
            output.fail()
            return nil
        }
        return Flags(promptIndex: index.value, isHidden: hidden.contains { $0.value == true }, isHost: host.value == true)
    }

    /// The other parts of a prompt, as far as the file went when it was listed, and where the line is that ends it.
    /// Lines that are broken are counted where they are read, and end nothing.
    private static func rest(
        of index: Int64, after offset: Int64, in input: SourceInput, _ summary: Summary
    ) throws -> (parts: [JSONObject], end: Int64) {
        let file = try ReadOnlyFile(input)
        var parts: [JSONObject] = [], position = offset
        while true {
            let read = try file.lines(from: position, byteLimit: 64 << 10)
            for line in read.lines where line.offset > offset && !line.isTruncated {
                guard let object = JSONObject(line.bytes) else { continue }
                var ignored = Output()
                guard let update = update(object, of: summary), let kind = update.string("sessionUpdate").value else { return (parts, line.offset) }
                if betweenParts.contains(kind) { continue }
                guard kind == "user_message_chunk", let flags = flags(update, &ignored), !flags.isHidden, flags.promptIndex == index else {
                    return (parts, line.offset)
                }
                parts.append(update)
            }
            position = read.next
            if !read.hasMore { return (parts, position) }
        }
    }

    // MARK: Records

    /// When something was said, and its name.
    private struct Event {
        let id: String
        let ms: Int64
        /// The session it was said in. Another one than this: the line is a copy.
        let session: String
        let isCopy: Bool
        var reference: String { SessionReference(id: id, at: ms, in: nil).text }

        /// Nil, and counted, if the line does not say.
        init?(_ line: JSONObject, of summary: Summary, _ output: inout Output) {
            let meta = line.object("params").value?.object("_meta") ?? .missing
            let id = meta.value?.id("eventId") ?? .missing, made = meta.value?.milliseconds("agentTimestampMs") ?? .missing
            guard !meta.isMalformed, !id.isMalformed, !made.isMalformed else { output.fail(); return nil }
            guard let id = id.value, let dash = id.lastIndex(of: "-"), dash > id.startIndex,
                  Int64(id[id.index(after: dash)...]) ?? -1 >= 0 else { output.doNotKnow(); return nil }
            (self.id, session) = (id, String(id[..<dash]))
            isCopy = session != summary.session
            if let made = made.value {
                ms = made
            } else if isCopy {
                // The line's own time is when it was copied, which would make another item of it.
                output.doNotKnow()
                return nil
            } else {
                let written = line.any("timestamp_us").isMissing
                    ? line.count("timestamp").then { $0.multipliedReportingOverflow(by: 1000) }.then { $0.overflow ? nil : $0.partialValue }
                    : line.count("timestamp_us").then { $0 / 1000 }
                guard let written = written.value, Double(written) < SessionTime.end else { output.fail(); return nil }
                ms = written
            }
        }
    }

    private struct Place {
        let input: SourceInput
        let offset: Int64
        let summary: Summary
    }

    /// `said` is what the item itself says it is to be kept from.
    private func add(
        _ kind: ActivityKind, _ detail: String? = nil, as reference: String, _ event: Event, _ place: Place,
        origin: PromptOrigin? = nil, said: Restrictions = [], text: String = "", _ output: inout Output
    ) throws {
        let record = try ActivityRecord(
            source: source, sourceReference: reference, sessionID: event.session, kind: kind, detail: detail,
            startMs: event.ms, original: .file(path: place.input.id, offset: place.offset),
            promptOrigin: origin, text: text)
        let isSubagent = place.summary.kind == .subagent
        if event.isCopy {
            // Among copies, one in a subagent's session goes first, whichever was read first.
            output.add(try Self.record(record, in: nil, keptFrom: said.union(isSubagent ? [.copied, .copiedBySubagent] : .copied)),
                       copyRank: isSubagent ? 1 : 2)
        } else {
            output.add(try Self.record(record, in: place.summary.folder, keptFrom: said.union(Self.restrictions(of: place.summary.kind))))
        }
    }

    private static let filter = MessageText(wrappers: MessageText.common)

    private static func take(_ part: JSONObject, into words: inout MessageWords, _ output: inout Output) {
        guard let content = part.object("content").value, let type = content.string("type").value else { return output.fail() }
        switch type {
        case "text":
            // With this, `text` is what the model was given for it.
            let typed = content.object("_meta").value?.string("displayText") ?? .missing
            let text = typed.isMissing ? content.string("text") : typed
            if let text = text.value { words.add(text, filter) } else { output.fail() }
        case "image", "audio", "resource", "resource_link": words.addAttachment()
        default: output.doNotKnow()
        }
    }

    private func prompt(_ parts: [JSONObject], _ event: Event, _ place: Place, _ output: inout Output) throws {
        // A subagent's task is kept as an event without its words, so what they look like does not matter.
        var words = MessageWords(isPrompt: place.summary.kind != .subagent)
        for part in parts { Self.take(part, into: &words, &output) }
        for _ in 0..<words.unknownBlocks { output.doNotKnow() }
        guard words.isMessage else { return }
        try add(.ownerTurn, as: event.reference, event, place, origin: .unknown, said: words.isFromAgent ? .delegated : [],
                text: words.text, &output)
    }

    private func reply(_ update: JSONObject, _ event: Event, _ place: Place, _ output: inout Output) throws {
        var words = MessageWords(isPrompt: false)
        Self.take(update, into: &words, &output)
        guard words.isMessage else { return }
        try add(.agentTurn, as: event.reference, event, place, text: words.text, &output)
    }

    private func toolCall(_ update: JSONObject, _ event: Event, _ place: Place, _ output: inout Output) throws {
        let id = update.id("toolCallId")
        guard let call = id.value else { return id.isMalformed ? output.fail() : output.doNotKnow() }
        // The title can hold what the tool was given.
        let name = update.object("_meta").value?.object("x.ai/tool").value?.label("name").value
        let reference = SessionReference.scope(session: event.session) + "/call:" + SessionReference.scope(session: call)
        try add(.toolCall, name, as: reference, event, place, &output)
    }
}
