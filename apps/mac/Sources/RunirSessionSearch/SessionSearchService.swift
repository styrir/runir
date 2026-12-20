import Foundation
import RunirSources

public struct SessionSearchRequest: Sendable, Equatable {
    /// Required by a project-bound grant; optional for a global grant, where it narrows to one listed project.
    public let project: String?
    public let query: String
    public let tokenBudget: Int
    public let fromMs: Int64?
    public let toMs: Int64?
    public let sources: [String]?

    public init(
        project: String?,
        query: String,
        tokenBudget: Int,
        fromMs: Int64? = nil,
        toMs: Int64? = nil,
        sources: [String]? = nil
    ) {
        self.project = project
        self.query = query
        self.tokenBudget = tokenBudget
        self.fromMs = fromMs
        self.toMs = toMs
        self.sources = sources
    }
}

public enum SessionSearchErrorCode: String, Sendable, Equatable {
    case invalid = "session_search_invalid"
    case denied = "session_search_denied"
    case unavailable = "session_search_unavailable"
}

public enum SessionSearchOutcome: Sendable, Equatable {
    case ok(json: String)
    case error(status: Int, code: SessionSearchErrorCode)
}

public struct SessionReadRequest: Sendable, Equatable {
    public let ref: String
    public let tokenBudget: Int

    public init(ref: String, tokenBudget: Int) {
        self.ref = ref
        self.tokenBudget = tokenBudget
    }
}

public enum SessionReadErrorCode: String, Sendable, Equatable {
    case invalid = "session_read_invalid"
    case denied = "session_read_denied"
    case unavailable = "session_read_unavailable"
}

public enum SessionReadOutcome: Sendable, Equatable {
    case ok(json: String)
    case error(status: Int, code: SessionReadErrorCode)
}

public struct SessionReaderContext: Sendable, Equatable {
    public let checksAllowed: Bool
    public let readerAvailable: Bool

    public init(checksAllowed: Bool = true, readerAvailable: Bool = true) {
        self.checksAllowed = checksAllowed
        self.readerAvailable = readerAvailable
    }
}

private enum SessionSpeaker: String {
    case owner
    case promptViaApp = "prompt_via_app"
    case promptUnverifiedOrigin = "prompt_unverified_origin"
    case agent
}

private enum SessionFreshnessStatus: String {
    case indexed
    case notYetIndexed = "not_yet_indexed"
    case indexingDelayed = "indexing_delayed"
    case unreadableInputs = "unreadable_inputs"
    case checksNotAllowed = "checks_not_allowed"
    case readerUnavailable = "reader_unavailable"

    /// Exact `cl100k_base` upper bound for one `{"source":"...","status":"..."}` entry (+1 BPE safety margin).
    var tokenUpperBound: Int {
        switch self {
        case .indexed: return 12
        case .notYetIndexed, .indexingDelayed, .unreadableInputs, .checksNotAllowed, .readerUnavailable: return 14
        }
    }
}

private struct FreshnessEntry {
    let source: String
    let status: SessionFreshnessStatus
}

private struct RenderedHit {
    let ref: String
    let source: String
    let label: String?
    /// A global grant's project label (a canonical key or "unassigned") and main checkout folder name; nil for
    /// project-bound grants.
    let project: String?
    let projectName: String?
    let speaker: SessionSpeaker
    let startedFrom: String?
    let occurredAtMs: Int64?
    let escapedSnippet: String
    let snippetTruncated: Bool

    func tokenUpperBound(withEscapedSnippet snippetOverride: String? = nil) -> Int {
        let snippetBytes = (snippetOverride ?? escapedSnippet).utf8.count
        // Exact cl100k_base worst-case per-hit fixed overhead (measured across all enum values) = 23,
        // plus +2 BPE quote-split safety margins for `ref` and `snippet`.
        let fixed = 25
            + (label != nil ? 6 : 0)
            + (occurredAtMs != nil ? 12 : 0)
        let dynamic = ref.utf8.count
            + (project.map { SessionSearchService.jsonEscape($0).utf8.count + 6 } ?? 0)
            + (projectName.map { SessionSearchService.jsonEscape($0).utf8.count + 8 } ?? 0)
            + (startedFrom.map { SessionSearchService.jsonEscape($0).utf8.count + 4 } ?? 0)
            + snippetBytes
        return fixed + dynamic
    }

