import Foundation
import MinniCore
import RunirSources

/// What a line of the capture agent's minute log proves. The raw value is the
/// record's `detail`.
public enum MinuteLabel: String, CaseIterable, Sendable {
    /// At least one look at the screen or clipboard got past the check for a
    /// locked, sleeping or paused Mac. It does not say that anyone was there.
    case awake = "Awake and unlocked"
    /// Every look was stopped by that check. The log has one word for all of
    /// these, so they cannot be told apart.
    case stopped = "Locked, asleep or paused"
    /// Every look that got further found an excluded app, site, window or folder.
    case excluded = "Excluded from capture"
    case noPermission = "Capture off: no Accessibility permission"
    case noSettings = "Capture off: settings unreadable"
    case noPermissionOrSettings = "Capture off: no Accessibility permission, settings unreadable"
    /// There is a line, but what it says does not settle any of the above.
    case unknown = "Unknown"
    /// There are no lines for a while. The agent may have quit, the Mac may have
    /// slept, writing may have failed or the clock may have been moved.
    case missing = "Log missing"

    var kind: ActivityKind { self == .awake ? .presence : .gap }

    private static func names(_ outcomes: CaptureExitReason...) -> Set<String> { Set(outcomes.map(\.rawValue)) }
    /// Outcomes that are only reached once the agent has found the Mac in use.
    private static let pastTheCheck = names(
        .inserted, .insertedKeyframe, .insertedDelta, .ocrInserted, .dedupe, .nearDuplicate, .textMarker,
        .clipboardUnchanged, .clipboardNoFrontApp, .unknownURL, .pageNotReadable, .noWebFocus, .incompleteMetadata,
        .treeEmpty, .focusUnavailable, .secureField, .rateSkip, .warmupSkip, .debounceSkip, .ocrScheduled, .ocrRateLimited)
    private static let stops = names(.stopped, .clipboardStopped)
    private static let exclusions = names(.excludedApp, .privateWindow, .excludedDomain, .personalAreas)
    private static let permission = names(.axPermission, .clipboardAXUntrusted)
    private static let settings = names(.configUnavailable, .clipboardConfigUnavailable, .ocrConfirmConfigUnavailable)
    /// These come from before the check, or from a text recognition given up
    /// for one of several reasons, and neither support nor contradict a label.
    private static let silent = names(.noFrontApp, .ocrCancelled, .ocrConfirmStopped)

    /// Nil if there are no outcomes, as in lines from before the agent counted them.
    init?(outcomes: Set<String>) {
        if outcomes.isEmpty { return nil }
        let telling = outcomes.subtracting(Self.silent)
        let further = telling.subtracting(Self.stops)
        if telling.isEmpty {
            self = .unknown
        } else if !telling.isDisjoint(with: Self.pastTheCheck) {
            self = .awake
        } else if further.isEmpty {
            self = .stopped
        } else if further.isSubset(of: Self.exclusions) {
            self = .excluded
        } else if further.isSubset(of: Self.permission) {
            self = .noPermission
        } else if further.isSubset(of: Self.settings) {
            self = .noSettings
        } else if further.isSubset(of: Self.permission.union(Self.settings)) {
            self = .noPermissionOrSettings
        } else {
            self = .unknown
        }
    }
}

/// Reads `perf.log`, to which the agent adds a line about once a minute with
/// counts of what each look ended in since the line before.
///
/// A line names the minute it was written in and covers at least the 60 seconds
/// before that moment, so the start of the minute it names is always covered.
/// That instant is all a line proves, and all its record claims.
enum MinuteLog {
    private static let prefix = "minute-log:"
    /// More than the log holds in its 15 to 30 days.
    private static let stretchLimit = 1000

