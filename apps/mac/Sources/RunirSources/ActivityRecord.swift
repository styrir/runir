import CryptoKit
import Foundation

/// The one rule for when two names are the same: they are compared in Unicode
/// NFC. That is the same answer Swift's `==` gives, but as bytes, so hashes,
/// database keys and filters agree with it. Applied to source names, kinds and
/// project ids where they enter, and to a reference when its id is computed.
func canonicalName(_ name: String) -> String {
    name.utf8.allSatisfy { $0 < 0x80 } ? name : name.precomposedStringWithCanonicalMapping
}

/// Which source a record came from, e.g. "claude-code". An open set: a new
/// adapter picks a new name and nothing here changes.
public struct SourceID: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = canonicalName(rawValue) }
    public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// What happened. An open set too; these are the kinds known today.
public struct ActivityKind: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = canonicalName(rawValue) }
    public init(stringLiteral value: String) { self.init(rawValue: value) }

    /// Someone prompted an agent, and as far as the source shows it was neither
    /// another agent nor a script. `promptOrigin` says what is known about who.
    public static let ownerTurn: ActivityKind = "owner-turn"
    /// An agent replied.
    public static let agentTurn: ActivityKind = "agent-turn"
    /// An agent called a tool. `detail` is the tool's name.
    public static let toolCall: ActivityKind = "tool-call"
    /// Anything between an agent and its subagent, what the subagent did, and
    /// prompts of runs that no person started by hand. `detail` is
    /// `delegatedPrompt`, `delegatedReply`, `automatedPrompt` or the tool's name.
    /// Never has text: a task given to an agent is the input of a tool call.
    public static let subagentWork: ActivityKind = "subagent-work"
    /// Text read from the screen.
    public static let screenText: ActivityKind = "screen-text"
    public static let clipboard: ActivityKind = "clipboard"
    /// A source proved the owner's Mac was in use.
    public static let presence: ActivityKind = "presence"
    /// A source proved nothing could be recorded. `detail` is the reason.
    public static let gap: ActivityKind = "gap"
}

/// Why a source keeps an item from readers outside this Mac. An open set:
/// whatever the reason, a record that has one must not be given to them, nor
/// counted, quoted or summarised for them.
public struct WithholdingReason: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let localOnly: WithholdingReason = "local-only"
}

/// Where the original of a record lives, so it can be opened again read-only.
public enum OriginalPointer: Hashable, Sendable {
    /// A byte offset in a file.
    case file(path: String, offset: Int64)
    /// A row in another program's database.
    case row(database: String, id: String)
}

public struct ProjectAttribution: Hashable, Sendable {
    public let projectID: String
    /// 0 (a guess) to 1 (proven).
    public let confidence: Double
    public let rule: ProjectResolver.Rule?
    public init(projectID: String, confidence: Double, rule: ProjectResolver.Rule? = nil) {
        self.rule = rule
        self.projectID = canonicalName(projectID)
        self.confidence = confidence
    }
}

public struct Project: Hashable, Sendable {
    public let id: String
    public let name: String
    /// The repository or folder the project lives in, when it has one.
    public let rootFolder: String?
    public init(id: String, name: String, rootFolder: String? = nil) {
        self.id = canonicalName(id)
        self.name = name
        self.rootFolder = rootFolder
    }
}

/// The one shape every source maps into. README.md describes each field.
public struct ActivityRecord: Equatable, Sendable {
    public let id: String
    public let source: SourceID
    /// As the source spells it, so it can be looked up there again.
    public let sourceReference: String
    public let sessionID: String?
    public let kind: ActivityKind
    public let detail: String?
    public let startMs: Int64
    public let endMs: Int64
    public let workingFolder: String?
    public let branch: String?
    public internal(set) var startedFrom: String?
    public let appName: String?
    public let appID: String?
    public let windowTitle: String?
    public let address: String?
    public let original: OriginalPointer?
    /// Where a prompt came from. Nil for everything that is not a prompt.
    public let promptOrigin: PromptOrigin?
    /// True only when the source shows that no person sent this prompt just
    /// then: a delegated task, or a scheduled or batch run.
    public let isAutomatedPrompt: Bool
    /// At most `maximumTextBytes`; anything after that is cut off.
    public let text: String
    /// Not empty means: for readers on this Mac only.
    public let withholding: Set<WithholdingReason>
    /// The source's own mark of this version of the item, such as a hash of its
    /// row. Differs if the source deleted the item and reused its reference.
    public let sourceRevision: String?
    /// Set only by `ActivityStore.attribute`; an adapter cannot supply it.
    public internal(set) var project: ProjectAttribution?