    func encodeJSON() -> String {
        var parts = [
            "\"ref\":\"\(SessionSearchService.jsonEscape(ref))\"",
            "\"source\":\"\(SessionSearchService.jsonEscape(source))\""
        ]
        if let label {
            parts.append("\"label\":\"\(SessionSearchService.jsonEscape(label))\"")
        }
        if let project {
            parts.append("\"project\":\"\(SessionSearchService.jsonEscape(project))\"")
        }
        if let projectName {
            parts.append("\"project_name\":\"\(SessionSearchService.jsonEscape(projectName))\"")
        }
        parts.append("\"speaker\":\"\(speaker.rawValue)\"")
        if let startedFrom {
            parts.append("\"started_from\":\"\(SessionSearchService.jsonEscape(startedFrom))\"")
        }
        if let occurredAtMs {
            parts.append("\"occurred_at_ms\":\(occurredAtMs)")
        }
        parts.append("\"snippet\":\"\(escapedSnippet)\"")
        parts.append("\"snippet_truncated\":\(snippetTruncated ? "true" : "false")")
        return "{\(parts.joined(separator: ","))}"
    }
}

public final class SessionSearchService: @unchecked Sendable {
    public static let minTokenBudget = 100
    public static let minReadTokenBudget = 64
    public static let maxTokenBudget = 16_384
    private static let maxQueryChars = 1_024
    private static let defaultMaxHits = 20
    private static let preMaskScanLimit = 128
    private static let maxSnippetCharacters = 280
    private static let minSnippetBytes = 8
    private static let base64URLScalars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    private let storeDirectory: URL
    private let policy: SessionGrantPolicy
    private let cipher: SessionReferenceCipher
    private let refreshPolicy: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var enabled: Bool
    private var readEnabled: Bool

    public init(
        storeDirectory: URL,
        policy: SessionGrantPolicy,
        cipher: SessionReferenceCipher,
        enabled: Bool = true,
        readEnabled: Bool = false,
        refreshPolicy: (@Sendable () -> Void)? = nil
    ) {
        self.storeDirectory = storeDirectory
        self.policy = policy
        self.cipher = cipher
        self.enabled = enabled
        self.readEnabled = readEnabled
        self.refreshPolicy = refreshPolicy
    }

    public func setEnabled(_ value: Bool) {
        lock.withLock { enabled = value }
    }

    public var isEnabled: Bool {
        lock.withLock { enabled }
    }

    public func setReadEnabled(_ value: Bool) {
        lock.withLock { readEnabled = value }
    }

    public var isReadEnabled: Bool {
        lock.withLock { enabled && readEnabled }
    }

