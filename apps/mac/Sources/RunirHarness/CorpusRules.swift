import Darwin
import Foundation

extension Corpus {
    /// What is wrong with the corpus as a whole: files nobody uses, expected files
    /// nobody could have reviewed, and anything that looks real. It names the file,
    /// line and rule, never the words: they may be somebody's.
    public func problems(_ subjects: [Subject], identity: [String: String] = Corpus.identityOfThisMac) throws -> [String] {
        var found: [String] = []
        let names = Set(subjects.map(\.description))
        for folder in try Self.folders(in: root).map(\.lastPathComponent) where !names.contains(folder) { found.append("\(folder): no such source") }

        for path in try Scenario.files(under: root) {
            let parts = path.split(separator: "/").map(String.init)
            let isInput = parts.count > 4 && parts[3] == "input"
            let isUsed = isInput || parts.count == 2 && parts[1] == "source.json"
                || parts.count == 4 && ["scenario.json", "expected.json"].contains(parts[3])
            if !isUsed { found.append("\(path): nobody reads this file") }

            let text = String(decoding: try Data(contentsOf: root.appendingPathComponent(path)), as: UTF8.self)
            let isActivity = isInput || parts.last == "expected.json"
            for rule in Self.namesLookReal(path, identity) { found.append("\(path): its name has \(rule)") }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                for rule in Self.looksReal(String(line), isActivity: isActivity, identity) { found.append("\(path):\(index + 1): has \(rule)") }
            }
            if parts.last == "expected.json", text.count(where: { $0 == "\n" }) > Golden.lineLimit {
                found.append("\(path): is longer than \(Golden.lineLimit) lines; split the scenario")
            }
        }
        for subject in subjects {
            let leaks = try settings(of: subject).knownLeaks
            for scenario in try scenarios(of: subject) {
                guard let text = try? String(contentsOf: scenario.expectedFile, encoding: .utf8) else { continue }
                for name in scenario.markers(.excluded) where text.contains(name.braced) && !leaks.contains("\(name)") {
                    found.append("\(scenario)/expected.json: contains \(name), which must not be anywhere")
                }
            }
        }
        return found
    }

    /// This Mac's own names, which no invented file would have.
    public static var identityOfThisMac: [String: String] {
        var host = [CChar](repeating: 0, count: 256)
        gethostname(&host, host.count)
        let name = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return ["this Mac's user name": NSUserName(), "this Mac's host name": String(name.prefix { $0 != "." }), "this Mac's home folder": NSHomeDirectory()]
    }

    private static func namesLookReal(_ path: String, _ identity: [String: String]) -> [String] {
        // The path below Corpora is not an absolute one.
        path.split(separator: "/").flatMap { looksReal(String($0), isActivity: false, identity) }
    }

    /// The rules a line breaks.
    static func looksReal(_ line: String, isActivity: Bool, _ identity: [String: String]) -> [String] {
        var broken: [String] = []
        // Not after a letter, a closing brace or another slash: "and/or", "{{out:x}}/y", "https://". Nor "</tag>".
        if line.matches(of: /(?:^|[^A-Za-z0-9_.}\/<])(\/[A-Za-z][A-Za-z0-9_.-]*)/).contains(where: { $0.1 != "/work" })
            || line.contains(/(?:^|[^A-Za-z0-9])~\//) || line.contains(/-(?:Users|home)-/) || line.contains(/\b[A-Za-z]:\\\\?[A-Za-z]/) {
            broken.append("a path outside /work")
        }
        let mail = line.matches(of: /[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)/).map(\.1)
        if !mail.allSatisfy(isInvented) { broken.append("a mail address outside example.*") }
        let addressed = line.matches(of: /[a-z]+:\/\/(?:[^\/@\s"]*@)?([A-Za-z0-9.-]+)/).map(\.1)
        let bare = line.matches(of: /\b((?:[A-Za-z0-9-]+\.)+(?:com|org|net|io|dev|ai|app|co|eu|de|ee|uk|fr|ru|us|local|lan|internal|home))\b/).map(\.1)
        if !(addressed + bare).allSatisfy(isInvented) || line.contains(/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/) { broken.append("a host outside example.*") }
        let uuids = line.matches(of: /[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/)
        if !uuids.allSatisfy({ $0.0.hasPrefix("00000000-") }) { broken.append("an id that does not start with 00000000-") }
        // Letters and digits in one long run: tokens, hashes, keys and base64.
        if line.matches(of: /[A-Za-z0-9+=]{20,}/).contains(where: { $0.0.contains(/[0-9]/) && $0.0.contains(/[A-Za-z]/) }) {
            broken.append("a long id, hash or encoded value")
        }
        if isActivity {
            let dates = line.matches(of: /\b(\d{4}-\d\d)-\d\d/).map(\.1)
            let numbers = line.matches(of: /\b(\d{10}|\d{13})\b/).compactMap { Int64($0.1) }.map { $0 < 10_000_000_000 ? $0 * 1000 : $0 }
            if !dates.allSatisfy({ $0 == "2026-03" || $0 == "0000-00" }) || !numbers.allSatisfy({ (1_772_323_200_000..<1_775_001_600_000).contains($0) }) {
                broken.append("a time outside March 2026")
            }
        }
        for (what, value) in identity.sorted(by: { $0.key < $1.key }) where value.count > 2 {
            let escaped = NSRegularExpression.escapedPattern(for: value)
            if line.range(of: "(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])", options: [.regularExpression, .caseInsensitive]) != nil { broken.append(what) }
        }
        return broken
    }

    private static func isInvented(_ host: Substring) -> Bool {
        host.lowercased().split(separator: ".").suffix(2).first == "example" || host.lowercased().hasSuffix(".example")
    }
}

extension SourceSettings {
    /// Excluded markers that today's adapter is known to let through.
    var knownLeaks: Set<String> {
        Set((known ?? []).filter { $0.check == Check.excludedNowhere.name }.flatMap(\.at))
    }
}
