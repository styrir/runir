import CryptoKit
import Foundation

/// Which sessions one authorized search covers.
public enum AuthorizedProjectScope: Sendable, Equatable {
    /// Sessions confidently attributed (confidence 1.0, trusted rule) to this one Mac project: a project-bound grant.
    case macProject(String)
    /// Every project and sessions with none: a global grant without a project filter.
    case everyProject
    /// A global grant's filter: sessions confidently attributed to any Mac project whose main checkout root
    /// derives this project key (`projectKey(forRootFolder:)`), or to one of the aliased Mac projects.
    case projectKey(String, aliasMacProjectIDs: Set<String>)
}

/// Request for a single-snapshot, pre-ranking authorized session search over `ActivityStore`.
public struct AuthorizedSessionQuery: Sendable, Equatable {
    public let projectScope: AuthorizedProjectScope
    public let allowedSources: Set<SourceID>
    /// Optional caller-supplied base source filter; always intersected with `allowedSources`.
    public let requestedBaseSources: Set<SourceID>?
    /// When true, records carrying T3 Code attribution (within `allowedSources`) also match.
    /// When `requestedBaseSources` is empty/nil and `requireT3Label` is true, only T3-attributed rows match.
    public let requireT3Label: Bool
    public let query: String
    public let timeMs: Range<Int64>?
    public let scanLimit: Int

    /// `macProjectID` nil searches every project (`.everyProject`); otherwise `.macProject`.
    public init(
        macProjectID: String?,
        allowedSources: Set<SourceID>,
        requestedBaseSources: Set<SourceID>? = nil,
        requireT3Label: Bool = false,
        query: String,
        timeMs: Range<Int64>? = nil,
        scanLimit: Int = 64
    ) {
        self.init(
            projectScope: macProjectID.map(AuthorizedProjectScope.macProject) ?? .everyProject,
            allowedSources: allowedSources, requestedBaseSources: requestedBaseSources, requireT3Label: requireT3Label,
            query: query, timeMs: timeMs, scanLimit: scanLimit
        )
    }

    public init(
        projectScope: AuthorizedProjectScope,
        allowedSources: Set<SourceID>,
        requestedBaseSources: Set<SourceID>? = nil,
        requireT3Label: Bool = false,
        query: String,
        timeMs: Range<Int64>? = nil,
        scanLimit: Int = 64
    ) {
        self.projectScope = projectScope
        self.allowedSources = allowedSources
        self.requestedBaseSources = requestedBaseSources
        self.requireT3Label = requireT3Label
        self.query = query
        self.timeMs = timeMs
        self.scanLimit = scanLimit
    }
}

/// Authorized session turn returned by `ActivityStore.authorizedSessionSearch(_:)`.
public struct AuthorizedSessionHit: Sendable, Equatable {
    public let metadata: AuthorizedSessionMetadata
    public let text: String
    public let matchTier: Int

    public init(metadata: AuthorizedSessionMetadata, text: String, matchTier: Int) {
        self.metadata = metadata
        self.text = text
        self.matchTier = matchTier
    }

    public init(
        recordID: String,
        source: SourceID,
        sourceReference: String,
        kind: ActivityKind,
        startMs: Int64,
        endMs: Int64,
        startedFrom: String?,
        sourceRevision: String?,
        projectID: String?,
        projectConfidence: Double?,
        projectRule: ProjectResolver.Rule?,
        promptOrigin: PromptOrigin?,
        isT3Attributed: Bool,
        projectRootFolder: String? = nil,
        text: String,
        matchTier: Int
    ) {
        self.metadata = AuthorizedSessionMetadata(
            recordID: recordID,
            source: source,
            sourceReference: sourceReference,
            kind: kind,
            startMs: startMs,
            endMs: endMs,
            startedFrom: startedFrom,
            sourceRevision: sourceRevision,
            projectID: projectID,
            projectConfidence: projectConfidence,
            projectRule: projectRule,
            promptOrigin: promptOrigin,
            isT3Attributed: isT3Attributed,
            projectRootFolder: projectRootFolder
        )
        self.text = text
        self.matchTier = matchTier
    }

