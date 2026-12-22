import Foundation
import MinniCore
import RunirSources

extension ActivityKind {
    /// What was said, as transcribed by the source.
    public static let audio: ActivityKind = "audio"
}

extension WithholdingReason {
    public static let audio: WithholdingReason = "audio"
    /// Made from something the capture agent excludes.
    public static let containsExcludedSource: WithholdingReason = "contains-excluded-source"
}

/// One row of the capture store's `events` table.
struct CapturedEvent {
    enum Origin { case captured, imported }

    static let columns = "e.rowid, e.id, e.app, e.bundle_id, e.window_title, e.url, e.source, e.ts_ms, e.kind, e.flags, e.created_ms, e.text_hash"

    let row: Int64
    let id: String
    let app: String
    let bundleID: String
    let windowTitle: String
    let address: String?
    /// Nil if it came from something this adapter does not know.
    let origin: Origin?
    let timeMs: Int64
    let kind: String
    private let flags: String
    private let createdMs: Int64
    private let textHash: String

    init(_ row: CaptureDatabase.Row) {
        self.row = row.integer(0)
        id = row.text(1) ?? ""
        app = row.text(2) ?? ""
        bundleID = row.text(3) ?? ""
        windowTitle = row.text(4) ?? ""
        address = row.text(5)
        origin = switch row.text(6) {
        case "minni": .captured
        case "pieces-import": .imported
        default: nil
        }
        timeMs = row.integer(7)
        kind = row.text(8) ?? ""
        flags = row.text(9) ?? ""
        createdMs = row.integer(10)
        textHash = row.text(11) ?? ""
    }

    /// Differs when an event was deleted and another, or the same one, was added
    /// under its id and row number. A hash, because an import may put anything
    /// in an id, and what holds this outlives the event.
    var version: String { Self.version(id: id, createdMs: createdMs, textHash: textHash) }
    static func version(id: String, createdMs: Int64, textHash: String) -> String {
        hexDigest(Data("\(createdMs)\0\(textHash)\0\(id)".utf8))
    }

    // MARK: Reference

    private static let prefix = "event:"
    private static let plain = CharacterSet(charactersIn: "a"..."z").union(CharacterSet(charactersIn: "A"..."Z"))
        .union(CharacterSet(charactersIn: "0"..."9")).union(CharacterSet(charactersIn: "-_."))

    /// The id itself if it is plain, as the agent's own ids are. An import may
    /// use any text. The rest is percent-encoded and marked, so that it cannot
    /// be taken for a minute's reference, nor two ids that only look the same in
    /// Unicode for one.
    static func reference(id: String) -> String? {
        id.addingPercentEncoding(withAllowedCharacters: plain).map { $0 == id ? id : prefix + $0 }
    }

    /// Nil if the reference is not an event's.
    static func id(reference: String) -> String? {
        if reference.hasPrefix(prefix) { return String(reference.dropFirst(prefix.count)).removingPercentEncoding }
        return reference.contains(":") ? nil : reference
    }

    // MARK: Record

    /// Nil when the row is not one this adapter understands, or its id is a
    /// secret: masked it could not be found again.
    ///
    /// The agent masks an event when it stores it and once more whenever it gives
    /// it to a reader, since a row can be older than a mask rule. So does this.
    func record(source: SourceID, database: String, text: String, mask: inout CredentialMask) -> ActivityRecord? {
        let (activity, label): (ActivityKind, String)
        switch kind {
        case "ax": (activity, label) = (.screenText, "Accessibility text")
        case "ocr": (activity, label) = (.screenText, "Screen text")
        case "browser": (activity, label) = (.screenText, "Browser")
        case "clipboard": (activity, label) = (.clipboard, "Clipboard")
        case "audio": (activity, label) = (.audio, "Audio")
        default: return nil
        }
        guard let origin, !id.isEmpty, mask(id, isRepeated: false) == id, let reference = Self.reference(id: id),
              let flags = try? JSONDecoder().decode([String].self, from: Data(flags.utf8)) else { return nil }
        // The flags, and the kind, for which the agent withholds an event from
        // readers outside this Mac.
        let reasons: Set<WithholdingReason> = [.localOnly, .audio, .containsExcludedSource]
        var withholding = reasons.intersection(flags.map { WithholdingReason(rawValue: $0) })
        if activity == .audio { withholding.insert(.audio) }
        return try? ActivityRecord(
            source: source, sourceReference: reference, kind: activity,
            detail: label + (flags.contains("delta") ? ", new lines only" : "") + (origin == .imported ? ", imported" : ""),
            startMs: timeMs, appName: app.isEmpty ? nil : mask(app), appID: bundleID.isEmpty ? nil : mask(bundleID),
            windowTitle: windowTitle.isEmpty ? nil : mask(windowTitle), address: address.map { mask($0) },
            original: .row(database: database, id: id), text: mask(text, isRepeated: false), withholding: withholding, sourceRevision: version)
    }
}

/// The capture agent's `TextMask`. It is slow, and neighbouring events mostly
/// share an app, title and address, so each of those is masked once.
struct CredentialMask {
    private var known: [String: String] = [:]

    mutating func callAsFunction(_ text: String, isRepeated: Bool = true) -> String {
        guard isRepeated else { return TextMask.credentials(text) }
        if let masked = known[text] { return masked }
        let masked = TextMask.credentials(text)
        known[text] = masked
        return masked
    }
}

/// The capture agent's own gate under one set of settings, asked about events as
/// they are read. A stored event holds less than the agent saw, so this is a
/// second line of defence that can miss a reason to refuse; README.md lists
/// which. Neighbouring events mostly share an app, title and address, so each
/// combination is asked about once.
struct EventGate {
    private struct Question: Hashable {
        let origin: CapturedEvent.Origin?
        let bundleID, app, windowTitle: String
        let address: String?
    }
    private let gate: CaptureGate
    private var answers: [Question: Bool] = [:]

    init(_ settings: CaptureSettings) { gate = CaptureGate(config: settings.config) }

    mutating func allows(_ event: CapturedEvent) -> Bool {
        let question = Question(
            origin: event.origin, bundleID: event.bundleID, app: event.app,
            windowTitle: event.windowTitle, address: event.address)
        if let known = answers[question] { return known }
        let answer = decide(event)
        answers[question] = answer
        return answer
    }

    private func decide(_ event: CapturedEvent) -> Bool {
        let app = AppIdentity(bundleID: event.bundleID, name: event.app)
        let decision: GateDecision
        switch event.origin {
        case .captured:
            // The agent takes a captured address from the page itself, so it is
            // checked as a page address. Whether the app may show pages of its
            // own scheme is not stored, so it is not assumed.
            decision = gate.authorize(app: app, window: WindowMetadata(
                title: event.windowTitle, url: event.address, webAreaURLs: [event.address].compactMap { $0 }))
        case .imported:
            // As the agent's own importer asks.
            decision = gate.authorize(
                app: app, window: WindowMetadata(title: event.windowTitle, url: event.address), allowUndecided: true)
        case nil: return false
        }
        if case .allowed = decision { return true }
        return false
    }
}