    /// The most text one record keeps, in bytes of UTF-8. The rest stays where
    /// `original` points, and cannot be searched.
    public static let maximumTextBytes = 256 << 10

    /// Throws `ActivityStoreError.invalidRecord` when the source or reference
    /// is empty or the record ends before it starts. Adapters count that as a
    /// failed item.
    public init(
        source: SourceID, sourceReference: String, sessionID: String? = nil,
        kind: ActivityKind, detail: String? = nil, startMs: Int64, endMs: Int64? = nil,
        workingFolder: String? = nil, branch: String? = nil, startedFrom: String? = nil,
        appName: String? = nil, appID: String? = nil, windowTitle: String? = nil,
        address: String? = nil, original: OriginalPointer? = nil,
        promptOrigin: PromptOrigin? = nil, isAutomatedPrompt: Bool = false, text: String = "",
        withholding: Set<WithholdingReason> = [], sourceRevision: String? = nil
    ) throws {
        guard !source.rawValue.isEmpty, !sourceReference.isEmpty, !kind.rawValue.isEmpty else {
            throw ActivityStoreError.invalidRecord("source, reference and kind are required")
        }
        guard !source.rawValue.utf8.contains(0), !sourceReference.utf8.contains(0) else {
            throw ActivityStoreError.invalidRecord("source and reference cannot contain a zero byte")
        }
        let endMs = endMs ?? startMs
        guard endMs >= startMs else {
            throw ActivityStoreError.invalidRecord("a record cannot end before it starts")
        }
        self.init(
            storedID: Self.id(source: source, sourceReference: sourceReference), source: source, sourceReference: sourceReference,
            sessionID: sessionID, kind: kind, detail: detail, startMs: startMs, endMs: endMs,
            workingFolder: workingFolder, branch: branch, startedFrom: startedFrom,
            appName: appName, appID: appID, windowTitle: windowTitle, address: address,
            original: original, promptOrigin: promptOrigin, isAutomatedPrompt: isAutomatedPrompt,
            text: Self.shortened(text), withholding: withholding, sourceRevision: sourceRevision, project: nil)
    }

    private static func shortened(_ text: String) -> String {
        guard text.utf8.count > maximumTextBytes else { return text }
        var end = text.utf8.index(text.startIndex, offsetBy: maximumTextBytes)
        // Not in the middle of a character's bytes.
        while text.utf8[end] & 0xC0 == 0x80 { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }

    /// For rows the store already checked and hashed when they came in.
    init(
        storedID: String, source: SourceID, sourceReference: String, sessionID: String?,
        kind: ActivityKind, detail: String?, startMs: Int64, endMs: Int64,
        workingFolder: String?, branch: String?, startedFrom: String?,
        appName: String?, appID: String?, windowTitle: String?, address: String?,
        original: OriginalPointer?, promptOrigin: PromptOrigin?, isAutomatedPrompt: Bool, text: String,
        withholding: Set<WithholdingReason>, sourceRevision: String?, project: ProjectAttribution?
    ) {
        id = storedID
        self.source = source
        self.sourceReference = sourceReference
        self.sessionID = sessionID
        self.kind = kind
        self.detail = detail
        self.startMs = startMs
        self.endMs = endMs
        self.workingFolder = workingFolder
        self.branch = branch
        self.startedFrom = startedFrom
        self.appName = appName
        self.appID = appID
        self.windowTitle = windowTitle
        self.address = address
        self.original = original
        self.promptOrigin = promptOrigin
        self.isAutomatedPrompt = isAutomatedPrompt
        self.text = text
        self.withholding = withholding
        self.sourceRevision = sourceRevision
        self.project = project
    }

    public var start: Date { Date(timeIntervalSince1970: Double(startMs) / 1000) }
    public var end: Date { Date(timeIntervalSince1970: Double(endMs) / 1000) }

    /// SHA-256 of the source name, a zero byte and the source's own reference,
    /// both as UTF-8 in NFC, in lowercase hex.
    public static func id(source: SourceID, sourceReference: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: Data("\(source.rawValue)\0\(canonicalName(sourceReference))".utf8)) {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 15)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
}

/// Printing or dumping a record, alone or inside something else, must not put
/// captured text in a log.
extension ActivityRecord: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["id": id, "source": source.rawValue, "kind": kind.rawValue], displayStyle: .struct)
    }
    public var description: String { "ActivityRecord(\(source.rawValue) \(kind.rawValue) \(id.prefix(12)))" }
    public var debugDescription: String { description }
}

extension Date {
    /// Whole milliseconds since 1970, the unit records and time ranges use.
    public var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