    /// What later lines need to know of earlier ones.
    private struct State: Codable {
        var minute: Int64?
        /// Sorted.
        var outcomes: [String] = []
        /// Empty until the clock first goes back. Then it keeps the minutes after
        /// that apart from the same minutes before it.
        var segment = ""
        var segments = 0
        /// The latest stretches without lines. If the clock goes back behind the
        /// end of one, there was none after all.
        var missing: [Stretch] = []
        struct Stretch: Codable {
            let reference: String
            let start, end: Int64
        }
    }

    static func read(_ input: SourceInput, source: SourceID, after cursor: SourceCursor?) throws -> SourceBatch {
        // Without its state a position is of no use: start over.
        let saved = cursor?.state.flatMap { try? JSONDecoder().decode(State.self, from: Data($0.utf8)) }
        var state = saved ?? State()
        let chunk = try ReadOnlyFile(input).lines(from: saved == nil ? 0 : cursor?.position ?? 0)
        var batch = SourceBatch(records: [], next: SourceCursor(position: 0), hasMore: chunk.hasMore)

        /// `again`: an earlier record with this reference is being replaced.
        func add(_ label: MinuteLabel, _ reference: String, from start: Int64, to end: Int64, again: Bool = false) throws {
            let record = try ActivityRecord(
                source: source, sourceReference: prefix + reference, kind: label.kind, detail: label.rawValue,
                startMs: start * 60_000, endMs: end * 60_000)
            if again { batch.records.removeAll { $0.sourceReference == record.sourceReference } }
            batch.records.append(record)
        }

        for line in chunk.lines {
            let fields = String(decoding: line.bytes, as: UTF8.self).split(separator: " ")
            // The agent also notes each snapshot here.
            if !line.isTruncated, fields.first?.hasPrefix("snapshot_") == true { batch.skipped += 1; continue }
            guard !line.isTruncated, let field = fields.first, field.hasPrefix("t="), let minute = Int64(field.dropFirst(2)),
                  (0..<Int64.max / 60_000).contains(minute) else { batch.failed += 1; continue }

            var outcomes = Self.outcomes(in: fields)
            let again = minute == state.minute
            if again {
                // Two lines in one minute, as after a restart or a small clock
                // change: what both saw together.
                outcomes.formUnion(state.outcomes)
            } else if let previous = state.minute, minute < previous {
                // The clock went back. If it was ahead before, the stretches it
                // skipped on the way there were not without lines after all.
                for missing in state.missing where minute < missing.end {
                    try add(.unknown, missing.reference, from: missing.start, to: missing.start, again: true)
                }
                state.missing.removeAll { minute < $0.end }
                state.segments += 1
                state.segment = "\(state.segments).\(previous)-\(minute):"
            } else if let previous = state.minute, minute > previous + 2 {
                // Lines are slightly over a minute apart, so a single minute
                // without one is normal. This is more than that.
                let missing = State.Stretch(
                    reference: "\(state.segment)missing-before:\(minute)", start: previous + 1, end: minute)
                try add(.missing, missing.reference, from: missing.start, to: missing.end)
                state.missing = (state.missing + [missing]).suffix(Self.stretchLimit)
            }
            state.minute = minute
            state.outcomes = outcomes.sorted()
            if let label = MinuteLabel(outcomes: outcomes) {
                try add(label, "\(state.segment)\(minute)", from: minute, to: minute, again: again)
            } else {
                batch.skipped += 1
            }
        }
        batch.next = SourceCursor(position: chunk.next, state: try encodeCursorState(state))
        return batch
    }

    /// Outcomes that happened at least once. One this adapter does not know
    /// counts as "other", so that the cursor holds no words from the file.
    private static func outcomes(in fields: [Substring]) -> Set<String> {
        var outcomes: Set<String> = []
        for field in fields where field.hasPrefix("reason_") {
            let parts = field.dropFirst("reason_".count).split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let count = Int(parts[1]), count > 0 else { continue }
            outcomes.insert(CaptureExitReason(rawValue: String(parts[0]))?.rawValue ?? "other")
        }
        return outcomes
    }
}
