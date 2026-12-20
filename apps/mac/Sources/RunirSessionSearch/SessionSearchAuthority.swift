import CryptoKit
import Foundation
import RunirSources

public enum RecipientLocality: String, Codable, Sendable, Equatable {
    case sameDevice = "same_device"
    case cloud
}

public enum SessionOperation: Sendable, Equatable {
    case search
    case read
}

public struct SessionSearchGrant: Decodable, Sendable, Equatable {
    /// The value of a hit's `project` label under a global grant when no listed project claims the session.
    public static let unassignedProjectLabel = "unassigned"

    public let grantID: String
    public let tokenSha256: String
    public let userID: String
    public let client: String
    public let provider: String
    public let locality: RecipientLocality
    public let logicalProject: String
    public let macProjectID: String
    public let allowedSources: Set<SourceID>
    public let expiresAtMs: Int64
    public let ownerEmails: [String]
    public let allowSearch: Bool
    public let allowRead: Bool
    /// Nil for a grant bound to one project (`logicalProject` + `macProjectID`). For a global grant
    /// (`"scope": "global"` in config) it is the optional alias map from exact canonical project keys to Mac
    /// projects (empty when omitted); `logicalProject` and `macProjectID` are then empty. A global grant searches
    /// every session the owner's store holds and names each project by the key the service derives from its main
    /// checkout folder; an alias only replaces that name and adds a filter key. It grants nothing.
    public let projects: [String: String]?

    public var isGlobal: Bool { projects != nil }

    private enum CodingKeys: String, CodingKey {
        case grantID, tokenSha256, userID, client, provider, locality
        case logicalProject, macProjectID, allowedSources, expiresAtMs, ownerEmails
        case allowSearch, allowRead, scope, projects
    }

    public init(
        grantID: String,
        tokenSha256: String,
        userID: String,
        client: String,
        provider: String,
        locality: RecipientLocality,
        logicalProject: String,
        macProjectID: String,
        allowedSources: Set<SourceID>,
        expiresAtMs: Int64,
        ownerEmails: [String] = [],
        allowSearch: Bool = true,
        allowRead: Bool = false
    ) {
        self.grantID = grantID
        self.tokenSha256 = tokenSha256
        self.userID = userID
        self.client = client
        self.provider = provider
        self.locality = locality
        self.logicalProject = logicalProject
        self.macProjectID = macProjectID
        self.allowedSources = allowedSources
        self.expiresAtMs = expiresAtMs
        self.ownerEmails = ownerEmails
        self.allowSearch = allowSearch
        self.allowRead = allowRead
        self.projects = nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantID = try c.decode(String.self, forKey: .grantID)
        tokenSha256 = try c.decode(String.self, forKey: .tokenSha256)
        userID = try c.decode(String.self, forKey: .userID)
        client = try c.decode(String.self, forKey: .client)
        provider = try c.decode(String.self, forKey: .provider)
        locality = try c.decode(RecipientLocality.self, forKey: .locality)
        if let scope = try c.decodeIfPresent(String.self, forKey: .scope) {
            // `"scope": "global"` is the only scope value; it never sits beside a project binding.
            guard scope == "global", !c.contains(.logicalProject), !c.contains(.macProjectID) else {
                throw DecodingError.dataCorruptedError(forKey: .scope, in: c, debugDescription: "invalid grant scope")
            }
            logicalProject = ""
            macProjectID = ""
            projects = try c.decodeIfPresent([String: String].self, forKey: .projects) ?? [:]
        } else {
            guard !c.contains(.projects) else {
                throw DecodingError.dataCorruptedError(forKey: .projects, in: c, debugDescription: "projects requires a global scope")
            }
            logicalProject = try c.decode(String.self, forKey: .logicalProject)
            macProjectID = try c.decode(String.self, forKey: .macProjectID)
            projects = nil
        }
        let rawSources = try c.decode([String].self, forKey: .allowedSources)
        allowedSources = Set(rawSources.map(SourceID.init(rawValue:)))
        expiresAtMs = try c.decode(Int64.self, forKey: .expiresAtMs)
        ownerEmails = try c.decodeIfPresent([String].self, forKey: .ownerEmails) ?? []
        allowSearch = try c.decodeIfPresent(Bool.self, forKey: .allowSearch) ?? true
        // Fail closed when `allowRead` is omitted so search-only grants never silently gain read access.
        allowRead = try c.decodeIfPresent(Bool.self, forKey: .allowRead) ?? false
    }