    public var recordID: String { metadata.recordID }
    public var source: SourceID { metadata.source }
    public var sourceReference: String { metadata.sourceReference }
    public var kind: ActivityKind { metadata.kind }
    public var startMs: Int64 { metadata.startMs }
    public var endMs: Int64 { metadata.endMs }
    public var startedFrom: String? { metadata.startedFrom }
    public var sourceRevision: String? { metadata.sourceRevision }
    public var projectID: String? { metadata.projectID }
    public var projectConfidence: Double? { metadata.projectConfidence }
    public var projectRule: ProjectResolver.Rule? { metadata.projectRule }
    public var promptOrigin: PromptOrigin? { metadata.promptOrigin }
    public var isT3Attributed: Bool { metadata.isT3Attributed }
}

/// Coarsened per-source readiness without raw file counts, timestamps, or global Forget flags.
public enum AuthorizedSourceReadiness: String, Codable, Sendable, Equatable {
    case indexed
    case notYetIndexed = "not_yet_indexed"
    case indexingDelayed = "indexing_delayed"
    case unreadableInputs = "unreadable_inputs"
}

/// Single-snapshot result combining authorized hits and coarsened per-source readiness.
public struct AuthorizedSessionSnapshot: Sendable, Equatable {
    public let hits: [AuthorizedSessionHit]
    public let hasMore: Bool
    public let authorizedNewestMs: Int64?
    public let sourceReadiness: [SourceID: AuthorizedSourceReadiness]

    public init(
        hits: [AuthorizedSessionHit],
        hasMore: Bool,
        authorizedNewestMs: Int64?,
        sourceReadiness: [SourceID: AuthorizedSourceReadiness]
    ) {
        self.hits = hits
        self.hasMore = hasMore
        self.authorizedNewestMs = authorizedNewestMs
        self.sourceReadiness = sourceReadiness
    }
}

/// Request for a two-stage, pre-load authorized single-passage read over `ActivityStore`.
public struct AuthorizedSessionReadQuery: Sendable, Equatable {
    public let recordID: String
    /// `nil` admits a record in any project or none (a global grant); otherwise the trusted-attribution predicate.
    public let macProjectID: String?
    public let allowedSources: Set<SourceID>

    public init(recordID: String, macProjectID: String?, allowedSources: Set<SourceID>) {
        self.recordID = recordID
        self.macProjectID = macProjectID
        self.allowedSources = allowedSources
    }
}

/// Authorized non-text record metadata inspected BEFORE loading `records.text`.
public struct AuthorizedSessionMetadata: Sendable, Equatable {
    public let recordID: String
    public let source: SourceID
    public let sourceReference: String
    public let kind: ActivityKind
    public let startMs: Int64
    public let endMs: Int64
    public let startedFrom: String?
    public let sourceRevision: String?
    /// Nil when the record has no project; the confidence and rule are nil when unrecorded.
    public let projectID: String?
    public let projectConfidence: Double?
    public let projectRule: ProjectResolver.Rule?
    public let promptOrigin: PromptOrigin?
    public let isT3Attributed: Bool
    /// The attributed Mac project's main checkout root, when the store knows it. A label only: never part of a
    /// reference's revision digest and never authority.
    public let projectRootFolder: String?

    public init(
        recordID: String,
        source: SourceID,
        sourceReference: String,
        kind: ActivityKind,
        startMs: Int64,
        endMs: Int64,
        startedFrom: String?,
        sourceRevision: String?,
        projectID: String?,
        projectConfidence: Double?,
        projectRule: ProjectResolver.Rule?,
        promptOrigin: PromptOrigin?,
        isT3Attributed: Bool,
        projectRootFolder: String? = nil
    ) {
        self.recordID = recordID
        self.source = source
        self.sourceReference = sourceReference
        self.kind = kind
        self.startMs = startMs
        self.endMs = endMs
        self.startedFrom = startedFrom
        self.sourceRevision = sourceRevision
        self.projectID = projectID
        self.projectConfidence = projectConfidence
        self.projectRule = projectRule
        self.promptOrigin = promptOrigin
        self.isT3Attributed = isT3Attributed
        self.projectRootFolder = projectRootFolder
    }
}