    public func search(
        bearerToken: String,
        request: SessionSearchRequest,
        nowMs: Int64? = nil,
        clock: (() -> Int64)? = nil,
        readerContext: SessionReaderContext = SessionReaderContext(),
        onBeforeDelivery: (() -> Void)? = nil
    ) -> SessionSearchOutcome {
        refreshPolicy?()
        guard isEnabled else {
            return .error(status: 404, code: .unavailable)
        }
        guard let validated = validateRequest(request) else {
            return .error(status: 400, code: .invalid)
        }
        let readClock: () -> Int64 = clock ?? { nowMs ?? Int64(Date().timeIntervalSince1970 * 1000) }
        let authNowMs = readClock()
        guard let grant = policy.authenticateSearch(bearerToken: bearerToken, nowMs: authNowMs) else {
            return .error(status: 403, code: .denied)
        }
        guard let scope = grant.searchScope(forProject: validated.project) else {
            // Only a global grant may omit the project; a project-bound grant still answers that with 400.
            return .error(status: validated.project == nil ? 400 : 403, code: validated.project == nil ? .invalid : .denied)
        }

        // Compute effective sources = grant.allowedSources (never widened by caller);
        // optional caller filter narrows to requested base sources and/or T3 attribution label.
        let requestedBaseSources: Set<SourceID>?
        let includeT3Label: Bool
        if let requested = validated.sources {
            let bases = Set(requested.filter { $0 != "t3-code" }.map(SourceID.init(rawValue:)))
            includeT3Label = requested.contains("t3-code")
            requestedBaseSources = bases.isEmpty ? nil : bases
        } else {
            requestedBaseSources = nil
            includeT3Label = false
        }
        let freshnessScopeSources: Set<SourceID>
        if let bases = requestedBaseSources, !includeT3Label {
            freshnessScopeSources = grant.allowedSources.intersection(bases)
        } else {
            freshnessScopeSources = grant.allowedSources
        }

        let snapshot: AuthorizedSessionSnapshot
        do {
            if let store = try ActivityStore(forReading: storeDirectory) {
                snapshot = try store.authorizedSessionSearch(
                    AuthorizedSessionQuery(
                        projectScope: scope,
                        allowedSources: grant.allowedSources,
                        requestedBaseSources: requestedBaseSources,
                        requireT3Label: includeT3Label,
                        query: validated.query,
                        timeMs: validated.timeRange,
                        scanLimit: Self.preMaskScanLimit
                    )
                )
            } else {
                // Store does not exist yet: honest empty + not_yet_indexed / reader_unavailable readiness.
                let emptyReadiness = Dictionary(
                    uniqueKeysWithValues: freshnessScopeSources.map { ($0, AuthorizedSourceReadiness.notYetIndexed) }
                )
                snapshot = AuthorizedSessionSnapshot(
                    hits: [],
                    hasMore: false,
                    authorizedNewestMs: nil,
                    sourceReadiness: emptyReadiness
                )
            }
        } catch {
            return .error(status: 503, code: .unavailable)
        }

        let freshnessSources = buildFreshnessSources(
            allowedSources: freshnessScopeSources,
            snapshotReadiness: snapshot.sourceReadiness,
            readerContext: readerContext
        )

        // Assemble budgeted canonical JSON envelope strictly within request.tokenBudget.
        let candidate = buildBudgetedEnvelope(
            grant: grant,
            query: validated.query,
            snapshot: snapshot,
            freshnessSources: freshnessSources,
            tokenBudget: validated.tokenBudget
        )

        // Revalidate disable switch, live reloaded grant/scope/masking bounds, and fresh clock expiry
        // BEFORE returning any result (including 400 budget errors, avoiding a 400-vs-403 metadata oracle).
        onBeforeDelivery?()
        refreshPolicy?()
        guard isEnabled else {
            return .error(status: 404, code: .unavailable)
        }
        let deliveryNowMs = readClock()
        guard let liveGrant = policy.activeGrant(grantID: grant.grantID, for: .search, nowMs: deliveryNowMs),
              liveGrant.matchesDeliveryScope(of: grant) else {
            return .error(status: 403, code: .denied)
        }
        guard let serialized = candidate else {
            return .error(status: 400, code: .invalid)
        }

        return .ok(json: serialized)
    }

