import Foundation

private enum CredentialAppFloor {
    static let bundleIDs: Set<String> = [
        "com.agilebits.onepassword7", "com.1password.1password", "com.bitwarden.desktop",
        "com.apple.passwords", "com.dashlane.dashlane", "org.keepassxc.keepassxc",
        "com.apple.keychainaccess", "me.proton.pass.electron",
        "com.r4id4.authenticator-vault-macos"
    ]
    static let names: Set<String> = [
        "1password", "bitwarden", "dashlane", "keepassxc", "keychain access",
        "passwords", "proton pass", "nordpass", "enpass", "lastpass"
    ]
}

/// Seeds for a new config.json only. An existing file keeps its own lists, and the owner edits
/// them there; add a local bank to `excludedApps` and `excludedDomains`.
///
/// Each domain is one that the institution's own site uses, checked in December 2026, and covers
/// its subdomains. Where customers sign in matters most: Lloyds, for one, uses a second domain for
/// it. The list covers Europe and the United States. Every German Sparkasse also has a site of its
/// own, and only sparkasse.de is listed here.
public enum PaymentDefaults {
    public static let appNames = [
        "PayPal", "Wise", "Revolut", "N26", "bunq", "Monzo", "Starling",
        "Chase", "Bank of America", "Wells Fargo", "Citibank", "Capital One", "American Express",
        "HSBC", "Barclays", "Lloyds", "NatWest", "Santander", "ING", "Rabobank", "ABN AMRO",
        "Deutsche Bank", "Commerzbank", "Sparkasse", "BBVA", "CaixaBank", "UniCredit",
        "Nordea", "Danske Bank", "Handelsbanken", "DNB", "Swedbank", "SEB", "LHV", "Luminor", "Coop Pank"
    ]
    public static let domains = [
        "paypal.com", "wise.com", "revolut.com", "stripe.com", "n26.com", "bunq.com", "monzo.com", "starlingbank.com",
        "chase.com", "bankofamerica.com", "wellsfargo.com", "citi.com", "capitalone.com", "americanexpress.com",
        "citibank.com", "citibankonline.com",
        "hsbc.com", "hsbc.co.uk", "barclays.co.uk", "barclays.com", "lloydsbank.com", "lloydsbank.co.uk", "natwest.com",
        "santander.com", "santander.co.uk", "bancosantander.es", "gruposantander.es", "santanderbank.com", "santander.de", "santander.pt",
        "ing.com", "ing.nl", "ing.de", "rabobank.nl", "abnamro.nl",
        "deutsche-bank.de", "db.com", "deutsche-bank.es", "deutschebank.be", "dbeasy.it",
        "commerzbank.de", "sparkasse.de", "bbva.es", "caixabank.es", "unicredit.it",
        "nordea.com", "nordea.fi", "nordea.se", "nordea.dk", "nordea.no",
        "danskebank.com", "danskebank.dk", "danskebank.fi", "danskebank.no", "danskebank.se", "danskebank.co.uk",
        "handelsbanken.se", "handelsbanken.com", "handelsbanken.no", "handelsbanken.nl", "handelsbanken.co.uk", "dnb.no",
        "swedbank.se", "swedbank.ee", "swedbank.lv", "swedbank.lt", "seb.se", "seb.ee", "seb.lv", "seb.lt",
        "lhv.ee", "luminor.ee", "luminor.lv", "luminor.lt", "luminorgroup.com", "cooppank.ee", "*.bank"
    ]
}

public enum AppConsent: String, Codable, Sendable { case allow, deny }
public enum AppDecisionSource: String, Codable, Sendable { case prompt, settings, menu, migration }
public struct AppDecision: Codable, Equatable, Sendable {
    public var decision: AppConsent
    public var name: String
    public var decidedAt: Int64
    public var source: AppDecisionSource
    /// Kept when a decision changes and dropped when it is removed.
    private var unknown = UnknownKeys()
    public init(decision: AppConsent, name: String, decidedAt: Int64, source: AppDecisionSource) {
        self.decision = decision; self.name = name; self.decidedAt = decidedAt; self.source = source
    }

    private enum CodingKeys: String, CodingKey { case decision, name, decidedAt, source }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        decision = try values.decode(AppConsent.self, forKey: .decision)
        name = try values.decode(String.self, forKey: .name)
        decidedAt = try values.decode(Int64.self, forKey: .decidedAt)
        source = try values.decode(AppDecisionSource.self, forKey: .source)
        unknown = try UnknownKeys(in: decoder, besides: CodingKeys.self)
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(decision, forKey: .decision)
        try values.encode(name, forKey: .name)
        try values.encode(decidedAt, forKey: .decidedAt)
        try values.encode(source, forKey: .source)
        try unknown.encode(to: encoder)
    }
}