extension AuthorizedSessionMetadata {
    /// The Mac project this record is confidently attributed to (confidence 1.0 and a trusted rule), else nil.
    public var trustedProjectID: String? {
        guard projectConfidence == 1.0, let projectRule, ActivityStore.trustedProjectRules.contains(projectRule) else {
            return nil
        }
        return projectID
    }
}

/// Single authorized session passage loaded strictly after Stage-1 metadata & grant verification.
public struct AuthorizedSessionPassage: Sendable, Equatable {
    public let metadata: AuthorizedSessionMetadata
    public let text: String

    public init(metadata: AuthorizedSessionMetadata, text: String) {
        self.metadata = metadata
        self.text = text
    }

    public var recordID: String { metadata.recordID }
    public var source: SourceID { metadata.source }
    public var sourceReference: String { metadata.sourceReference }
    public var kind: ActivityKind { metadata.kind }
    public var startMs: Int64 { metadata.startMs }
    public var endMs: Int64 { metadata.endMs }
    public var startedFrom: String? { metadata.startedFrom }
    public var sourceRevision: String? { metadata.sourceRevision }
    public var projectID: String? { metadata.projectID }
    public var projectConfidence: Double? { metadata.projectConfidence }
    public var projectRule: ProjectResolver.Rule? { metadata.projectRule }
    public var promptOrigin: PromptOrigin? { metadata.promptOrigin }
    public var isT3Attributed: Bool { metadata.isT3Attributed }
}

extension ActivityStore {
    /// Supported base harness session sources (never desktop `capture` or `t3-code` pseudo-source).
    public static let supportedSessionSources: Set<SourceID> = [
        "claude-code", "codex", "pi", "grok-build"
    ]

    /// Trusted project attribution rules admitted for agent session search (excludes NULL and all <1.0 heuristics).
    public static let trustedProjectRules: Set<ProjectResolver.Rule> = [.git, .listedWorktree, .owner]
    private static let trustedProjectRulesSQL = "('git', 'listedWorktree', 'owner')"

    /// A Mac project id as the store compares it (Unicode NFC).
    public static func canonicalProjectID(_ id: String) -> String { canonicalName(id) }

    /// The main checkout folder's name, as the Rúnir service takes `basename(gitRepoRoot)`: trimmed, backslashes as
    /// slashes, trailing slashes dropped, last non-empty segment. Nil when nothing is left.
    public static func projectFolderName(forRootFolder root: String) -> String? {
        let normalized = root.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        let name = normalized.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? normalized
        return name.isEmpty ? nil : name
    }

    /// The project key the Rúnir service gives this main checkout root, exactly as `deriveProjectKey` does for the
    /// `gitRepoRoot` hooks send: `git:` + the first 24 hex characters of SHA-256 over UTF-8 `"root:" + folder name`.
    /// src/__tests__/canonical-context.test.ts asserts the same vector against the service.
    public static func projectKey(forRootFolder root: String) -> String? {
        guard let name = projectFolderName(forRootFolder: root) else { return nil }
        let digest = SHA256.hash(data: Data("root:\(name)".utf8)).map { String(format: "%02x", $0) }.joined()
        return "git:" + digest.prefix(24)
    }
    private static let maxAuthorizedScanLimit = 256

    /// Trusted project attribution predicate: one Mac project, confidence 1.0, trusted rule (never NULL or <1.0 heuristics).
    private static let projectScopeSQL = "r.project_id=? AND r.project_confidence=1.0 AND r.project_rule IN \(trustedProjectRulesSQL)"

    /// Metadata-only session predicate shared by every grant (never touches `r.text` or overflow pages).
    /// Excludes desktop capture, non-turn kinds, automated prompts, subagent/parent-agent prompts, and withheld rows.
    private static let sessionMetadataScopeSQL = """
        r.source IN (SELECT value FROM json_each(?))
        AND r.kind IN ('owner-turn', 'agent-turn')
        AND r.prompt_automated=0
        AND (r.prompt_origin IS NULL OR r.prompt_origin <> 'parent-agent')
        AND r.withholding IS NULL
        """