    /// What a search for `project` covers under this grant, or nil when that project is outside it (a uniform
    /// denial, project-bound grants only). For a global grant a key matching no session is an empty result.
    public func searchScope(forProject project: String?) -> AuthorizedProjectScope? {
        guard let projects else {
            return project == logicalProject ? .macProject(macProjectID) : nil
        }
        guard let project else { return .everyProject }
        return .projectKey(project, aliasMacProjectIDs: projects[project].map { [$0] } ?? [])
    }

    /// A global grant's label for a session: its confidently attributed project's alias, else the key the service
    /// derives from that project's main checkout folder, with the folder's name; `"unassigned"` (no name) when there
    /// is no confident project or the store knows no root folder for it. Nil for a project-bound grant.
    public func projectLabel(for metadata: AuthorizedSessionMetadata) -> (key: String, name: String?)? {
        guard let projects else { return nil }
        guard let trusted = metadata.trustedProjectID else { return (Self.unassignedProjectLabel, nil) }
        let name = metadata.projectRootFolder.flatMap(ActivityStore.projectFolderName(forRootFolder:))
        if let alias = projects.first(where: { ActivityStore.canonicalProjectID($0.value) == trusted })?.key {
            return (alias, name)
        }
        guard let key = metadata.projectRootFolder.flatMap(ActivityStore.projectKey(forRootFolder:)) else {
            return (Self.unassignedProjectLabel, nil)
        }
        return (key, name)
    }

    public func allows(_ operation: SessionOperation) -> Bool {
        switch operation {
        case .search: return allowSearch
        case .read: return allowRead
        }
    }

    /// Verifies that masking and recipient-scope attributes have not changed between auth and delivery.
    public func matchesDeliveryScope(of earlier: SessionSearchGrant, requiredSource: SourceID? = nil) -> Bool {
        guard locality == earlier.locality,
              ownerEmails == earlier.ownerEmails else {
            return false
        }
        if let requiredSource {
            return allowedSources.contains(requiredSource)
        }
        return allowedSources == earlier.allowedSources
    }
}

public enum SessionPolicyError: Error, Equatable {
    case invalidPolicy(String)
}