    /// Opens exactly one authorized session passage from an opaque `runir_session_search` reference.
    /// Enforces grant, project, source revision, masking, and current eligibility BEFORE loading text
    /// and AGAIN before delivery. Never accepts a local path or bare database ID as authority.
    public func read(
        bearerToken: String,
        request: SessionReadRequest,
        nowMs: Int64? = nil,
        clock: (() -> Int64)? = nil,
        onBeforeDelivery: (() -> Void)? = nil
    ) -> SessionReadOutcome {
        refreshPolicy?()
        guard isReadEnabled else {
            return .error(status: 404, code: .unavailable)
        }
        guard Self.isValidOpaqueRef(request.ref),
              request.tokenBudget >= Self.minReadTokenBudget,
              request.tokenBudget <= Self.maxTokenBudget else {
            return .error(status: 400, code: .invalid)
        }
        let readClock: () -> Int64 = clock ?? { nowMs ?? Int64(Date().timeIntervalSince1970 * 1000) }
        guard let grant = policy.authenticateSession(
            bearerToken: bearerToken,
            nowMs: readClock()
        ) else {
            return .error(status: 403, code: .denied)
        }
        guard let verified = cipher.verifyReadReference(request.ref, grant: grant) else {
            return .error(status: 403, code: .denied)
        }

        let readQuery = AuthorizedSessionReadQuery(
            recordID: verified.recordID,
            macProjectID: grant.isGlobal ? nil : grant.macProjectID,
            allowedSources: grant.allowedSources
        )
        let loadVerifiedPassage: () throws -> AuthorizedSessionPassage? = { [storeDirectory, policy, self] in
            guard let store = try ActivityStore(forReading: storeDirectory) else {
                return nil
            }
            guard let loaded = try store.authorizedSessionRead(
                readQuery,
                verifyPreLoad: { meta in
                    self.refreshPolicy?()
                    guard self.isReadEnabled,
                          let liveGrant = policy.activeGrant(grantID: grant.grantID, for: .read, nowMs: readClock()),
                          liveGrant.matchesDeliveryScope(of: grant, requiredSource: meta.source) else {
                        return false
                    }
                    // Unconditional Stage-1 metadata & source-revision check BEFORE records.text is loaded.
                    return SessionReferenceCipher.metadataRevisionPrefixHex(of: meta) == verified.metaPrefixHex
                }
            ) else {
                return nil
            }
            guard SessionReferenceCipher.revisionPrefixHex(of: loaded) == verified.revisionPrefixHex else {
                return nil
            }
            return loaded
        }

        let passage: AuthorizedSessionPassage
        do {
            guard let loaded = try loadVerifiedPassage() else {
                return .error(status: 403, code: .denied)
            }
            passage = loaded
        } catch {
            return .error(status: 503, code: .unavailable)
        }

        let maskedFull = SessionTextMask.maskForRecipient(
            passage.text,
            locality: grant.locality,
            ownerEmails: grant.ownerEmails
        )
        guard !maskedFull.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error(status: 403, code: .denied)
        }

        let (speaker, startedFrom) = Self.speakerAttribution(
            kind: passage.kind,
            promptOrigin: passage.promptOrigin,
            startedFrom: passage.startedFrom,
            locality: grant.locality,
            ownerEmails: grant.ownerEmails
        )
        let label = passage.isT3Attributed ? "t3-code" : nil
        let occurredAtMs: Int64? = passage.startMs >= 0 ? passage.startMs : nil

        let candidate = Self.buildBudgetedReadEnvelope(
            source: passage.source.rawValue,
            label: label,
            speaker: speaker,
            startedFrom: startedFrom,
            occurredAtMs: occurredAtMs,
            maskedText: maskedFull,
            tokenBudget: request.tokenBudget
        )

        // Revalidate disable switch, live reloaded grant + live clock expiry, current store eligibility/revision,
        // AND delivery-time masking BEFORE returning any result (including 400 budget errors, avoiding a 400-vs-403 oracle).
        onBeforeDelivery?()
        refreshPolicy?()
        guard isReadEnabled else {
            return .error(status: 404, code: .unavailable)
        }
        guard let liveGrant = policy.activeGrant(grantID: grant.grantID, for: .read, nowMs: readClock()),
              liveGrant.matchesDeliveryScope(of: grant, requiredSource: passage.source) else {
            return .error(status: 403, code: .denied)
        }
        do {
            guard (try loadVerifiedPassage()) != nil else {
                return .error(status: 403, code: .denied)
            }
        } catch {
            return .error(status: 503, code: .unavailable)
        }
        guard let built = candidate else {
            return .error(status: 400, code: .invalid)
        }
        // Re-verify masking right before delivery: masked text must be idempotent under recipient masking and never echo bearer token.
        let remasked = SessionTextMask.maskForRecipient(
            built.fittedText,
            locality: grant.locality,
            ownerEmails: grant.ownerEmails
        )
        guard remasked == built.fittedText, !built.json.contains(bearerToken) else {
            return .error(status: 403, code: .denied)
        }