    /// Metadata-only hard authorization predicate and its leading values. One Mac project adds the trusted
    /// attribution predicate (exactly as a project-bound grant); several use the same predicate over the set (an empty
    /// set matches nothing); `nil` (global grant without a project filter) admits any project or none.
    private static func authorizedMetadataScope(projectIDs: [String]?, sourcesJSON: SQLiteValue) -> (sql: String, values: [SQLiteValue]) {
        guard let projectIDs else { return (sessionMetadataScopeSQL, [sourcesJSON]) }
        if projectIDs.count == 1 {
            return ("\(projectScopeSQL)\nAND \(sessionMetadataScopeSQL)", [.text(projectIDs[0]), sourcesJSON])
        }
        let anyOfSQL = projectScopeSQL.replacingOccurrences(of: "r.project_id=?", with: "r.project_id IN (SELECT value FROM json_each(?))")
        return ("\(anyOfSQL)\nAND \(sessionMetadataScopeSQL)", [json(projectIDs), sourcesJSON])
    }

    /// Full hard authorization predicate adding the non-empty body check for search and Stage-2 text load.
    private static func authorizedScope(projectIDs: [String]?, sourcesJSON: SQLiteValue) -> (sql: String, values: [SQLiteValue]) {
        let meta = authorizedMetadataScope(projectIDs: projectIDs, sourcesJSON: sourcesJSON)
        return ("\(meta.sql)\nAND octet_length(r.text) > 0", meta.values)
    }

    /// Read-only inspection of the owner's existing `background-checks-allowed` state beside `directory`.
    /// Never modifies permissions or creates files. Must be called off the main thread.
    public static func areBackgroundChecksAllowed(in directory: URL) -> Bool {
        BackgroundChecks.areAllowed(in: directory)
    }

    /// Re-verifies whether `query` matches `text` using the exact same term/tier matcher as authorized search.
    /// Used after recipient masking so hits that only matched masked credentials/contacts are dropped before delivery.
    public static func matchesAuthorizedQuery(_ query: String, in text: String) -> Bool {
        let terms = Self.searchTerms(query).terms
        guard !terms.isEmpty else { return false }
        return Self.sessionMatchTier(terms: terms, in: text, allowBeginnings: true) != nil
    }