public struct MinniConfig: Codable, Equatable, Sendable {
    /// Per-app consent keyed by lowercased bundle ID. nil until migration runs; while nil the gate is exclusion-only.
    public var appDecisions: [String: AppDecision]?
    public func appDecision(bundleID: String) -> AppDecision? { appDecisions?[bundleID.lowercased()] }
    public var excludedBundleIDs: [String]
    public var excludedApps: [String]
    public var excludedDomains: [String]
    public var webCapableBundleIDs: [String]
    public var notWebCapableBundleIDs: [String]
    public var trustTopLevelWebAreaBundleIDs: [String]
    public var areasRoot: String?
    public var obsidianVaultRoots: [String]
    public var ownerEmails: [String]
    public var enhanceAccessibilityWhenEmpty: Bool = true
    public var strictNonWebOCR: Bool = false
    public var snapshotIntervalHours: Int = 12
    public var snapshotKeep: Int = 2
    private var unknown = UnknownKeys()
    /// Settings that the file did not have. Saving leaves them out until they are changed. A value
    /// written for one would replace what another process takes from its own environment, and an empty
    /// `obsidianVaultRoots` would stop protecting a vault.
    private var absent: Set<CodingKeys> = []
    /// For a new file. Per-app consent is on and nothing is decided, so nothing is captured until the
    /// owner allows an app. That matters most when the file went missing: the choices went with it.
    ///
    /// Without `STYRIR_VAULT_ROOT` in this process the vault list is left out, because
    /// an agent that does have it would take an empty list as the owner's choice.
    static func forNewFile() -> MinniConfig {
        var config = MinniConfig(appDecisions: [:])
        if config.obsidianVaultRoots.isEmpty { config.absent.insert(.obsidianVaultRoots) }
        return config
    }
    private static var environmentVaultRoots: [String] { ProcessInfo.processInfo.environment["STYRIR_VAULT_ROOT"].map { [$0] } ?? [] }
    public func trustsTopLevelWebArea(bundleID: String) -> Bool {
        trustTopLevelWebAreaBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }
    public var statsWarnings: [String] {
        areasRoot?.isEmpty == false ? [] : ["areasRoot not configured; AXDocument paths cannot be checked against Personal Areas"]
    }

    public init(excludedBundleIDs: [String] = [
        "com.agilebits.onepassword7", "com.1password.1password", "com.bitwarden.desktop",
        "com.apple.Passwords", "com.dashlane.Dashlane", "org.keepassxc.keepassxc",
        "com.apple.keychainaccess"
    ], excludedApps: [String] = ["1Password", "Bitwarden", "Dashlane", "KeePassXC", "Keychain Access", "Passwords"] + PaymentDefaults.appNames,
    excludedDomains: [String] = PaymentDefaults.domains,
    webCapableBundleIDs: [String] = [], notWebCapableBundleIDs: [String] = [], trustTopLevelWebAreaBundleIDs: [String] = [],
    areasRoot: String? = ProcessInfo.processInfo.environment["STYRIR_AREAS_ROOT"], ownerEmails: [String] = [],
    obsidianVaultRoots: [String]? = nil, strictNonWebOCR: Bool = false,
    appDecisions: [String: AppDecision]? = nil) {
        self.appDecisions = appDecisions
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedApps = excludedApps
        self.excludedDomains = excludedDomains
        self.webCapableBundleIDs = webCapableBundleIDs
        self.notWebCapableBundleIDs = notWebCapableBundleIDs
        self.trustTopLevelWebAreaBundleIDs = trustTopLevelWebAreaBundleIDs
        self.areasRoot = areasRoot
        self.obsidianVaultRoots = obsidianVaultRoots ?? Self.environmentVaultRoots
        self.ownerEmails = ownerEmails
        self.strictNonWebOCR = strictNonWebOCR
    }