public final class SessionGrantPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private let startupGrantsByID: [String: SessionSearchGrant]
    private let startupForbiddenHashes: Set<String>
    /// Persistent monotonic narrowing high-water mark per grantID — NEVER cleared by `failClosed()`.
    private var monotonicBoundsByID: [String: SessionSearchGrant]
    private var currentGrants: [SessionSearchGrant]
    private var currentGrantsByID: [String: SessionSearchGrant]
    private var revokedGrantIDs: Set<String>
    private var configHealthy = true

    private static let hex64Chars = CharacterSet(charactersIn: "0123456789abcdef")

    private static func isValidHex64(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { hex64Chars.contains($0) }
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 256 && value.trimmingCharacters(in: .whitespacesAndNewlines) == value
    }

    /// Exact canonical project key: `project:<name>` or `git:<key>`, no whitespace, quotes, backticks, or controls.
    static func isCanonicalProjectKey(_ value: String) -> Bool {
        guard isValidIdentifier(value), let colon = value.firstIndex(of: ":") else { return false }
        let prefix = value[..<colon], rest = value[value.index(after: colon)...]
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "\"'`"))
        return (prefix == "project" || prefix == "git") && !rest.isEmpty
            && rest.unicodeScalars.allSatisfy { !forbidden.contains($0) }
    }

    private static func isValidBinding(_ grant: SessionSearchGrant) -> Bool {
        guard let projects = grant.projects else {
            return isCanonicalProjectKey(grant.logicalProject) && isValidIdentifier(grant.macProjectID)
        }
        return grant.logicalProject.isEmpty && grant.macProjectID.isEmpty
            && projects.keys.allSatisfy(isCanonicalProjectKey)
            && projects.values.allSatisfy(isValidIdentifier)
            && Set(projects.values.map(ActivityStore.canonicalProjectID)).count == projects.count
    }

    private static func isValidBearerToken(_ token: String) -> Bool {
        guard token.hasPrefix("rses_") else { return false }
        return isValidHex64(String(token.dropFirst(5)))
    }

    public init(
        grants: [SessionSearchGrant],
        forbiddenTokenHashes: Set<String> = [],
        revokedGrantIDs: Set<String> = []
    ) throws {
        guard !grants.isEmpty else {
            throw SessionPolicyError.invalidPolicy("grant list must not be empty")
        }
        var seenIDs = Set<String>()
        var seenHashes = Set<String>()
        var byID: [String: SessionSearchGrant] = [:]

        for grant in grants {
            guard Self.isValidIdentifier(grant.grantID),
                  Self.isValidIdentifier(grant.userID),
                  Self.isValidIdentifier(grant.client),
                  Self.isValidIdentifier(grant.provider) else {
                throw SessionPolicyError.invalidPolicy("invalid grant identifier")
            }
            guard Self.isValidBinding(grant) else {
                throw SessionPolicyError.invalidPolicy(
                    "invalid project binding: logicalProject must be an exact canonical key (project:<name> or git:<key>) "
                        + "beside a macProjectID, or a global grant's projects keys must be canonical and name distinct Mac projects"
                )
            }
            guard Self.isValidHex64(grant.tokenSha256) else {
                throw SessionPolicyError.invalidPolicy("invalid tokenSha256")
            }
            guard grant.expiresAtMs > 0 else {
                throw SessionPolicyError.invalidPolicy("expiresAtMs must be positive")
            }
            guard grant.allowSearch || grant.allowRead else {
                throw SessionPolicyError.invalidPolicy("grant must allow at least one session operation")
            }
            guard !grant.allowedSources.isEmpty,
                  grant.allowedSources.isSubset(of: ActivityStore.supportedSessionSources) else {
                throw SessionPolicyError.invalidPolicy("allowedSources must be a non-empty subset of supported session sources")
            }
            guard seenIDs.insert(grant.grantID).inserted else {
                throw SessionPolicyError.invalidPolicy("duplicate grantID")
            }
            guard seenHashes.insert(grant.tokenSha256).inserted else {
                throw SessionPolicyError.invalidPolicy("duplicate tokenSha256")
            }
            guard !forbiddenTokenHashes.contains(grant.tokenSha256) else {
                throw SessionPolicyError.invalidPolicy("tokenSha256 collides with another credential class")
            }
            byID[grant.grantID] = grant
        }

        self.startupGrantsByID = byID
        self.startupForbiddenHashes = forbiddenTokenHashes
        self.monotonicBoundsByID = byID
        self.revokedGrantIDs = revokedGrantIDs
        let activeByID = byID.filter { !revokedGrantIDs.contains($0.key) }
        self.currentGrantsByID = activeByID
        self.currentGrants = Array(activeByID.values)
    }

    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private func failClosedUnlocked() {
        configHealthy = false
        currentGrantsByID = [:]
        currentGrants = []
    }

    private func authenticateUnlocked(bearerToken: String, operation: SessionOperation, nowMs: Int64) -> SessionSearchGrant? {
        guard configHealthy, Self.isValidBearerToken(bearerToken) else { return nil }
        let presentedHash = Self.sha256Hex(bearerToken)
        var matched: SessionSearchGrant?
        for grant in currentGrants {
            if Self.constantTimeEqual(grant.tokenSha256, presentedHash) {
                matched = grant
            }
        }
        guard let grant = matched else { return nil }
        guard !revokedGrantIDs.contains(grant.grantID) else { return nil }
        guard nowMs < grant.expiresAtMs else { return nil }
        guard grant.allows(operation) else { return nil }
        return grant
    }

    /// Authenticates a search bearer token. The caller then checks the request's project with `searchScope(forProject:)`.
    public func authenticateSearch(bearerToken: String, nowMs: Int64) -> SessionSearchGrant? {
        lock.withLock {
            authenticateUnlocked(bearerToken: bearerToken, operation: .search, nowMs: nowMs)
        }
    }

    /// Authenticates the separate session authority bearer token without accepting caller-supplied project
    /// authority. Used by `runir_session_read(ref, token_budget)` where the opaque ref's AAD binds project.
    public func authenticateSession(bearerToken: String, nowMs: Int64) -> SessionSearchGrant? {
        lock.withLock {
            authenticateUnlocked(bearerToken: bearerToken, operation: .read, nowMs: nowMs)
        }
    }

    public func activeGrant(grantID: String, for operation: SessionOperation, nowMs: Int64) -> SessionSearchGrant? {
        lock.withLock {
            guard configHealthy,
                  !revokedGrantIDs.contains(grantID),
                  let grant = currentGrantsByID[grantID],
                  nowMs < grant.expiresAtMs,
                  grant.allows(operation) else {
                return nil
            }
            return grant
        }
    }

    public func isActive(grantID: String, nowMs: Int64) -> Bool {
        lock.withLock {
            guard configHealthy,
                  !revokedGrantIDs.contains(grantID),
                  let grant = currentGrantsByID[grantID],
                  nowMs < grant.expiresAtMs else {
                return false
            }
            return grant.allowSearch || grant.allowRead
        }
    }

    public func revoke(grantID: String) {
        lock.withLock {
            _ = revokedGrantIDs.insert(grantID)
            currentGrantsByID.removeValue(forKey: grantID)
            currentGrants = Array(currentGrantsByID.values)
        }
    }

    /// Fails closed on unreadable, malformed, or untrusted live configuration without falling back to cached grants
    /// and without discarding persistent monotonic narrowing bounds.
    public func failClosed() {
        lock.withLock {
            failClosedUnlocked()
        }
    }

    /// Applies a live reloaded grant snapshot monotonically without ever widening authority beyond startup
    /// or prior narrowed bounds (including across transient `failClosed()` periods). Unknown new grant IDs
    /// are never admitted; withdrawn or widened grants are permanently revoked for the lifetime of this policy.
    @discardableResult
    public func applyReload(
        grants newGrants: [SessionSearchGrant],
        revokedGrantIDs newRevoked: Set<String>,
        forbiddenTokenHashes newForbidden: Set<String>
    ) -> Bool {
        lock.withLock {
            var seenIDs = Set<String>()
            var seenHashes = Set<String>()
            var incomingByID: [String: SessionSearchGrant] = [:]
            for grant in newGrants {
                guard seenIDs.insert(grant.grantID).inserted,
                      seenHashes.insert(grant.tokenSha256).inserted else {
                    failClosedUnlocked()
                    return false
                }
                if startupGrantsByID[grant.grantID] != nil {
                    incomingByID[grant.grantID] = grant
                }
            }

            revokedGrantIDs.formUnion(newRevoked)
            let forbidden = startupForbiddenHashes.union(newForbidden)
            var nextActiveByID: [String: SessionSearchGrant] = [:]

            for (grantID, startupGrant) in startupGrantsByID {
                if revokedGrantIDs.contains(grantID) {
                    continue
                }
                guard let next = incomingByID[grantID] else {
                    // Grant removed from live config -> permanently withdrawn for this daemon lifetime.
                    revokedGrantIDs.insert(grantID)
                    continue
                }
                let bound = monotonicBoundsByID[grantID] ?? startupGrant
                let identityUnchanged =
                    next.tokenSha256 == bound.tokenSha256 &&
                    !forbidden.contains(next.tokenSha256) &&
                    next.userID == bound.userID &&
                    next.client == bound.client &&
                    next.provider == bound.provider &&
                    next.logicalProject == bound.logicalProject &&
                    next.macProjectID == bound.macProjectID &&
                    next.isGlobal == bound.isGlobal &&
                    // A global grant's alias map only names hits, so a valid new map is accepted live.
                    Self.isValidBinding(next)
                let nonWidening =
                    !(next.locality == .sameDevice && bound.locality == .cloud) &&
                    next.expiresAtMs > 0 && next.expiresAtMs <= bound.expiresAtMs &&
                    !next.allowedSources.isEmpty &&
                    next.allowedSources.isSubset(of: bound.allowedSources) &&
                    next.allowedSources.isSubset(of: ActivityStore.supportedSessionSources) &&
                    Set(next.ownerEmails).isSubset(of: Set(bound.ownerEmails)) &&
                    !(next.allowSearch && !bound.allowSearch) &&
                    !(next.allowRead && !bound.allowRead) &&
                    (next.allowSearch || next.allowRead)

                if identityUnchanged && nonWidening {
                    monotonicBoundsByID[grantID] = next
                    nextActiveByID[grantID] = next
                } else {
                    // Any widening attempt or full capability withdrawal fails closed permanently.
                    revokedGrantIDs.insert(grantID)
                }
            }

            currentGrantsByID = nextActiveByID
            currentGrants = Array(nextActiveByID.values)
            configHealthy = true
            return true
        }
    }
}