    /// Single-snapshot, pre-ranking authorized session search over `records` + `records_fts`.
    /// Never uses shared FTS5 `bm25()`/`f.rank`, never matches `window_title`/`address`,
    /// never orders by `r.row`, and never exposes `hasForgotten`, foreign date ranges, or raw file counts.
    public func authorizedSessionSearch(_ request: AuthorizedSessionQuery) throws -> AuthorizedSessionSnapshot {
        let effectiveSources = request.allowedSources.intersection(Self.supportedSessionSources)
        guard !effectiveSources.isEmpty else {
            return AuthorizedSessionSnapshot(hits: [], hasMore: false, authorizedNewestMs: nil, sourceReadiness: [:])
        }
        let sortedSources = effectiveSources.sorted { $0.rawValue < $1.rawValue }
        let sourcesJSON = Self.json(sortedSources.map(\.rawValue))
        let cap = min(max(request.scanLimit, 1), Self.maxAuthorizedScanLimit)
        let terms = Self.searchTerms(request.query).terms

        // Build optional caller source-narrowing predicate once so both `authorizedNewestMs`
        // and candidate search share the exact narrowed authorized scope.
        var sourceFilterSQL: String? = nil
        var sourceFilterValues: [SQLiteValue] = []
        let readinessSources: [SourceID]
        if let requestedBase = request.requestedBaseSources {
            let narrowed = requestedBase.intersection(effectiveSources).sorted { $0.rawValue < $1.rawValue }
            if request.requireT3Label {
                readinessSources = sortedSources
                if narrowed.isEmpty {
                    sourceFilterSQL = SourceID.isT3Code()
                } else {
                    sourceFilterSQL = "(r.source IN (SELECT value FROM json_each(?)) OR \(SourceID.isT3Code()))"
                    sourceFilterValues.append(Self.json(narrowed.map(\.rawValue)))
                }
            } else if narrowed.isEmpty {
                return AuthorizedSessionSnapshot(hits: [], hasMore: false, authorizedNewestMs: nil, sourceReadiness: [:])
            } else {
                readinessSources = narrowed
                sourceFilterSQL = "r.source IN (SELECT value FROM json_each(?))"
                sourceFilterValues.append(Self.json(narrowed.map(\.rawValue)))
            }
        } else if request.requireT3Label {
            readinessSources = sortedSources
            sourceFilterSQL = SourceID.isT3Code()
        } else {
            readinessSources = sortedSources
        }

        return try searchingActivity { db in
            try db.execute("BEGIN")
            defer { try? db.execute("ROLLBACK") }

            // Resolve the project scope inside the snapshot: a project key matches every Mac project whose main
            // checkout root derives it, plus aliased Mac projects.
            let projectIDs: [String]?
            switch request.projectScope {
            case .everyProject:
                projectIDs = nil
            case .macProject(let id):
                projectIDs = [canonicalName(id)]
            case .projectKey(let key, let aliases):
                let derived = try db.query("SELECT id, root_folder FROM projects") { row -> String? in
                    guard let id = row.text(0), let root = row.text(1), Self.projectKey(forRootFolder: root) == key else { return nil }
                    return id
                }.compactMap { $0 }
                projectIDs = Set(derived + aliases.map(canonicalName)).sorted()
            }
            let scope = Self.authorizedScope(projectIDs: projectIDs, sourcesJSON: sourcesJSON)
            let narrowedScopeSQL = sourceFilterSQL.map { "\(scope.sql) AND \($0)" } ?? scope.sql
            let narrowedScopeValues = scope.values + sourceFilterValues

            // Authorized freshness timestamp within this recipient's exact (optionally source-narrowed) scope only.
            let authorizedNewestMs = try db.query(
                "SELECT max(r.start_ms) FROM records r WHERE \(narrowedScopeSQL)",
                narrowedScopeValues
            ) { $0.integer(0) }.first ?? nil

            // Coarsened, time-invariant per-source readiness strictly for allowed session sources.
            // Deliberately ignores `request.timeMs` so callers cannot binary-search foreign unreadable/unread date ranges.
            let rawCoverage = try Self.coverage(in: db)
            var sourceReadiness: [SourceID: AuthorizedSourceReadiness] = [:]
            for source in readinessSources {
                if let cov = rawCoverage[source] {
                    if cov.unreadableFiles > 0 {
                        sourceReadiness[source] = .unreadableInputs
                    } else if cov.filesLeft > 0 {
                        sourceReadiness[source] = .indexingDelayed
                    } else {
                        sourceReadiness[source] = .indexed
                    }
                } else {
                    let sourceScope = Self.authorizedScope(projectIDs: projectIDs, sourcesJSON: Self.json([source.rawValue]))
                    let hasAuthorized = try db.integer(
                        "SELECT EXISTS(SELECT 1 FROM records r WHERE \(sourceScope.sql))",
                        sourceScope.values
                    ) == 1
                    sourceReadiness[source] = hasAuthorized ? .indexed : .notYetIndexed
                }
            }

            guard !terms.isEmpty else {
                return AuthorizedSessionSnapshot(
                    hits: [],
                    hasMore: false,
                    authorizedNewestMs: authorizedNewestMs,
                    sourceReadiness: sourceReadiness
                )
            }

            var fullPredicate = narrowedScopeSQL
            var baseValues = narrowedScopeValues
            if let timeMs = request.timeMs {
                let overlap = Self.overlapping(timeMs)
                fullPredicate += " AND \(overlap.condition)"
                baseValues += overlap.values
            }

            // Build deterministic tier-ordered SQL passes strictly on FTS5 `text` column (`text : ...`),
            // enforcing `runir_holds` on `r.text` inside SQL BEFORE `LIMIT` so unauthorized/non-matching rows
            // never starve later tiers and `r.text` is only evaluated after hard scope + FTS5 match.
            struct SearchPass {
                let matchExpr: String
                let literalHoldTerms: [String]
                let allowBeginnings: Bool
            }
            let requiredSymbolLiterals = terms.filter(\.needsItsSymbols).map(\.typed)
            let allSymbolLiterals = terms.filter(\.hasSymbols).map(\.typed)
            let exactTokens = terms.map(\.quoted).joined(separator: " ")

            var passes: [SearchPass] = []
            if terms.count > 1 {
                let phrase = terms.map(\.typed).joined(separator: " ")
                let phraseTokens = terms.map(\.quoted).joined(separator: " + ")
                passes.append(SearchPass(
                    matchExpr: "text : (\(phraseTokens))",
                    literalHoldTerms: [phrase] + requiredSymbolLiterals,
                    allowBeginnings: false
                ))
            }
            if !allSymbolLiterals.isEmpty {
                passes.append(SearchPass(
                    matchExpr: "text : (\(exactTokens))",
                    literalHoldTerms: allSymbolLiterals,
                    allowBeginnings: false
                ))
            }
            passes.append(SearchPass(
                matchExpr: "text : (\(exactTokens))",
                literalHoldTerms: requiredSymbolLiterals,
                allowBeginnings: false
            ))
            if terms.contains(where: \.canBeABeginning) {
                let beginningTokens = terms.map { $0.canBeABeginning ? $0.quoted + " *" : $0.quoted }.joined(separator: " ")
                passes.append(SearchPass(
                    matchExpr: "text : (\(beginningTokens))",
                    literalHoldTerms: requiredSymbolLiterals,
                    allowBeginnings: true
                ))
            }

            var collected: [AuthorizedSessionHit] = []
            var seenIDs = Set<String>()
            var hitHasMore = false

            func queryPass(_ pass: SearchPass, limit: Int) throws -> [AuthorizedSessionHit] {
                let excludeClause = seenIDs.isEmpty ? "" : " AND r.id NOT IN (SELECT value FROM json_each(?))"
                let scopeAndFts = "\(fullPredicate)\(excludeClause) AND r.row IN (SELECT rowid FROM records_fts WHERE records_fts MATCH ?)"
                let whereClause: String
                if pass.literalHoldTerms.isEmpty {
                    whereClause = scopeAndFts
                } else {
                    let holds = pass.literalHoldTerms.map { _ in " AND runir_holds(?, r.text, '', '')" }.joined()
                    whereClause = "CASE WHEN \(scopeAndFts) THEN 1\(holds) ELSE 0 END"
                }

                var values = baseValues
                if !seenIDs.isEmpty {
                    values.append(Self.json(seenIDs.sorted()))
                }
                values.append(.text(pass.matchExpr))
                for lit in pass.literalHoldTerms {
                    values.append(.text(lit))
                }
                values.append(.integer(Int64(limit)))

                return try db.query(
                    """
                    SELECT r.id, r.source, r.source_reference, r.kind, r.start_ms, r.end_ms,
                           r.started_from, r.source_revision, r.project_id, r.project_confidence,
                           r.project_rule, r.prompt_origin, r.text,
                           (SELECT p.root_folder FROM projects p WHERE p.id = r.project_id)
                    FROM records r
                    WHERE \(whereClause)
                    ORDER BY r.start_ms DESC, r.id DESC
                    LIMIT ?
                    """,
                    values
                ) { row -> AuthorizedSessionHit? in
                    let id = row.text(0) ?? ""
                    guard !seenIDs.contains(id) else { return nil }
                    let rule = row.text(10).flatMap(ProjectResolver.Rule.init(rawValue:))
                    // A project-scoped search admits only trusted rules; the SQL predicate already enforces it.
                    guard projectIDs == nil || rule != nil else { return nil }
                    let text = row.text(12) ?? ""
                    guard let tier = Self.sessionMatchTier(terms: terms, in: text, allowBeginnings: pass.allowBeginnings) else {
                        return nil
                    }
                    let source = SourceID(rawValue: row.text(1) ?? "")
                    let startedFrom = row.text(6)
                    return AuthorizedSessionHit(
                        recordID: id,
                        source: source,
                        sourceReference: row.text(2) ?? "",
                        kind: ActivityKind(rawValue: row.text(3) ?? ""),
                        startMs: row.integer(4) ?? 0,
                        endMs: row.integer(5) ?? 0,
                        startedFrom: startedFrom,
                        sourceRevision: row.text(7),
                        projectID: row.text(8),
                        projectConfidence: row.real(9),
                        projectRule: rule,
                        promptOrigin: row.text(11).flatMap(PromptOrigin.init(rawValue:)),
                        isT3Attributed: source.shown(startedFrom: startedFrom) == .t3Code,
                        projectRootFolder: row.text(13),
                        text: text,
                        matchTier: tier
                    )
                }.compactMap { $0 }
            }

            for pass in passes {
                let needed = cap - collected.count
                if needed > 0 {
                    let rows = try queryPass(pass, limit: needed + 1)
                    for hit in rows {
                        if collected.count < cap {
                            seenIDs.insert(hit.recordID)
                            collected.append(hit)
                        } else {
                            hitHasMore = true
                            break
                        }
                    }
                } else if !hitHasMore {
                    // Cap already reached: probe remaining passes with LIMIT 1 so `hasMore` stays exact.
                    if !(try queryPass(pass, limit: 1)).isEmpty {
                        hitHasMore = true
                        break
                    }
                }
            }

            // Purely corpus-independent deterministic ordering: tier ASC, newest startMs DESC, recordID DESC.
            collected.sort { lhs, rhs in
                if lhs.matchTier != rhs.matchTier { return lhs.matchTier < rhs.matchTier }
                if lhs.startMs != rhs.startMs { return lhs.startMs > rhs.startMs }
                return lhs.recordID > rhs.recordID
            }

            return AuthorizedSessionSnapshot(
                hits: collected,
                hasMore: hitHasMore,
                authorizedNewestMs: authorizedNewestMs,
                sourceReadiness: sourceReadiness
            )
        }
    }

