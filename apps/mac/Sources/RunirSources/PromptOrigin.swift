/// Where a prompt to an agent came from, as far as its source says. The rule is
/// in README.md. It never claims more than the source shows: a prompt through
/// an app may well have been typed by the owner, and nothing here says it was not.
public enum PromptOrigin: String, CaseIterable, Sendable {
    /// The tool says a person wrote it, or it was typed in the tool's own terminal.
    case typed
    /// It came through an app or SDK that drives the tool. `startedFrom` says which.
    case app
    /// Another agent sent it. Such a prompt is `subagent-work` without text.
    case parentAgent = "parent-agent"
    /// The source does not say.
    case unknown
}

extension ActivityRecord {
    /// The `detail` of `subagent-work` that is not a tool call. Tool names
    /// cannot contain a space, so no tool can be mistaken for one of these.
    public static let delegatedPrompt = "delegated prompt"
    public static let delegatedReply = "delegated reply"
    /// A prompt that the source shows no person sent, though not which program did.
    public static let automatedPrompt = "automated prompt"
}

/// What a prompt's own words give away about who sent it.
enum PromptForm {
    /// Openings written by software that passes one agent's message to
    /// another. Only fixed forms known from that software belong here.
    static func isFromAgent(_ text: String) -> Bool {
        let line = text.drop { $0.isWhitespace }.prefix(300).prefix { !$0.isNewline }
        if line.hasPrefix("["), line.hasSuffix(" sent this message, not the user.]") { return true }
        return line.hasPrefix("Act as the ") && line.hasSuffix(" sub-agent for this task.")
    }
}