public struct VerifiedSessionReference: Sendable, Equatable {
    public let recordID: String
    public let metaPrefixHex: String
    public let revisionPrefixHex: String
}

/// Deterministic AES-256-GCM opaque reference cipher bound to `(grant, recipient, locality, logicalProject, macProjectID, recordID, metaRevisionDigest, revisionDigest)`.
/// Identical inputs yield identical opaque references (preserving hidden-row invariance), while any change in grant,
/// recipient, locality, project, record text, prompt origin, attribution, or source revision yields a distinct reference and fails verification.
public struct SessionReferenceCipher: Sendable {
    private static let metaPrefixBytes = 4
    private static let revisionPrefixBytes = 8
    private let key: SymmetricKey
    private let nonceKey: SymmetricKey

    public init(secretKeyData: Data) throws {
        guard secretKeyData.count == 32 else {
            throw SessionPolicyError.invalidPolicy("reference cipher key must be 32 bytes")
        }
        self.key = SymmetricKey(data: secretKeyData)
        let derivedNonceKey = Data(HMAC<SHA256>.authenticationCode(for: Data("runir-session-ref-nonce-key-v2".utf8), using: self.key))
        self.nonceKey = SymmetricKey(data: derivedNonceKey)
    }

    public init(secretHex: String) throws {
        guard let data = Self.decodeHex32(secretHex.lowercased()) else {
            throw SessionPolicyError.invalidPolicy("reference cipher secretHex must be 64 hex chars (32 bytes)")
        }
        try self.init(secretKeyData: data)
    }