    private enum CodingKeys: String, CodingKey { case appDecisions, excludedBundleIDs, excludedApps, excludedDomains, webCapableBundleIDs, notWebCapableBundleIDs, trustTopLevelWebAreaBundleIDs, areasRoot, obsidianVaultRoots, ownerEmails, enhanceAccessibilityWhenEmpty, strictNonWebOCR, snapshotIntervalHours, snapshotKeep }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        var missing: Set<CodingKeys> = []
        func value<T: Decodable>(_ key: CodingKeys, or fallback: T) throws -> T {
            if let value = try values.decodeIfPresent(T.self, forKey: key) { return value }
            missing.insert(key)
            return fallback
        }
        appDecisions = try values.decodeIfPresent([String: AppDecision].self, forKey: .appDecisions)
        excludedBundleIDs = try values.decode([String].self, forKey: .excludedBundleIDs)
        excludedApps = try values.decode([String].self, forKey: .excludedApps)
        excludedDomains = try values.decode([String].self, forKey: .excludedDomains)
        webCapableBundleIDs = try value(.webCapableBundleIDs, or: [])
        notWebCapableBundleIDs = try value(.notWebCapableBundleIDs, or: [])
        trustTopLevelWebAreaBundleIDs = try value(.trustTopLevelWebAreaBundleIDs, or: [])
        areasRoot = try values.decodeIfPresent(String.self, forKey: .areasRoot)
        obsidianVaultRoots = try value(.obsidianVaultRoots, or: Self.environmentVaultRoots)
        ownerEmails = try values.decode([String].self, forKey: .ownerEmails)
        enhanceAccessibilityWhenEmpty = try value(.enhanceAccessibilityWhenEmpty, or: true)
        strictNonWebOCR = try value(.strictNonWebOCR, or: false)
        snapshotIntervalHours = try value(.snapshotIntervalHours, or: 12)
        snapshotKeep = try value(.snapshotKeep, or: 2)
        absent = missing
        unknown = try UnknownKeys(in: decoder, besides: CodingKeys.self)
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        func put<T: Encodable & Equatable>(_ value: T, _ key: CodingKeys, unless fallback: T) throws {
            if absent.contains(key), value == fallback { return }
            try values.encode(value, forKey: key)
        }
        try values.encodeIfPresent(appDecisions, forKey: .appDecisions)
        try values.encode(excludedBundleIDs, forKey: .excludedBundleIDs)
        try values.encode(excludedApps, forKey: .excludedApps)
        try values.encode(excludedDomains, forKey: .excludedDomains)
        try put(webCapableBundleIDs, .webCapableBundleIDs, unless: [])
        try put(notWebCapableBundleIDs, .notWebCapableBundleIDs, unless: [])
        try put(trustTopLevelWebAreaBundleIDs, .trustTopLevelWebAreaBundleIDs, unless: [])
        try values.encodeIfPresent(areasRoot, forKey: .areasRoot)
        try put(obsidianVaultRoots, .obsidianVaultRoots, unless: Self.environmentVaultRoots)
        try values.encode(ownerEmails, forKey: .ownerEmails)
        try put(enhanceAccessibilityWhenEmpty, .enhanceAccessibilityWhenEmpty, unless: true)
        try put(strictNonWebOCR, .strictNonWebOCR, unless: false)
        try put(snapshotIntervalHours, .snapshotIntervalHours, unless: 12)
        try put(snapshotKeep, .snapshotKeep, unless: 2)
        try unknown.encode(to: encoder)
    }
}

/// One row of the Apps window.
public struct AppsListRow: Equatable, Sendable {
    public let bundleID: String
    public let name: String
    public let decision: AppConsent
    public let source: AppDecisionSource
    public let lastCaptured: Int64?
}

public enum AppsList {
    /// Shown locked in the Apps window; no decision can allow these.
    public static let lockedNames = ["1Password", "Bitwarden", "Dashlane", "Enpass", "KeePassXC", "Keychain Access",
                                     "LastPass", "NordPass", "Passwords", "Proton Pass", "Obsidian (Personal Areas)"]
    public static func rows(_ config: MinniConfig, lastCaptured: [String: Int64], search: String = "") -> [AppsListRow] {
        let term = search.trimmingCharacters(in: .whitespaces)
        return (config.appDecisions ?? [:]).map { key, value in
            AppsListRow(bundleID: key, name: value.name, decision: value.decision, source: value.source, lastCaptured: lastCaptured[key])
        }
        .filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.bundleID.localizedCaseInsensitiveContains(term) }
        .sorted { ($0.name.localizedLowercase, $0.bundleID) < ($1.name.localizedLowercase, $1.bundleID) }
    }
}

extension MinniConfig {
    /// Records a choice. Does nothing before migration or for a locked app; deletes no events.
    public mutating func setDecision(bundleID: String, name: String, _ decision: AppConsent, source: AppDecisionSource, now: Int64) {
        guard appDecisions != nil, !bundleID.isEmpty, CaptureGate.fixedFloor(AppIdentity(bundleID: bundleID, name: name)) == nil else { return }
        var entry = appDecision(bundleID: bundleID) ?? AppDecision(decision: decision, name: name, decidedAt: now, source: source)
        entry.decision = decision; entry.name = name; entry.decidedAt = now; entry.source = source
        appDecisions?[bundleID.lowercased()] = entry
    }
    /// Removes a choice so Minni asks again.
    public mutating func resetDecision(bundleID: String) { appDecisions?.removeValue(forKey: bundleID.lowercased()) }
}

