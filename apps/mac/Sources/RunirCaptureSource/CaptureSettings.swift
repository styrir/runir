import Foundation
import MinniCore

/// The capture agent's settings at one moment. Two are equal when the gate would
/// answer the same for every stored event.
struct CaptureSettings: Equatable {
    let config: MinniConfig
    private let rules: Rules

    init(_ folder: CaptureFolder) throws {
        guard let config = try? DataDirectory.readConfig(at: folder.directory) else { throw CaptureSourceError.settingsUnreadable }
        self.config = config
        rules = Rules(config)
    }

    static func == (one: CaptureSettings, other: CaptureSettings) -> Bool { one.rules == other.rules }

    /// A hash of the rules that can decide about this app's events, so that a
    /// decision about another app does not cause them to be read again.
    func fingerprint(bundleID: String) throws -> String {
        let id = bundleID.lowercased()
        var own = rules
        own.decisions = rules.decisions.map { $0.filter { $0.key == id } }
        for list in [\Rules.excludedApps, \.webCapable, \.notWebCapable] { own[keyPath: list].formIntersection([id]) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return hexDigest(try encoder.encode(own))
    }

    /// Only what can be asked about a stored event. Strict OCR and trust in
    /// top-level web areas are about evidence that is not stored.
    private struct Rules: Codable, Equatable {
        var decisions: [String: AppConsent]?
        var excludedApps, webCapable, notWebCapable: Set<String>
        let excludedNames, excludedDomains, protectedFolders: [String]

        init(_ config: MinniConfig) {
            decisions = config.appDecisions?.mapValues(\.decision)
            excludedApps = Set(config.excludedBundleIDs.map { $0.lowercased() })
            webCapable = Set(config.webCapableBundleIDs.map { $0.lowercased() })
            notWebCapable = Set(config.notWebCapableBundleIDs.map { $0.lowercased() })
            excludedNames = config.excludedApps
            excludedDomains = config.excludedDomains
            protectedFolders = [config.areasRoot ?? ""] + config.obsidianVaultRoots
        }
    }
}