    private static func lengthPrefixed(_ fields: [String]) -> Data {
        var out = Data()
        for field in fields {
            let utf8 = Data(field.utf8)
            out.append(contentsOf: "\(utf8.count):".utf8)
            out.append(utf8)
            out.append(0x7C)
        }
        return out
    }

    private static func feedString(_ value: String, into hasher: inout SHA256) {
        let utf8 = Data(value.utf8)
        hasher.update(data: Data("\(utf8.count):".utf8))
        hasher.update(data: utf8)
        hasher.update(data: Data([0]))
    }

    private static func feedMetadata(_ meta: AuthorizedSessionMetadata, into hasher: inout SHA256) {
        feedString(meta.source.rawValue, into: &hasher)
        feedString(meta.sourceReference, into: &hasher)
        feedString(meta.kind.rawValue, into: &hasher)
        feedString(String(meta.startMs), into: &hasher)
        feedString(String(meta.endMs), into: &hasher)
        feedString(meta.startedFrom ?? "", into: &hasher)
        feedString(meta.sourceRevision ?? "", into: &hasher)
        // A record with no project feeds empty fields; attributed records hash exactly as before.
        feedString(meta.projectID ?? "", into: &hasher)
        feedString(meta.projectConfidence.map { String($0) } ?? "", into: &hasher)
        feedString(meta.projectRule?.rawValue ?? "", into: &hasher)
        feedString(meta.promptOrigin?.rawValue ?? "", into: &hasher)
    }

    /// Metadata-only digest checked unconditionally BEFORE loading `records.text` in Stage 1 of `runir_session_read`.
    public static func metadataRevisionDigest(of meta: AuthorizedSessionMetadata) -> Data {
        var hasher = SHA256()
        feedMetadata(meta, into: &hasher)
        return Data(hasher.finalize())
    }

    public static func metadataRevisionPrefixHex(of meta: AuthorizedSessionMetadata) -> String {
        hexEncode(metadataRevisionDigest(of: meta).prefix(metaPrefixBytes))
    }

    private static func fullRevisionDigest(metadata: AuthorizedSessionMetadata, text: String) -> Data {
        var hasher = SHA256()
        feedMetadata(metadata, into: &hasher)
        feedString(text, into: &hasher)
        return Data(hasher.finalize())
    }

    public static func revisionDigest(of hit: AuthorizedSessionHit) -> Data {
        fullRevisionDigest(metadata: hit.metadata, text: hit.text)
    }

    public static func revisionPrefixHex(of passage: AuthorizedSessionPassage) -> String {
        hexEncode(fullRevisionDigest(metadata: passage.metadata, text: passage.text).prefix(revisionPrefixBytes))
    }