        return .ok(json: built.json)
    }

    private static func isValidOpaqueRef(_ ref: String) -> Bool {
        guard ref.hasPrefix("sref_") else { return false }
        let suffix = ref.dropFirst(5)
        guard suffix.count >= 32, suffix.count <= 512 else { return false }
        return suffix.unicodeScalars.allSatisfy { base64URLScalars.contains($0) }
    }

    private static func buildBudgetedReadEnvelope(
        source: String,
        label: String?,
        speaker: SessionSpeaker,
        startedFrom: String?,
        occurredAtMs: Int64?,
        maskedText: String,
        tokenBudget: Int
    ) -> (json: String, fittedText: String)? {
        // Exact cl100k_base worst-case fixed overhead for:
        // {"ok":true,"value":{"untrusted":true,"masked":true,"source":"...","speaker":"...","text":"","truncated":false}}
        // Measured max = 39 tokens (claude-code + prompt_unverified_origin); +2 safety margin = 41.
        let fixed = 41
            + (label != nil ? 6 : 0)
            + (occurredAtMs != nil ? 12 : 0)
            + (startedFrom.map { jsonEscape($0).utf8.count + 6 } ?? 0)
        let maxTextBytes = tokenBudget - fixed
        guard maxTextBytes >= 1 else { return nil }

        let (fittedText, wasTruncated) = fitEscapedUTF8(maskedText, maxEscapedBytes: maxTextBytes)
        guard !fittedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        var parts = [
            "\"untrusted\":true",
            "\"masked\":true",
            "\"source\":\"\(jsonEscape(source))\""
        ]
        if let label {
            parts.append("\"label\":\"\(jsonEscape(label))\"")
        }
        parts.append("\"speaker\":\"\(speaker.rawValue)\"")
        if let startedFrom {
            parts.append("\"started_from\":\"\(jsonEscape(startedFrom))\"")
        }
        if let occurredAtMs {
            parts.append("\"occurred_at_ms\":\(occurredAtMs)")
        }
        parts.append("\"text\":\"\(jsonEscape(fittedText))\"")
        parts.append("\"truncated\":\(wasTruncated ? "true" : "false")")
        return ("{\"ok\":true,\"value\":{\(parts.joined(separator: ","))}}", fittedText)
    }

    // MARK: Validation

    private struct ValidatedRequest {
        let project: String?
        let query: String
        let tokenBudget: Int
        let timeRange: Range<Int64>?
        let sources: [String]?
    }

    private func validateRequest(_ request: SessionSearchRequest) -> ValidatedRequest? {
        if let project = request.project {
            guard !project.isEmpty,
                  project.count <= 256,
                  project.trimmingCharacters(in: .whitespacesAndNewlines) == project else {
                return nil
            }
        }
        let trimmedQuery = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, request.query.count <= Self.maxQueryChars else {
            return nil
        }
        guard request.tokenBudget >= Self.minTokenBudget, request.tokenBudget <= Self.maxTokenBudget else {
            return nil
        }
        var timeRange: Range<Int64>? = nil
        if let from = request.fromMs, from < 0 { return nil }
        if let to = request.toMs, to < 1 { return nil }
        if let from = request.fromMs, let to = request.toMs {
            guard from < to else { return nil }
            timeRange = from..<to
        } else if let from = request.fromMs {
            timeRange = from..<Int64.max
        } else if let to = request.toMs {
            timeRange = 0..<to
        }

        let validFilterSources: Set<String> = ["claude-code", "codex", "pi", "grok-build", "t3-code"]
        if let sources = request.sources {
            guard !sources.isEmpty, sources.count <= validFilterSources.count else { return nil }
            var seen = Set<String>()
            for s in sources {
                guard validFilterSources.contains(s), seen.insert(s).inserted else { return nil }
            }
        }
        return ValidatedRequest(
            project: request.project,
            query: request.query,
            tokenBudget: request.tokenBudget,
            timeRange: timeRange,
            sources: request.sources
        )
    }

    // MARK: Freshness & Attribution

    private func buildFreshnessSources(
        allowedSources: Set<SourceID>,
        snapshotReadiness: [SourceID: AuthorizedSourceReadiness],
        readerContext: SessionReaderContext
    ) -> [FreshnessEntry] {
        allowedSources.sorted { $0.rawValue < $1.rawValue }.map { src in
            let status: SessionFreshnessStatus
            if !readerContext.readerAvailable {
                status = .readerUnavailable
            } else if !readerContext.checksAllowed {
                status = .checksNotAllowed
            } else {
                switch snapshotReadiness[src] ?? .notYetIndexed {
                case .indexed: status = .indexed
                case .notYetIndexed: status = .notYetIndexed
                case .indexingDelayed: status = .indexingDelayed
                case .unreadableInputs: status = .unreadableInputs
                }
            }
            return FreshnessEntry(source: src.rawValue, status: status)
        }
    }

    private static func speakerAttribution(
        for hit: AuthorizedSessionHit,
        locality: RecipientLocality,
        ownerEmails: [String]
    ) -> (speaker: SessionSpeaker, startedFrom: String?) {
        speakerAttribution(
            kind: hit.kind,
            promptOrigin: hit.promptOrigin,
            startedFrom: hit.startedFrom,
            locality: locality,
            ownerEmails: ownerEmails
        )
    }

    private static func speakerAttribution(
        kind: ActivityKind,
        promptOrigin: PromptOrigin?,
        startedFrom: String?,
        locality: RecipientLocality,
        ownerEmails: [String]
    ) -> (speaker: SessionSpeaker, startedFrom: String?) {
        if kind == .agentTurn {
            return (.agent, nil)
        }
        switch promptOrigin {
        case .typed:
            return (.owner, nil)
        case .app:
            let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
            let masked = startedFrom.map {
                SessionTextMask.maskForRecipient($0, locality: locality, ownerEmails: ownerEmails)
                    .trimmingCharacters(in: trimSet)
            }
            // Match JS `value.length <= 128 && value.trim() === value` (UTF-16 code units + BOM).
            let bounded = (masked != nil && !masked!.isEmpty && masked!.utf16.count <= 128) ? masked : nil
            return (.promptViaApp, bounded)
        case .unknown, .parentAgent, nil:
            return (.promptUnverifiedOrigin, nil)
        }
    }

    // MARK: Masking, Windowing & Full-Envelope Token Budget

    /// Provable conservative upper bound on `cl100k_base` token count:
    /// fixed JSON schema key/enum tokens (exact `cl100k_base` verified constants + BPE margins) + 1 token per UTF-8 byte of dynamic text.
    /// Since every byte 0x00..0xFF is in the cl100k_base base vocabulary, exact `cl100k_base(json) <= upperBound` ALWAYS holds.
    private static func baseEnvelopeTokenUpperBound(
        hasNewest: Bool,
        freshnessSources: [FreshnessEntry]
    ) -> Int {
        // Exact cl100k_base of empty wrapper with 0 sources is 36 (+1 margin); authorized_newest_ms adds <= 12 (+1 margin).
        let wrapper = 37
        let newest = hasNewest ? 13 : 0
        let sources = freshnessSources.reduce(0) { $0 + $1.status.tokenUpperBound }
        return wrapper + newest + sources
    }

    private func buildBudgetedEnvelope(
        grant: SessionSearchGrant,
        query: String,
        snapshot: AuthorizedSessionSnapshot,
        freshnessSources: [FreshnessEntry],
        tokenBudget: Int
    ) -> String? {
        let baseCost = Self.baseEnvelopeTokenUpperBound(
            hasNewest: snapshot.authorizedNewestMs != nil,
            freshnessSources: freshnessSources
        )
        guard baseCost <= tokenBudget else { return nil }

        // Mask every candidate FIRST, then drop any hit that only matched masked credentials or
        // cloud-masked third-party contacts so search cannot act as a confirmation oracle.
        var postMaskHits: [(hit: AuthorizedSessionHit, normalizedMasked: String)] = []
        var hasMore = false
        for hit in snapshot.hits {
            let maskedFull = SessionTextMask.maskForRecipient(
                hit.text,
                locality: grant.locality,
                ownerEmails: grant.ownerEmails
            )
            guard ActivityStore.matchesAuthorizedQuery(query, in: maskedFull) else {
                continue
            }
            let normalized = Self.collapseWhitespace(maskedFull)
            guard !normalized.isEmpty else { continue }
            if postMaskHits.count < Self.defaultMaxHits {
                postMaskHits.append((hit, normalized))
            } else {
                hasMore = true
                break
            }
        }
        if !postMaskHits.isEmpty && snapshot.hasMore {
            hasMore = true
        }

        let queryWords = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var usedBudget = baseCost
        var renderedHits: [String] = []
        var anyTruncated = false

        for (hit, normalized) in postMaskHits {
            guard let ref = try? cipher.mintReference(grant: grant, hit: hit) else {
                continue
            }
            let (windowed, wasWindowCut) = Self.centeredWindow(normalized, queryWords: queryWords, maxCharacters: Self.maxSnippetCharacters)
            let (speaker, startedFrom) = Self.speakerAttribution(
                for: hit,
                locality: grant.locality,
                ownerEmails: grant.ownerEmails
            )
            let label = hit.isT3Attributed ? "t3-code" : nil
            let project = grant.projectLabel(for: hit.metadata)
            let occurredAtMs: Int64? = hit.startMs >= 0 ? hit.startMs : nil

            let commaCost = renderedHits.isEmpty ? 0 : 1
            let remaining = tokenBudget - usedBudget - commaCost
            if remaining <= 0 {
                anyTruncated = true
                hasMore = true
                break
            }

            let probeHit = RenderedHit(
                ref: ref,
                source: hit.source.rawValue,
                label: label,
                project: project?.key,
                projectName: project?.name,
                speaker: speaker,
                startedFrom: startedFrom,
                occurredAtMs: occurredAtMs,
                escapedSnippet: "",
                snippetTruncated: false
            )
            let maxSnippetBytes = remaining - probeHit.tokenUpperBound(withEscapedSnippet: "")
            if maxSnippetBytes < Self.minSnippetBytes {
                anyTruncated = true
                hasMore = true
                break
            }

            let (fittedSnippet, wasBudgetCut) = Self.fitEscapedUTF8(windowed, maxEscapedBytes: maxSnippetBytes)
            guard !fittedSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                anyTruncated = true
                hasMore = true
                break
            }

            let snippetTruncated = wasWindowCut || wasBudgetCut
            if snippetTruncated { anyTruncated = true }
            let escapedSnippet = Self.jsonEscape(fittedSnippet)
            let rendered = RenderedHit(
                ref: ref,
                source: hit.source.rawValue,
                label: label,
                project: project?.key,
                projectName: project?.name,
                speaker: speaker,
                startedFrom: startedFrom,
                occurredAtMs: occurredAtMs,
                escapedSnippet: escapedSnippet,
                snippetTruncated: snippetTruncated
            )
            renderedHits.append(rendered.encodeJSON())
            usedBudget += commaCost + rendered.tokenUpperBound()
        }

        if hasMore { anyTruncated = true }

        var freshnessParts: [String] = []
        if let newest = snapshot.authorizedNewestMs, newest >= 0 {
            freshnessParts.append("\"authorized_newest_ms\":\(newest)")
        }
        let sourcesJSON = freshnessSources
            .map { "{\"source\":\"\(Self.jsonEscape($0.source))\",\"status\":\"\($0.status.rawValue)\"}" }
            .joined(separator: ",")
        freshnessParts.append("\"sources\":[\(sourcesJSON)]")

        return "{\"ok\":true,\"value\":{\"untrusted\":true,\"masked\":true,\"hits\":[\(renderedHits.joined(separator: ","))],\"truncated\":\(anyTruncated ? "true" : "false"),\"has_more\":\(hasMore ? "true" : "false"),\"freshness\":{\(freshnessParts.joined(separator: ","))}}}"
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Removes any trailing incomplete `[masked:...` marker (or partial prefix `[`..`[maske`) produced by truncation so placeholders stay intact.
    private static func trimIncompleteMaskPlaceholder(_ text: String) -> String {
        guard let openIdx = text.lastIndex(of: "[") else { return text }
        let suffix = text[openIdx...]
        if !suffix.contains("]") {
            if suffix.hasPrefix("[masked") || "[masked".hasPrefix(suffix) {
                return String(text[..<openIdx])
            }
        }
        return text
    }

    private static func centeredWindow(_ text: String, queryWords: [String], maxCharacters: Int) -> (String, Bool) {
        let chars = Array(text)
        guard chars.count > maxCharacters else { return (text, false) }
        var anchor = 0
        for word in queryWords where !word.isEmpty {
            if let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                anchor = text.distance(from: text.startIndex, to: range.lowerBound)
                break
            }
        }
        let start = max(0, min(anchor - maxCharacters / 4, chars.count - maxCharacters))
        let end = min(chars.count, start + maxCharacters)
        var slice = trimIncompleteMaskPlaceholder(String(chars[start..<end]))
        // If we started in the middle of a `[masked:...]` marker, skip past its closing `]`.
        if start > 0, let close = slice.firstIndex(of: "]"),
           let open = slice.firstIndex(of: "[") {
            if close < open {
                slice = String(slice[slice.index(after: close)...])
            }
        } else if start > 0, let close = slice.firstIndex(of: "]"),
                  slice[..<close].contains("masked") || slice[..<close].contains(":") {
            slice = String(slice[slice.index(after: close)...])
        }
        slice = slice.trimmingCharacters(in: .whitespacesAndNewlines)
        if start > 0 { slice = "…" + slice }
        if end < chars.count { slice += "…" }
        return (slice, true)
    }

    private static func fitEscapedUTF8(_ text: String, maxEscapedBytes: Int) -> (String, Bool) {
        if jsonEscape(text).utf8.count <= maxEscapedBytes {
            return (text, false)
        }
        let chars = Array(text)
        let ellipsisBytes = "…".utf8.count // 3 bytes
        guard maxEscapedBytes > ellipsisBytes else { return ("", true) }
        var low = 0
        var high = chars.count
        var best = 0
        while low <= high {
            let mid = (low + high) >> 1
            let candidate = String(chars[0..<mid])
            if jsonEscape(candidate).utf8.count + ellipsisBytes <= maxEscapedBytes {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard best > 0 else { return ("", true) }
        var cut = trimIncompleteMaskPlaceholder(String(chars[0..<best]))
        // Prefer trimming back to the last space if it retains >= 60% of the cut.
        if let lastSpace = cut.lastIndex(of: " "),
           cut.distance(from: cut.startIndex, to: lastSpace) >= max(1, cut.count * 6 / 10) {
            cut = String(cut[..<lastSpace])
        }
        let trimmed = cut.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", true) }
        return (trimmed + "…", true)
    }

    static func jsonEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
