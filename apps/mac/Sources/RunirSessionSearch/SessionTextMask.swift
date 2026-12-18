import Foundation

/// Self-contained credential and cloud third-party contact masking for Mac session search.
/// Mirrors `MinniCore.TextMask` semantics plus inline secret assignments, bare bearer tokens,
/// truncated PEM keys, and Rúnir scoped token prefixes without linking `MinniCore`.
public enum SessionTextMask {
    private static func compiled(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // Constant patterns validated in tests; must never fail silently.
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let bullets = compiled("[•●]{3,}")
    private static let email = compiled(#"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, .caseInsensitive)
    private static let phone = compiled(#"(?<![\w])(?:\+\d|\(\d{2,4}\)|\d)[\d ().\-]{6,}\d(?![\w])"#)
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"-----BEGIN (?:[A-Z ]*PRIVATE KEY)-----(?:[\s\S]*?-----END (?:[A-Z ]*PRIVATE KEY)-----|(?:[ \t]*\r?\n[A-Za-z0-9+/= \t]+)+)?"#, "private-key"),
        (#"(?i)Authorization\s*:\s*Bearer\s+[^\s"']+"#, "bearer"),
        (#"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}(?![A-Za-z0-9._~+/=-])"#, "bearer"),
        (#"(?i)\b[A-Z0-9_]*(?:SECRET|PASSWORD|PASSWD|API_KEY|APIKEY|PRIVATE_KEY|ACCESS_KEY|CLIENT_SECRET|TOKEN(?!_?(?:BUDGET|COUNT|LIMIT|LENGTH|SIZE|MAX|MIN)|S\b))[A-Z0-9_]*["']?\s*[:=]\s*(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;}\])"'\r\n]+)"#, "secret-value"),
        (#"\b(?:rhk|rst|rctx|rpsg|rses)_[a-f0-9]{64}\b"#, "runir-token"),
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
        var result = bullets.stringByReplacingMatches(
            in: input,
            range: NSRange(input.startIndex..., in: input),
            withTemplate: "[masked]"
        )
        for (regex, label) in patterns {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: "[masked:\(label)]"
            )
        }
        return result
    }

    public static func thirdPartyContacts(_ input: String, ownerEmails: [String]) -> String {
        var result = input
        for match in email.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let found = String(result[range])
            if !ownerEmails.contains(where: { $0.caseInsensitiveCompare(found) == .orderedSame }) {
                result.replaceSubrange(range, with: "[masked:email]")
            }
        }
        for match in phone.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let candidate = result[range]
            // Require international '+' prefix or formatting separators so bare epoch timestamps are never masked.
            let hasPhoneFormatting = candidate.hasPrefix("+")
                || candidate.contains(where: { $0 == "-" || $0 == " " || $0 == "(" || $0 == ")" })
            let digitCount = candidate.filter(\.isNumber).count
            guard hasPhoneFormatting, digitCount >= 9, digitCount <= 15 else { continue }
            result.replaceSubrange(range, with: "[masked:phone]")
        }
        return result
    }

    public static func maskForRecipient(_ input: String, locality: RecipientLocality, ownerEmails: [String]) -> String {
        let maskedCreds = credentials(input)
        switch locality {
        case .sameDevice:
            return maskedCreds
        case .cloud:
            return thirdPartyContacts(maskedCreds, ownerEmails: ownerEmails)
        }
    }
}