/// One-time move to per-app consent. Deletes no events and changes nothing once decisions exist.
public enum AppDecisionMigration {
    public static func run(_ config: inout MinniConfig, capturedApps: [(bundleID: String, name: String)], now: Int64) -> Bool {
        guard config.appDecisions == nil else { return false }
        var decisions: [String: AppDecision] = [:]
        var names: [String: String] = [:]
        for app in capturedApps where !app.bundleID.isEmpty {
            let key = app.bundleID.lowercased()
            names[key] = app.name
            guard CaptureGate.fixedFloor(AppIdentity(bundleID: app.bundleID, name: app.name)) == nil else { continue }
            decisions[key] = AppDecision(decision: .allow, name: app.name, decidedAt: now, source: .migration)
        }
        for bundleID in config.excludedBundleIDs where !bundleID.isEmpty {
            let key = bundleID.lowercased()
            guard CaptureGate.fixedFloor(AppIdentity(bundleID: bundleID, name: "")) == nil else { continue }
            decisions[key] = AppDecision(decision: .deny, name: names[key] ?? bundleID, decidedAt: now, source: .migration)
        }
        config.excludedBundleIDs = []
        config.appDecisions = decisions
        return true
    }
}

public struct AppIdentity: Sendable { public let bundleID: String; public let name: String; public let webCapable: Bool; public let allowsAppSchemes: Bool; public let browserDocumentHandler: Bool
    public init(bundleID: String, name: String, webCapable: Bool = false, allowsAppSchemes: Bool = false, browserDocumentHandler: Bool = false) {
        self.bundleID = bundleID; self.name = name
        self.webCapable = webCapable || Self.webKitBrowserIDs.contains(bundleID.lowercased())
        self.allowsAppSchemes = allowsAppSchemes && !Self.webKitBrowserIDs.contains(bundleID.lowercased())
        self.browserDocumentHandler = browserDocumentHandler
    }
    private static let webKitBrowserIDs: Set<String> = ["com.apple.safari", "com.apple.safaritechnologypreview", "com.kagi.kagimacos", "com.duckduckgo.macos.browser"]
}
public struct WindowMetadata: Sendable { public let title: String; public let url: String?; public let documentPath: String?; public let webAreaURLs: [String]; public let metadataComplete: Bool; public let unreadableWebAreaURL: Bool; public let treeEmpty: Bool
    public init(title: String, url: String? = nil, documentPath: String? = nil, webAreaURLs: [String] = [], metadataComplete: Bool = true, unreadableWebAreaURL: Bool = false, treeEmpty: Bool = false) {
        self.title = title; self.url = url; self.documentPath = documentPath; self.webAreaURLs = webAreaURLs; self.metadataComplete = metadataComplete; self.unreadableWebAreaURL = unreadableWebAreaURL; self.treeEmpty = treeEmpty
    }
}
public enum ExclusionReason: String, Sendable { case app, consentPending, consentDenied, personalAreasApp, privateWindow, domain, areas, unknownBrowserURL, pageNotReadable, incompleteMetadata, concealedClipboard, secureField, unavailableCapture }
public struct CaptureState: Sendable {
    public let paused: Bool; public let locked: Bool; public let secureField: Bool
    public init(paused: Bool = false, locked: Bool = false, secureField: Bool = false) { self.paused=paused; self.locked=locked; self.secureField=secureField }
}
public struct ContentReadPermit: Sendable {
    public let app: AppIdentity; public let window: WindowMetadata
    fileprivate init(app: AppIdentity, window: WindowMetadata) { self.app=app; self.window=window }
}
public enum GateDecision: Sendable { case allowed(ContentReadPermit), excluded(ExclusionReason) }
public struct CapturedContent: Sendable {
    public let text: String
    public let permit: ContentReadPermit
    fileprivate init(text: String, permit: ContentReadPermit) { self.text = text; self.permit = permit }
}