    /// Two-stage, single-snapshot authorized read for one session passage.
    /// Stage 1 queries ONLY metadata under the canonical metadata scope (`authorizedMetadataScope`) + `NOT EXISTS(forgotten)` gate
    /// and invokes `verifyPreLoad(metadata)` BEFORE `records.text` is ever projected or evaluated.
    /// Stage 2 projects `records.text` inside the same snapshot transaction only when Stage 1 succeeds.
    public func authorizedSessionRead(
        _ request: AuthorizedSessionReadQuery,
        verifyPreLoad: (AuthorizedSessionMetadata) -> Bool = { _ in true }
    ) throws -> AuthorizedSessionPassage? {
        let effectiveSources = request.allowedSources.intersection(Self.supportedSessionSources)
        guard !request.recordID.isEmpty,
              request.macProjectID?.isEmpty != true,
              !effectiveSources.isEmpty else {
            return nil
        }
        let sortedSources = effectiveSources.sorted { $0.rawValue < $1.rawValue }
        let sourcesJSON = Self.json(sortedSources.map(\.rawValue))
        let canonicalProject = request.macProjectID.map(canonicalName)
        let metadataScope = Self.authorizedMetadataScope(projectIDs: canonicalProject.map { [$0] }, sourcesJSON: sourcesJSON)
        let textScope = Self.authorizedScope(projectIDs: canonicalProject.map { [$0] }, sourcesJSON: sourcesJSON)

        return try readingActivity { db in
            try db.execute("BEGIN")
            defer { try? db.execute("ROLLBACK") }

            // Stage 1: Metadata-only eligibility check (never projects or evaluates r.text).
            let metaRows: [AuthorizedSessionMetadata?] = try db.query(
                """
                SELECT r.id, r.source, r.source_reference, r.kind, r.start_ms, r.end_ms,
                       r.started_from, r.source_revision, r.project_id, r.project_confidence,
                       r.project_rule, r.prompt_origin
                FROM records r
                WHERE r.id=? AND \(metadataScope.sql)
                  AND NOT EXISTS (SELECT 1 FROM forgotten f WHERE f.id = r.id)
                LIMIT 1
                """,
                [.text(request.recordID)] + metadataScope.values
            ) { row in
                guard let id = row.text(0), id == request.recordID else { return nil }
                let rule = row.text(10).flatMap(ProjectResolver.Rule.init(rawValue:))
                let projID = row.text(8)
                let confidence = row.real(9)
                if let canonicalProject {
                    guard let rule, Self.trustedProjectRules.contains(rule),
                          projID == canonicalProject,
                          confidence == 1.0 else {
                        return nil
                    }
                }
                let source = SourceID(rawValue: row.text(1) ?? "")
                guard effectiveSources.contains(source) else { return nil }
                let startedFrom = row.text(6)
                return AuthorizedSessionMetadata(
                    recordID: id,
                    source: source,
                    sourceReference: row.text(2) ?? "",
                    kind: ActivityKind(rawValue: row.text(3) ?? ""),
                    startMs: row.integer(4) ?? 0,
                    endMs: row.integer(5) ?? 0,
                    startedFrom: startedFrom,
                    sourceRevision: row.text(7),
                    projectID: projID,
                    projectConfidence: confidence,
                    projectRule: rule,
                    promptOrigin: row.text(11).flatMap(PromptOrigin.init(rawValue:)),
                    isT3Attributed: source.shown(startedFrom: startedFrom) == .t3Code
                )
            }
            guard let metadata = metaRows.compactMap({ $0 }).first else {
                return nil
            }

            // Pre-load hook verifies metadata/source-revision and live grant BEFORE reading r.text.
            guard verifyPreLoad(metadata) else {
                return nil
            }

            // Stage 2: Load r.text strictly after Stage-1 and pre-load verification pass.
            let textRows: [String?] = try db.query(
                """
                SELECT r.text
                FROM records r
                WHERE r.id=? AND \(textScope.sql)
                  AND NOT EXISTS (SELECT 1 FROM forgotten f WHERE f.id = r.id)
                LIMIT 1
                """,
                [.text(request.recordID)] + textScope.values
            ) { $0.text(0) }
            guard let text = textRows.compactMap({ $0 }).first, !text.isEmpty else {
                return nil
            }

            return AuthorizedSessionPassage(metadata: metadata, text: text)
        }
    }

