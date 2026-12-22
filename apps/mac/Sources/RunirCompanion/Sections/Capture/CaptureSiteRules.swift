import Foundation
import MinniCore

/// What typing a website into the blocked-sites box means, decided the way the capture agent decides it.
///
/// The agent compares the host of a page address with each entry (`CaptureGate.host`, then "equal or
/// ends with .entry"). An entry is therefore stored in the form that function produces, and is checked
/// against that same gate before it is saved: if the gate would not block `https://<entry>/`, the
/// entry is refused instead of being stored as a rule that does nothing.
struct SiteCheck: Equatable, Sendable {
    /// What goes into the settings file: the gate's own spelling of the host, with `*.` if it was typed.
    let stored: String
    /// The domain whose pages and subdomains this blocks.
    let domain: String
    /// Set when what was typed was changed to cover more of the site.
    let correction: String?

    /// One plain sentence saying what the entry blocks.
    var blocks: String { SiteRules.describe(domain: domain) }
}

enum SiteRules {
    /// Public suffixes made of two labels that people commonly meet. Blocking one of these would
    /// block every site under it. This is a short list of the common ones, not the full public
    /// suffix list, so it cannot catch every case.
    static let commonPublicSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "co.nz", "org.nz", "govt.nz",
        "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp", "co.kr", "or.kr", "co.in", "net.in", "org.in",
        "com.br", "net.br", "org.br", "com.ar", "com.mx", "com.co", "com.pe", "com.ve",
        "com.cn", "net.cn", "org.cn", "com.hk", "com.tw", "com.sg", "com.my", "com.ph", "co.id", "co.th",
        "co.za", "org.za", "co.il", "com.tr", "com.ua", "com.pl", "com.ru", "com.eg", "com.ng", "co.ke",
    ]

    /// Checks a typed website. Throws `invalidSite` for what is not a website and `siteTooBroad` for
    /// what would block a whole top-level or public suffix.
    static func check(_ input: String) throws -> SiteCheck {
        var text = input.trimmedOfSpaces
        var wildcard = false
        if text.lowercased().hasPrefix("*.") { wildcard = true; text.removeFirst(2) }
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }),
              let host = CaptureGate.host(text) else { throw CaptureSettingsError.invalidSite }

        guard isLocalOrAddress(host) || isDomainName(host) else { throw CaptureSettingsError.invalidSite }

        var domain = host
        var correction: String?
        if !isLocalOrAddress(host) {
            let labels = host.split(separator: ".")
            // A bare word such as "paypal", or what is left of a mistyped address such as "https".
            guard labels.count >= 2 else { throw CaptureSettingsError.invalidSite }
            if commonPublicSuffixes.contains(host) { throw CaptureSettingsError.siteTooBroad(host) }
            // "www.example.com" would leave "login.example.com" captured; block the site itself.
            if labels.count >= 3, labels[0] == "www" {
                domain = labels.dropFirst().joined(separator: ".")
                if commonPublicSuffixes.contains(domain) { throw CaptureSettingsError.siteTooBroad(domain) }
                correction = "Blocking \(domain) instead of \(host), so the whole site is covered, including www."
            }
        }

        let stored = wildcard ? "*." + domain : domain
        // The last word belongs to the gate: it must block this very site.
        let probe = MinniConfig(excludedBundleIDs: [], excludedApps: [], excludedDomains: [stored], areasRoot: nil, obsidianVaultRoots: [])
        let window = WindowMetadata(title: "t", url: "https://\(domain)/")
        guard CaptureGate(config: probe).excludedHost(in: window) == domain else { throw CaptureSettingsError.invalidSite }
        return SiteCheck(stored: stored, domain: domain, correction: correction)
    }

    /// What a stored entry blocks, in a sentence.
    static func describe(entry: String) -> String {
        let lower = entry.lowercased()
        return describe(domain: lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower)
    }

    static func describe(domain: String) -> String {
        if isLocalOrAddress(domain) { return "Blocks \(domain)." }
        if !domain.contains(".") { return "Blocks every address ending in .\(domain)." }
        if commonPublicSuffixes.contains(domain) { return "Blocks every address ending in .\(domain)." }
        return "Blocks \(domain) and every address under it, such as www.\(domain)."
    }

    private static func isLocalOrAddress(_ host: String) -> Bool {
        if host == "localhost" { return true }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return host.dropFirst().dropLast().allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
    }

    /// Letters and digits of any script, with single hyphens inside a label.
    private static func isDomainName(_ host: String) -> Bool {
        let label = #"[\p{L}\p{N}](?:[\p{L}\p{N}-]*[\p{L}\p{N}])?"#
        return host.range(of: "^\(label)(?:\\.\(label))*$", options: .regularExpression) != nil
    }
}