/// Content readers receive a permit only after both metadata-only stages pass.
public struct CaptureGate: Sendable {
    public let config: MinniConfig
    public init(config: MinniConfig) { self.config = config }
    /// Always denied; no decision can allow these.
    public static func fixedFloor(_ app: AppIdentity) -> ExclusionReason? {
        if app.bundleID.isEmpty && app.name.isEmpty { return .app }
        if CredentialAppFloor.bundleIDs.contains(app.bundleID.lowercased()) ||
           CredentialAppFloor.names.contains(app.name.lowercased()) { return .app }
        if app.bundleID.caseInsensitiveCompare("md.obsidian") == .orderedSame || app.name.caseInsensitiveCompare("Obsidian") == .orderedSame { return .personalAreasApp }
        return nil
    }
    /// Order: fixed floor, exclusions, deny, allow, no decision. `allowUndecided` is for Pieces import only.
    public func checkApp(_ app: AppIdentity, allowUndecided: Bool = false) -> ExclusionReason? {
        if let floor = Self.fixedFloor(app) { return floor }
        if config.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(app.bundleID) == .orderedSame }) ||
           config.excludedApps.contains(where: { $0.caseInsensitiveCompare(app.name) == .orderedSame }) { return .app }
        guard config.appDecisions != nil else { return nil }
        switch config.appDecision(bundleID: app.bundleID)?.decision {
        case .deny: return .consentDenied
        case .allow: return nil
        case nil:
            guard allowUndecided else { return .consentPending }
            // An import can lack the bundle ID that a decision is kept under. Then the name has to do.
            return app.bundleID.isEmpty && isDenied(name: app.name) ? .consentDenied : nil
        }
    }
    private func isDenied(name: String) -> Bool {
        !name.isEmpty && config.appDecisions?.values.contains { $0.decision == .deny && $0.name.caseInsensitiveCompare(name) == .orderedSame } == true
    }
    public func webCapable(_ app: AppIdentity) -> Bool {
        if config.webCapableBundleIDs.contains(where: { $0.caseInsensitiveCompare(app.bundleID) == .orderedSame }) { return true }
        if config.notWebCapableBundleIDs.contains(where: { $0.caseInsensitiveCompare(app.bundleID) == .orderedSame }) { return false }
        return app.webCapable
    }
    public func checkWindow(_ window: WindowMetadata, app: AppIdentity) -> ExclusionReason? {
        let title = window.title.lowercased()
        if title.contains("private browsing") || title.contains("incognito") || title.contains("inprivate") || title.contains("private window") || title.contains("private tab") { return .privateWindow }
        if !window.metadataComplete { return .incompleteMetadata }
        if window.unreadableWebAreaURL { return .unknownBrowserURL }
        if let path = window.documentPath, excludedPath(path) { return .areas }
        if webCapable(app) && window.webAreaURLs.isEmpty { return .pageNotReadable }
        // Imported events carry a URL without live AX web areas. Live capture never
        // substitutes a cached URL for an unreadable web area.
        let urls = window.webAreaURLs.isEmpty ? [window.url].compactMap { $0 } : window.webAreaURLs
        var hasAllowedPage = false
        var hasOpaquePage = false
        var hasReadableWebArea = false
        for url in urls {
            let lower = url.lowercased()
            if lower == "about:blank" || lower == "about:srcdoc" { continue }
            if !window.webAreaURLs.isEmpty,
               (URLComponents(string: url)?.scheme?.isEmpty != false) { return .unknownBrowserURL }
            if url.lowercased().hasPrefix("file:") {
                guard let fileURL = URL(string: url), fileURL.isFileURL else { return .areas }
                if excludedPath(fileURL.path) { return .areas }
                hasAllowedPage = true
                hasReadableWebArea = true
                continue
            }
            if !lower.hasPrefix("file:"), let decoded = url.removingPercentEncoding,
               let fileStart = decoded.range(of: "file:", options: .caseInsensitive) {
                let embedded = String(decoded[fileStart.lowerBound...])
                if let fileURL = URL(string: embedded), fileURL.isFileURL,
                   excludedPath(fileURL.path) { return .areas }
            }
            if lower.hasPrefix("blob:") || lower.hasPrefix("data:") { hasOpaquePage = true; continue }
            // VS Code-family workbenches (Cursor, VS Code) load from
            // vscode-file://vscode-app/<absolute path>; gate that path like file:.
            if !window.webAreaURLs.isEmpty, lower.hasPrefix("vscode-file:") {
                guard app.allowsAppSchemes, let components = URLComponents(string: url),
                      components.host?.lowercased() == "vscode-app",
                      !components.path.isEmpty else { return .unknownBrowserURL }
                if excludedPath(components.path) { return .areas }
                hasReadableWebArea = true
                continue
            }
            if !window.webAreaURLs.isEmpty && !lower.hasPrefix("http:") && !lower.hasPrefix("https:") {
                let components = URLComponents(string: url)
                // This HTTP handler also ships these two local UI pages; app://fs is not its shell.
                let bundledChatGPTPage = app.bundleID.caseInsensitiveCompare("com.openai.codex") == .orderedSame &&
                    components?.scheme?.lowercased() == "app" && components?.host == "-" &&
                    components?.user == nil && components?.password == nil && components?.port == nil &&
                    ["/index.html", "/detached-window.html"].contains(components?.percentEncodedPath ?? "")
                let bundledT3Page = app.bundleID == "com.t3tools.t3code" &&
                    (url == "t3code://app/" || url.hasPrefix("t3code://app/#"))
                guard bundledChatGPTPage || bundledT3Page || (app.allowsAppSchemes &&
                    ["app", "vscode-webview"].contains(components?.scheme?.lowercased() ?? "")) else { return .unknownBrowserURL }
                hasReadableWebArea = true
                continue
            }
            let host = window.webAreaURLs.isEmpty ? Self.host(url) : URLComponents(string: url)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard let host, !host.isEmpty else { return .unknownBrowserURL }
            if isExcludedHost(host) { return .domain }
            hasAllowedPage = true
            hasReadableWebArea = true
        }
        if hasOpaquePage && !hasAllowedPage { return .pageNotReadable }
        if webCapable(app) && !hasReadableWebArea { return .pageNotReadable }
        return nil
    }
    public func excludedHost(in window: WindowMetadata) -> String? {
        window.webAreaURLs.compactMap(Self.host).first(where: isExcludedHost) ??
            window.url.flatMap(Self.host).flatMap { isExcludedHost($0) ? $0 : nil }
    }
    private func isExcludedHost(_ host: String) -> Bool {
        config.excludedDomains.contains {
            let domain = $0.lowercased().hasPrefix("*.") ? String($0.dropFirst(2)).lowercased() : $0.lowercased()
            return host == domain || host.hasSuffix("." + domain)
        }
    }
    public func excludedDocumentPath(_ path: String) -> Bool { excludedPath(path) }
    private func excludedPath(_ path: String) -> Bool {
        let path = URL(string: path).flatMap { $0.isFileURL ? $0.path : nil } ?? path
        let roots = (config.areasRoot.flatMap { $0.isEmpty ? nil : [$0] } ?? []) + config.obsidianVaultRoots
        return roots.contains { root in
            guard let canonicalRoot = Self.canonical(root), let canonicalPath = Self.canonical(path) else { return true }
            let lexicalPath = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
            let lexicalRoot = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).standardizedFileURL.path
            return Self.within(lexicalPath, root: lexicalRoot) || Self.within(canonicalPath, root: canonicalRoot)
        }
    }
    public func authorize(app: AppIdentity, window: WindowMetadata, state: CaptureState = CaptureState(),
                          allowUndecided: Bool = false) -> GateDecision {
        if state.paused || state.locked { return .excluded(.unavailableCapture) }
        if state.secureField { return .excluded(.secureField) }
        if let reason = checkApp(app, allowUndecided: allowUndecided) ?? checkWindow(window, app: app) { return .excluded(reason) }
        return .allowed(ContentReadPermit(app:app,window:window))
    }
    /// The gated read is the only way to construct content accepted by the store.
    public func capture(app: AppIdentity, window: WindowMetadata, state: CaptureState = CaptureState(), read: (ContentReadPermit) throws -> String?) throws -> CapturedContent? {
        guard case .allowed(let permit) = authorize(app:app,window:window,state:state), let text = try read(permit) else { return nil }
        return CapturedContent(text:text,permit:permit)
    }
    public func authorizeClipboard(app: AppIdentity, window: WindowMetadata, pasteboardTypes: [String], state: CaptureState = CaptureState()) -> GateDecision {
        if pasteboardTypes.contains(where: { ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"].contains($0) }) { return .excluded(.concealedClipboard) }
        return authorize(app: app, window: window, state: state)
    }
    private static func within(_ path: String, root: String) -> Bool {
        let path = path.lowercased(), root = root.lowercased()
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
    private static func canonical(_ path: String) -> String? { canonical(path, depth: 0) }
    private static func canonical(_ path: String, depth: Int) -> String? {
        guard !path.isEmpty, depth < 32 else { return nil }
        let standardized = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        var ancestor = standardized
        var remainder: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: ancestor.path) {
                let targetURL = URL(fileURLWithPath: target, relativeTo: ancestor.deletingLastPathComponent()).standardizedFileURL
                var joined = targetURL
                for component in remainder { joined.appendPathComponent(component) }
                return canonical(joined.path, depth: depth + 1)
            }
            guard ancestor.path != "/" else { return nil }
            remainder.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath().standardizedFileURL
        for component in remainder { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL.path
    }
    public static func host(_ url: String) -> String? {
        guard !url.lowercased().hasPrefix("file:") else { return nil }
        let host = (URLComponents(string:url)?.host ?? URLComponents(string:"https://" + url)?.host)?.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))
        return host?.isEmpty == false ? host : nil
    }
}

