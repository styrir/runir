import Foundation

/// One thing the owner asked for, kept as data so that it can be applied again and remembered.
public enum SettingsChange: Codable, Equatable, Sendable {
    /// `at` is when the owner answered. An "allow" gives way to a later "don't allow" saved by another process.
    case decide(bundleID: String, name: String, decision: AppConsent, source: AppDecisionSource, at: Int64)
    case askAgain(bundleID: String)
    case blockSite(String)
    /// The one-time move to per-app consent.
    case startPerAppConsent(captured: [String: String], at: Int64)

    func apply(to config: inout MinniConfig) {
        switch self {
        case .decide(let bundleID, let name, let decision, let source, let at):
            guard config.appDecisions != nil else {
                // Before per-app consent there is only the exclusion list.
                if decision == .deny, !bundleID.isEmpty, !config.excludedBundleIDs.contains(bundleID) { config.excludedBundleIDs.append(bundleID) }
                return
            }
            // A time in the future comes from a clock that was set back, and says nothing about the order.
            if decision == .allow, let saved = config.appDecision(bundleID: bundleID), saved.decision == .deny,
               saved.decidedAt > at, saved.decidedAt <= Clock.milliseconds() { return }
            config.setDecision(bundleID: bundleID, name: name, decision, source: source, now: at)
        case .askAgain(let bundleID): config.resetDecision(bundleID: bundleID)
        case .blockSite(let site): if !config.excludedDomains.contains(site) { config.excludedDomains.append(site) }
        case .startPerAppConsent(let captured, let at):
            _ = AppDecisionMigration.run(&config, capturedApps: captured.map { (bundleID: $0.key, name: $0.value) }, now: at)
        }
    }
}

/// The agent's view of its settings: the file, and what the owner asked for that is not in the file yet.
///
/// A change takes effect at once where it restricts capture, and only when it is saved where it allows
/// more. It is saved in the background and tried again until that works, so another process that holds
/// the settings can delay a "Don't allow" in the file but not in what is captured.
public final class AgentSettings: @unchecked Sendable {
    public let directory: URL
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.styrir.minni.settings", qos: .userInitiated)
    private let remember: @Sendable ([SettingsChange]) -> Void
    private let retryDelay: TimeInterval
    private var unsaved: [(change: SettingsChange, saved: @Sendable () -> Void)]
    private var failure: String?
    private var retryScheduled = false
    private var whyUnreadable: String?
    private var news: String?
    /// There was a file before, so one that is missing went missing. At launch a store says the same.
    private var expectsFile: Bool
    private var hadDecisions = false
    /// Called on a background queue after a save and after a first failure.
    public var onUpdate: @Sendable () -> Void {
        get { lock.withLock { update } }
        set { lock.withLock { update = newValue } }
    }
    private var update: @Sendable () -> Void = {}

    /// `unsaved` is what `remember` was last given, so that changes outlive a relaunch.
    public init(directory: URL, unsaved: [SettingsChange] = [], retryDelay: TimeInterval = 1,
                remember: @escaping @Sendable ([SettingsChange]) -> Void = { _ in }) {
        self.directory = directory; self.remember = remember; self.retryDelay = retryDelay
        self.unsaved = unsaved.map { ($0, {}) }
        expectsFile = FileManager.default.fileExists(atPath: directory.appendingPathComponent("minni.sqlite").path)
        if !unsaved.isEmpty { queue.async { self.save() } }
    }

    /// What capture must follow now. Throws when the file cannot be read, and then nothing may be captured.
    public func current() throws -> MinniConfig {
        // The changes are taken first: one that is saved in between is then applied twice, not missed.
        let waiting = lock.withLock { unsaved.map(\.change) }
        var config = try readFile()
        for change in waiting {
            let before = config
            change.apply(to: &config)
            config.keepRestrictions(of: before)
        }
        return config
    }