    private static func aad(for grant: SessionSearchGrant) -> Data {
        if grant.isGlobal {
            // Seven fields, so never equal to a project-bound AAD. The record's own project, confidence and rule
            // are in the metadata digest, so reassigning its project still invalidates the reference.
            return lengthPrefixed([
                "runir-session-ref-v3",
                grant.grantID,
                grant.userID,
                grant.client,
                grant.provider,
                grant.locality.rawValue,
                "global"
            ])
        }
        return lengthPrefixed([
            "runir-session-ref-v3",
            grant.grantID,
            grant.userID,
            grant.client,
            grant.provider,
            grant.locality.rawValue,
            grant.logicalProject,
            grant.macProjectID
        ])
    }

    public func mintReference(grant: SessionSearchGrant, hit: AuthorizedSessionHit) throws -> String {
        let metaPrefix = Data(Self.metadataRevisionDigest(of: hit.metadata).prefix(Self.metaPrefixBytes))
        let revPrefix = Data(Self.revisionDigest(of: hit).prefix(Self.revisionPrefixBytes))
        var plaintext = Data()
        if let rawRecordBytes = Self.decodeHex32(hit.recordID) {
            plaintext.append(0x03)
            plaintext.append(rawRecordBytes)
        } else {
            let utf8 = Data(hit.recordID.utf8)
            var len = UInt16(utf8.count).bigEndian
            plaintext.append(0x04)
            plaintext.append(Data(bytes: &len, count: 2))
            plaintext.append(utf8)
        }
        plaintext.append(metaPrefix)
        plaintext.append(revPrefix)

        let aadData = Self.aad(for: grant)
        var nonceInput = aadData
        nonceInput.append(0)
        nonceInput.append(plaintext)
        let nonceBytes = Data(HMAC<SHA256>.authenticationCode(for: nonceInput, using: nonceKey)).prefix(12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aadData)
        guard let combined = sealed.combined else {
            throw SessionPolicyError.invalidPolicy("failed to encode opaque reference")
        }
        return "sref_" + Self.base64URLEncode(combined)
    }

    public func verifyReference(_ ref: String, grant: SessionSearchGrant) -> (recordID: String, revisionPrefixHex: String)? {
        guard let verified = verifyReadReference(ref, grant: grant) else { return nil }
        return (verified.recordID, verified.revisionPrefixHex)
    }

    public func verifyReadReference(_ ref: String, grant: SessionSearchGrant) -> VerifiedSessionReference? {
        guard ref.hasPrefix("sref_"),
              let combined = Self.base64URLDecode(String(ref.dropFirst(5))),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: Self.aad(for: grant)),
              let version = plaintext.first else {
            return nil
        }
        let body = plaintext.dropFirst()
        let metaLen = Self.metaPrefixBytes
        let revLen = Self.revisionPrefixBytes
        switch version {
        case 0x03:
            guard body.count == 32 + metaLen + revLen else { return nil }
            let idEnd = body.index(body.startIndex, offsetBy: 32)
            let metaEnd = body.index(idEnd, offsetBy: metaLen)
            return VerifiedSessionReference(
                recordID: Self.hexEncode(body[..<idEnd]),
                metaPrefixHex: Self.hexEncode(body[idEnd..<metaEnd]),
                revisionPrefixHex: Self.hexEncode(body[metaEnd...])
            )
        case 0x04:
            guard body.count >= 2 + metaLen + revLen else { return nil }
            let len = Int(body[body.startIndex]) << 8 | Int(body[body.index(after: body.startIndex)])
            guard body.count == 2 + len + metaLen + revLen else { return nil }
            let idStart = body.index(body.startIndex, offsetBy: 2)
            let idEnd = body.index(idStart, offsetBy: len)
            let metaEnd = body.index(idEnd, offsetBy: metaLen)
            guard let id = String(data: Data(body[idStart..<idEnd]), encoding: .utf8) else { return nil }
            return VerifiedSessionReference(
                recordID: id,
                metaPrefixHex: Self.hexEncode(body[idEnd..<metaEnd]),
                revisionPrefixHex: Self.hexEncode(body[metaEnd...])
            )
        default:
            return nil
        }
    }

    private static func decodeHex32(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count == 64 else { return nil }
        var out = Data(capacity: 32)
        for i in stride(from: 0, to: 64, by: 2) {
            guard let hi = hexNibble(chars[i]), let lo = hexNibble(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
        }
        return out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func hexEncode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 2 { b64 += "==" }
        else if rem == 3 { b64 += "=" }
        else if rem == 1 { return nil }
        return Data(base64Encoded: b64)
    }
}