public protocol GatedContentReader: Sendable {
    func readContent(using permit: ContentReadPermit) async throws -> String?
}

public enum TextMask {
    private static func compiled(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // The patterns are constants, so a mistake in one shows in the first test. It must not go unmasked.
        try! NSRegularExpression(pattern: pattern, options: options)
    }
    private static let bullets = compiled("[•●]{3,}")
    private static let email = compiled(#"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, .caseInsensitive)
    private static let protectedSpans = compiled(
        #"(?<![A-Za-z0-9])(?:"# +
        #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}|"# +
        #"(?<![+\d.\-\u2010-\u2013])(?:19|20)\d{2}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\d|3[01])(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?(?![\-\u2010-\u2013]\d)|"# +
        #"(?<![+\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\.\d)(?::\d{1,5})?|"# +
        #"(?<![+\d.\-\u2010-\u2013)])(?<!\)[ \u00A0.\-\u2010-\u2013])-?(?:0|[1-9]\d*)\.\d+(?![.\-\u2010-\u2013/]\d)(?![ \u00A0](?:\d{1,4}[ \u00A0\-\u2010-\u2013]\d{2,8}|\(\d{2,4}\)[ \u00A0\-\u2010-\u2013]\d{3,4}|\/[ \u00A0]?\d))"# +
        #")(?![A-Za-z0-9])"#
    )
    private static let structuredPhone = compiled(
        #"(?<![A-Za-z0-9])(?:"# +
        #"(?:(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]?|1[ \u00A0.\-\u2010-\u2013]?)?\(\d{1,4}\)[ \u00A0.\-\u2010-\u2013]?\d{2,4}(?:[\-\u2010-\u2013]\d{3,8}|[ \u00A0]\d{3,4}(?:[ \u00A0]\d{4})?|\.\d{3,4}|[ \u00A0]\d{5,8})|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{1,3}[ \u00A0.\-\u2010-\u2013]\(\d{2,4}\)[ \u00A0.\-\u2010-\u2013]\d{3,4}|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{1,4}[ \u00A0]?\/[ \u00A0]?\d{5,9}|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{1,2}(?:[ \u00A0.\-\u2010-\u2013]\d{2}){4}|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{1,4}[ \u00A0.\-\u2010-\u2013]\d{3,5}[ \u00A0.\-\u2010-\u2013]\d{3,5}|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{1,5}[ \u00A0.\-\u2010-\u2013]\d{5,9}|"# +
        #"(?:\+|00)\d{1,3}[ \u00A0.\-\u2010-\u2013]\d{8,12}|"# +
        #"\+\d{9,15}|"# +
        #"(?<!\d[\-\u2010-\u2013])(?:1[.\-\u2010-\u2013])?\d{3}[ \u00A0\-\u2010-\u2013]\d{3,4}[\-\u2010-\u2013]\d{4}(?![\-\u2010-\u2013]\d)|"# +
        #"(?<!\d\.)(?:1\.)?\d{3}\.\d{3,4}\.\d{4}(?!\.\d)|"# +
        #"0\d{1,4}[ \u00A0]?\/[ \u00A0]?\d{5,9}|"# +
        #"(?:1[ \u00A0.])?\d{3,4}[ \u00A0]\d{3,4}[ \u00A0]\d{4}|"# +
        #"0\d{2,4}[ \u00A0]\d{6,8}"# +
        #")(?![A-Za-z0-9])"#
    )
    private static let fallbackPhone = compiled(
        #"(?<![A-Za-z0-9])(?:\+\d|\(\d{1,4}\)|\d)[\d \u00A0()\-\u2010-\u2013]{7,}\d(?![A-Za-z0-9])"#
    )
    private static let leadingPhoneContinuation = compiled(#"(?:\+|\d[ \u00A0()\-\u2010-\u2013]+)$"#)
    private static let trailingContinuation = compiled(#"^(?:[ \u00A0()\-\u2010-\u2013]+\d|[./]\d)"#)
    private static let trailingSingleSpace = compiled(#"^[ \u00A0](?![ \u00A0])"#)
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"-----BEGIN (?:[A-Z ]*PRIVATE KEY)-----[\s\S]*?-----END (?:[A-Z ]*PRIVATE KEY)-----"#, "private-key"),
        (#"(?im)^\s*[A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|PASSWD|API_KEY|APIKEY|PRIVATE_KEY|ACCESS_KEY|CLIENT_SECRET)[A-Z0-9_]*\s*[:=]\s*[^\r\n]+"#, "secret-value"),
        (#"(?i)Authorization\s*:\s*Bearer\s+[^\s]+"#, "bearer"),
        (#"\bsk-ant-[A-Za-z0-9_-]{8,}\b"#, "anthropic-key"),
        (#"\bsk-(?:proj-)?[A-Za-z0-9_-]{8,}\b"#, "openai-key"),
        (#"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#, "aws-key"),
        (#"\b(?:gh[opusr]_[A-Za-z0-9]{8,}|github_pat_[A-Za-z0-9_]{8,})\b"#, "github-token"),
        (#"\bxox[abposr]-[A-Za-z0-9-]{8,}\b"#, "slack-token"),
        (#"\bAIza[A-Za-z0-9_-]{20,}\b"#, "google-key"),
        (#"\b(?:sk_live_|rk_live_|sk_test_)[A-Za-z0-9]{8,}\b"#, "stripe-key"),
        (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#, "jwt")
    ].map { (compiled($0.0), $0.1) }
    public static func credentials(_ input: String) -> String {
        var result = input
        // Chromium exposes password length as a run of bullet glyphs in
        // cross-tree web-area text. Replace the whole run with a fixed token.
        result = bullets.stringByReplacingMatches(in: result,
            range: NSRange(result.startIndex..., in: result), withTemplate: "[masked]")
        for (regex, label) in patterns {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "[masked:\(label)]")
        }
        return result
    }
    static func normalizeOwnerEmails(_ ownerEmails: [String]) -> Set<String> {
        Set(ownerEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }
    private static func maskMatches(_ regex: NSRegularExpression, in text: String) -> String {
        var result = text
        for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            guard result[range].filter(\.isNumber).count >= 9 else { continue }
            result.replaceSubrange(range, with: "[masked:phone]")
        }
        return result
    }
    private static func maskPhonesInSegment(_ segment: String) -> String {
        // Pass 1: collect complete >= 9-digit structured phone matches, validating right-to-left
        // against fallback-consumable trailing continuations (allowing a split only before an
        // adjacent accepted structured phone separated by a single space) and left-to-right against
        // leading phone prefixes. Dot/slash matches bypass fallback deferral because fallbackPhone
        // does not cross '.' or '/'.
        let candidates = structuredPhone
            .matches(in: segment, range: NSRange(segment.startIndex..., in: segment))
            .compactMap { Range($0.range, in: segment) }
            .filter { segment[$0].filter(\.isNumber).count >= 9 }
        var rightValid = Array(repeating: false, count: candidates.count)
        var acceptedStarts: Set<String.Index> = []
        for idx in candidates.indices.reversed() {
            let range = candidates[idx]
            let hasDotOrSlash = segment[range].contains(".") || segment[range].contains("/")
            if !hasDotOrSlash {
                let tail = String(segment[range.upperBound...].prefix(16))
                let tailRange = NSRange(tail.startIndex..., in: tail)
                if trailingContinuation.firstMatch(in: tail, range: tailRange) != nil {
                    let isAdjacentAcceptedPhone =
                        trailingSingleSpace.firstMatch(in: tail, range: tailRange) != nil &&
                        acceptedStarts.contains(segment.index(after: range.upperBound))
                    if !isAdjacentAcceptedPhone {
                        continue
                    }
                }
            }
            rightValid[idx] = true
            acceptedStarts.insert(range.lowerBound)
        }
        var structuredMatches: [Range<String.Index>] = []
        var scanCursor = segment.startIndex
        for (idx, range) in candidates.enumerated() where rightValid[idx] {
            let hasDotOrSlash = segment[range].contains(".") || segment[range].contains("/")
            if !hasDotOrSlash {
                let prefix = String(segment[scanCursor..<range.lowerBound])
                if leadingPhoneContinuation.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil {
                    continue
                }
            }
            structuredMatches.append(range)
            scanCursor = range.upperBound
        }
        guard !structuredMatches.isEmpty else {
            return maskMatches(fallbackPhone, in: segment)
        }
        // Pass 2: run the 9+ digit strict-superset fallback on every remaining unmasked sub-segment.
        var output = ""
        output.reserveCapacity(segment.count)
        var cursor = segment.startIndex
        for range in structuredMatches {
            if cursor < range.lowerBound {
                output.append(maskMatches(fallbackPhone, in: String(segment[cursor..<range.lowerBound])))
            }
            output.append("[masked:phone]")
            cursor = range.upperBound
        }
        if cursor < segment.endIndex {
            output.append(maskMatches(fallbackPhone, in: String(segment[cursor..<segment.endIndex])))
        }
        return output
    }
    public static func thirdPartyContacts(_ input: String, ownerEmails: [String]) -> String {
        var result = input
        let normalizedOwners = normalizeOwnerEmails(ownerEmails)
        for match in email.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            if !normalizedOwners.contains(String(result[range]).lowercased()) {
                result.replaceSubrange(range, with: "[masked:email]")
            }
        }
        // Preserve UUIDs, ISO dates/timestamps, IPv4 addresses, and standalone single-dot decimals untouched by phone masking.
        let protected = protectedSpans.matches(in: result, range: NSRange(result.startIndex..., in: result))
        guard !protected.isEmpty else { return maskPhonesInSegment(result) }
        var output = ""
        output.reserveCapacity(result.count)
        var cursor = result.startIndex
        for match in protected {
            guard let range = Range(match.range, in: result) else { continue }
            if cursor < range.lowerBound {
                output.append(maskPhonesInSegment(String(result[cursor..<range.lowerBound])))
            }
            output.append(contentsOf: result[range])
            cursor = range.upperBound
        }
        if cursor < result.endIndex {
            output.append(maskPhonesInSegment(String(result[cursor..<result.endIndex])))
        }
        return output
    }
}