    /// The file, and what the owner has to be told about it.
    private func readFile() throws -> MinniConfig {
        let isMissing = !FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path)
        var config: MinniConfig
        do { config = try DataDirectory.loadConfig(at: directory) }
        catch {
            let (isNew, notify) = lock.withLock { () -> (Bool, @Sendable () -> Void) in
                let why = Self.reason(error)
                defer { whyUnreadable = why; expectsFile = true }
                return (whyUnreadable != why, update)
            }
            if isNew { notify() }
            throw error
        }
        let (isNew, lostConsent, notify) = lock.withLock { () -> (Bool, Bool, @Sendable () -> Void) in
            var isNew = whyUnreadable != nil
            whyUnreadable = nil
            // Consent that was on stays on, whatever file is put in its place.
            let lostConsent = config.appDecisions == nil && hadDecisions
            if isMissing && expectsFile || lostConsent {
                news = isMissing ? "The settings file was missing. App choices and blocked sites start again." : "The settings file was replaced by one without app choices. Rúnir asks again."
                isNew = true
            }
            expectsFile = true
            hadDecisions = hadDecisions || config.appDecisions != nil
            return (isNew, lostConsent, update)
        }
        if lostConsent {
            let restart = SettingsChange.startPerAppConsent(captured: [:], at: Clock.milliseconds())
            restart.apply(to: &config)
            let isWaiting = lock.withLock { unsaved.contains { if case .startPerAppConsent = $0.change { true } else { false } } }
            if !isWaiting { change(restart) }
        }
        if isNew { notify() }
        return config
    }
    private static func reason(_ error: Error) -> String {
        func name(_ path: [any CodingKey]) -> String { path.map(\.stringValue).joined(separator: " › ") }
        switch error {
        case DecodingError.dataCorrupted(let context) where !context.codingPath.isEmpty:
            return "“\(name(context.codingPath))” in config.json has a value this version does not know."
        case DecodingError.typeMismatch(_, let context) where !context.codingPath.isEmpty:
            return "“\(name(context.codingPath))” in config.json is not of the expected kind."
        case DecodingError.keyNotFound(let key, let context): return "“\(name(context.codingPath + [key]))” is missing from config.json."
        case is DecodingError: return "config.json is empty or damaged."
        default: return "config.json cannot be opened."
        }
    }

    /// Why the owner's changes are not saved, or nil. They are still being tried.
    public var problem: String? { lock.withLock { failure } }
    /// Why the file cannot be read, or nil. Nothing is captured meanwhile.
    public var unreadable: String? { lock.withLock { whyUnreadable } }
    /// Something the owner should know about the file, until `acknowledge`.
    public var notice: String? { lock.withLock { news } }
    public func acknowledge() { lock.withLock { news = nil } }
    public var hasUnsavedChanges: Bool { lock.withLock { !unsaved.isEmpty } }

    /// Returns at once. `saved` is called on a background queue when the change is in the file.
    public func change(_ change: SettingsChange, saved: @escaping @Sendable () -> Void = {}) {
        lock.withLock {
            unsaved.append((change, saved))
            remember(unsaved.map(\.change))
        }
        queue.async { self.save() }
    }

    /// Waits for one more try, for use before quitting. True when everything is saved.
    public func saveNow() -> Bool { queue.sync { save() }; return !hasUnsavedChanges }

    private func save() {
        let waiting = lock.withLock { unsaved }
        guard !waiting.isEmpty else { return }
        do {
            // The file may be missing, and `updateConfig` does not create it.
            _ = try DataDirectory.loadConfig(at: directory)
            try DataDirectory.updateConfig(at: directory) { config in
                for item in waiting { item.change.apply(to: &config) }
            }
        } catch {
            let (first, notify) = lock.withLock { () -> (Bool, @Sendable () -> Void) in
                defer { failure = String(describing: error) }
                return (failure == nil, update)
            }
            if first { notify() }
            retryLater()
            return
        }
        let notify = lock.withLock { () -> @Sendable () -> Void in
            unsaved.removeFirst(waiting.count)
            failure = nil
            remember(unsaved.map(\.change))
            return update
        }
        waiting.forEach { $0.saved() }
        notify()
    }
    private func retryLater() {
        guard !lock.withLock({ defer { retryScheduled = true }; return retryScheduled }) else { return }
        queue.asyncAfter(deadline: .now() + retryDelay) {
            self.lock.withLock { self.retryScheduled = false }
            self.save()
        }
    }
}

extension MinniConfig {
    /// Undoes whatever lets through something that `before` did not.
    fileprivate mutating func keepRestrictions(of before: MinniConfig) {
        func joined(_ new: [String], _ old: [String]) -> [String] { new + old.filter { !new.contains($0) } }
        excludedApps = joined(excludedApps, before.excludedApps)
        excludedDomains = joined(excludedDomains, before.excludedDomains)
        // The move to per-app consent turns these into decisions, and allows only what was captured before it.
        guard before.appDecisions != nil else { return }
        excludedBundleIDs = joined(excludedBundleIDs, before.excludedBundleIDs)
        for (bundleID, entry) in appDecisions ?? [:] where entry.decision == .allow && before.appDecisions?[bundleID]?.decision != .allow {
            appDecisions?[bundleID] = before.appDecisions?[bundleID]
        }
    }
}