    /// Computes corpus-independent precision tier purely from `(terms, text)`:
    /// 0 = exact contiguous phrase (>1 term, word-boundary safe), 1 = all typed words,
    /// 2 = words without optional symbols, 3 = prefix beginnings.
    private static func sessionMatchTier(terms: [SearchTerm], in text: String, allowBeginnings: Bool) -> Int? {
        let ns = text as NSString
        if terms.count > 1 {
            let phrase = terms.map(\.typed).joined(separator: " ")
            if !SearchTerm(typed: phrase, quoted: "").ranges(in: ns, asBeginning: false).isEmpty {
                return 0
            }
        }
        if terms.allSatisfy({ !$0.ranges(in: ns, asBeginning: false).isEmpty }) {
            return 1
        }
        let symbolMatches = terms.filter(\.needsItsSymbols).allSatisfy { !$0.ranges(in: ns, asBeginning: false).isEmpty }
        guard symbolMatches else { return nil }
        if terms.allSatisfy({ Self.allTokensMatch($0, in: ns, allowBeginning: false) }) {
            return 2
        }
        if allowBeginnings && terms.allSatisfy({ Self.allTokensMatch($0, in: ns, allowBeginning: true) }) {
            return 3
        }
        return nil
    }

    /// Requires every alphanumeric sub-token of a symbol-bearing term (matching FTS5 semantics)
    /// rather than accepting any single token match.
    private static func allTokensMatch(_ term: SearchTerm, in text: NSString, allowBeginning: Bool) -> Bool {
        if !term.ranges(in: text, asBeginning: allowBeginning && term.canBeABeginning).isEmpty {
            return true
        }
        guard term.hasSymbols, !term.needsItsSymbols, !term.tokens.isEmpty else { return false }
        return term.tokens.enumerated().allSatisfy { index, token in
            let sub = SearchTerm(typed: token, quoted: "")
            return !sub.ranges(
                in: text,
                asBeginning: allowBeginning && term.canBeABeginning && index == term.tokens.count - 1
            ).isEmpty
        }
    }
}
