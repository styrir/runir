import Foundation
import MinniCore
import RunirSources

/// The one thing this screen needs a writable store for: Forget. The real implementation is the
/// agent's own store, opened only for the length of the Forget; tests substitute a recorder so a
/// forget call can be checked without touching any data. Everything else is read through
/// `EventStore.reading`, which never writes.
protocol CaptureStoreAccess {
    func finishForget(waiting: Bool) throws
    func tellingWhenRemoved<T>(_ whenRemoved: @escaping (Int) -> Void, _ work: () throws -> T) rethrows -> T
    func forgetRange(start: Int64, end: Int64, allSources: Bool) throws -> Int
    func forgetApp(_ value: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int
    func forgetDomain(_ domain: String, allSources: Bool, start: Int64?, end: Int64?) throws -> Int
}

extension EventStore: CaptureStoreAccess {}

enum CaptureSettingsError: Error, Equatable, LocalizedError {
    /// The agent has not written its settings yet, or has not switched to per-app choices.
    case notStarted
    /// A fixed rule blocks this app; no choice can allow it.
    case locked(String)
    /// A rule in the agent's settings already excludes this app.
    case excluded(String)
    case invalidSite
    case alreadyBlocked(String)
    /// An entry that would block a whole top-level or public suffix.
    case siteTooBroad(String)
    case invalidRange
    /// A Forget request with no app or no site named.
    case nothingChosen
    /// A capture file here is a link or has a second name.
    case linkedFile
    /// The safety latch is on and this is the real data directory.
    case viewOnly

    var errorDescription: String? {
        switch self {
        case .viewOnly: CaptureLatch.message
        case .notStarted: "The capture agent hasn't set up per-app choices yet."
        case .locked(let name): "\(name) is always blocked. No choice can allow it."
        case .excluded(let name): "\(name) is excluded by a rule in the capture settings."
        case .invalidSite: "Enter a website like example.com or *.example.com."
        case .alreadyBlocked(let site): "\(site) is already blocked."
        case .siteTooBroad(let site): "\(site) would block every website under it. Enter a specific website such as example.com."
        case .nothingChosen: "Choose an app or a site first."
        case .linkedFile: "A capture file here is a link, or has a second name, so it will not be changed."
        case .invalidRange: "The start of the range is after its end."
        }
    }
}

/// The safety latch. While `isOn`, `CaptureSettings` refuses every write and every Forget when its
/// data directory is the real default one, and the screen says so. Any other directory (tests,
/// the data-directory override pointing at an invented folder) is unaffected. This is the one switch; only the
/// contract that qualifies the Capture screen, after its fixes pass independent re-review, sets it false.
enum CaptureLatch {
    static let isOn = true

    /// The line the screen shows, and the reason a refused call reports.
    static let message = "This screen is view-only. You can check capture settings here, but you can’t change them or remove activity."

    /// The capture agent's default data directory, whatever the data-directory override says. The home
    /// folder comes from the account record, not from the environment, so changing `HOME` or
    /// `CFFIXED_USER_HOME` cannot move it.
    static var realDirectory: URL {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support/Minni", isDirectory: true)
    }

    /// True when the settings file or the store file in `directory` is a link or has a second name.
    /// Another folder whose store is a link to the real one would otherwise get past the comparison of
    /// folders. Kept after the latch is gone: a screen that edits files should not follow a link.
    static let storeFile = "minni.sqlite"

    static func hasLinkedFile(in directory: URL) -> Bool {
        ["config.json", storeFile].contains { name in
            var info = stat()
            guard lstat(directory.appendingPathComponent(name).path, &info) == 0 else { return false }
            return (info.st_mode & S_IFMT) == S_IFLNK || info.st_nlink > 1
        }
    }

    /// True when both names reach the same folder: the same path once links are resolved, or the same
    /// folder on disk reached by another route. Letter case is ignored, so on a case-sensitive volume
    /// two folders that differ only by case also count as the same, which is the safe direction.
    static func isSameDirectory(_ a: URL, _ b: URL) -> Bool {
        func canonical(_ url: URL) -> String {
            var path = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            return path
        }
        if canonical(a) == canonical(b) { return true }
        let ids = [a, b].map { try? $0.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier }
        if let first = ids[0], let second = ids[1] { return first.isEqual(second) }
        return false
    }
}

/// What a forget request removes.
enum ForgetTarget: Equatable, Sendable {
    case everything
    /// An app's name or bundle identifier.
    case app(String)
    case site(String)
}

struct ForgetRequest: Equatable, Sendable {
    var target: ForgetTarget
    /// Milliseconds since 1970, as the store takes them.
    var start: Int64
    var end: Int64
}

extension ForgetRequest {
    /// Whether it says what to forget at all. Nothing that does not is ever begun.
    func check() throws {
        guard start <= end else { throw CaptureSettingsError.invalidRange }
        switch target {
        case .app(let value) where value.trimmedOfSpaces.isEmpty: throw CaptureSettingsError.nothingChosen
        case .site(let value) where value.trimmedOfSpaces.isEmpty: throw CaptureSettingsError.nothingChosen
        default: break
        }
    }
}

struct SeenApp: Equatable, Sendable {
    let bundleID: String
    let name: String
}

/// Everything the screen shows, read at one moment.
struct CaptureSnapshot: Equatable, Sendable {
    /// nil until the agent has written its settings file.
    var config: MinniConfig?
    /// Set when the settings file exists but could not be read.
    var configProblem: String?
    var lastCaptured: [String: Int64] = [:]
    /// Apps the agent has stored activity for, used to find apps waiting for a choice.
    var seenApps: [SeenApp] = []
    /// Set when the store could not be read, so times and waiting apps are missing.
    var storeProblem: String?

    var perAppChoicesStarted: Bool { config?.appDecisions != nil }
    var blockedSites: [String] { config?.excludedDomains ?? [] }

    private var gate: CaptureGate? { config.map(CaptureGate.init(config:)) }

    private func isBlocked(_ row: AppsListRow) -> Bool {
        switch gate?.checkApp(AppIdentity(bundleID: row.bundleID, name: row.name)) {
        case .app, .personalAreasApp: true
        default: false
        }
    }

    /// Decided apps split into those that can be changed and those a rule blocks outright.
    func decidedApps(search: String = "") -> (choosable: [AppsListRow], blocked: [AppsListRow]) {
        guard let config else { return ([], []) }
        let rows = AppsList.rows(config, lastCaptured: lastCaptured, search: search)
        return (rows.filter { !isBlocked($0) }, rows.filter(isBlocked))
    }

    /// Apps with stored activity that have no choice and are not blocked.
    func waitingApps(search: String = "") -> [SeenApp] {
        guard let gate, perAppChoicesStarted else { return [] }
        let term = search.trimmedOfSpaces
        return seenApps
            .filter { gate.checkApp(AppIdentity(bundleID: $0.bundleID, name: $0.name)) == .consentPending }
            .filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) || $0.bundleID.localizedCaseInsensitiveContains(term) }
            .sorted { ($0.name.localizedLowercase, $0.bundleID) < ($1.name.localizedLowercase, $1.bundleID) }
    }

    /// Names shown as always blocked: the fixed list, then any other decided app a rule blocks.
    func alwaysBlockedNames() -> [String] {
        var names = AppsList.lockedNames
        for row in decidedApps().blocked where !names.contains(where: { $0.caseInsensitiveCompare(row.name) == .orderedSame }) {
            names.append(row.name)
        }
        return names
    }
}

/// What the Apps section lists for one search, worked out once, off the main thread, and not while drawing. A class,
/// so that a redraw does not compare hundreds of apps.
final class CaptureAppLists: Sendable {
    /// Apps with a choice that can be changed.
    let decided: [AppsListRow]
    let waiting: [SeenApp]
    let alwaysBlocked: [String]
    let search: String

    init(_ snapshot: CaptureSnapshot, reset: [SeenApp], search: String) {
        self.search = search
        decided = snapshot.decidedApps(search: search).choosable
        waiting = Self.waiting(snapshot, reset: reset, search: search)
        alwaysBlocked = snapshot.alwaysBlockedNames()
    }

    /// Apps waiting for a choice: those with stored activity, then any reset since launch that have none.
    static func waiting(_ snapshot: CaptureSnapshot, reset: [SeenApp], search: String) -> [SeenApp] {
        var apps = snapshot.waitingApps(search: search)
        let term = search.trimmedOfSpaces
        for reset in reset where !apps.contains(where: { $0.bundleID.caseInsensitiveCompare(reset.bundleID) == .orderedSame }) {
            guard snapshot.config?.appDecision(bundleID: reset.bundleID) == nil,
                  term.isEmpty || reset.name.localizedCaseInsensitiveContains(term) || reset.bundleID.localizedCaseInsensitiveContains(term) else { continue }
            apps.append(reset)
        }
        return apps
    }
}

/// All reading and writing of the capture agent's settings and store for the
/// Capture screen. It takes the data directory as a parameter so tests never
/// touch the real one.
///
/// Settings go to the agent's own `config.json` through the core library's `updateConfig`. The agent
/// reads that file at every capture, so a change here applies at its next capture.
struct CaptureSettings: Sendable {
    typealias StoreOpener = @Sendable (URL) throws -> any CaptureStoreAccess
    /// What the store says about the apps it holds activity for.
    struct StoreView: Sendable {
        var lastCaptured: [String: Int64] = [:]
        var seenApps: [SeenApp] = []
    }
    typealias StoreViewReader = @Sendable (URL) throws -> StoreView

    /// Reads through the core library's read-only open. No store yet means nothing stored.
    static let readStoreView: StoreViewReader = { directory in
        do {
            return try EventStore.reading(directory: directory) { store in
                StoreView(lastCaptured: try store.lastCapturedByApp(),
                          seenApps: try store.capturedApps().map { SeenApp(bundleID: $0.bundleID, name: $0.name) })
            }
        } catch CaptureReadError.storeMissing {
            return StoreView()
        }
    }

    let directory: URL
    private let openStore: StoreOpener
    private let viewStore: StoreViewReader
    /// Nil for the one of the account, which is looked up when it is needed: that can wait on the directory service.
    private let realDirectory: URL?
    private let latched: Bool
    private let readStored: @Sendable (URL) -> any StoredActivityReading
    /// How the settings file is changed. The core library's `updateConfig`; tests stand in for a writer
    /// that is refused.
    typealias ConfigUpdater = @Sendable (URL, (inout MinniConfig) throws -> Void) throws -> MinniConfig
    private let updater: ConfigUpdater
    /// The core's holder for changes that are not saved yet. Shared by every copy of these settings.
    let writer: CoreSettingsWriter

    /// `realDirectory` and `latched` exist so tests can stand in for the real directory; the app
    /// uses the defaults.
    init(directory: URL = DataDirectory.url(),
         openStore: @escaping StoreOpener = { try EventStore(directory: $0) },
         viewStore: @escaping StoreViewReader = CaptureSettings.readStoreView,
         realDirectory: URL? = nil,
         latched: Bool = CaptureLatch.isOn,
         readStored: @escaping @Sendable (URL) -> any StoredActivityReading = { StoredActivityReader(directory: $0) },
         updater: @escaping ConfigUpdater = { try DataDirectory.updateConfig(at: $0, $1) },
         unsavedStore: UnsavedChangeStore = DefaultsUnsavedStore(),
         retryDelay: TimeInterval = 1) {
        self.updater = updater
        writer = CoreSettingsWriter(directory: directory, store: unsavedStore, retryDelay: retryDelay)
        self.directory = directory
        self.openStore = openStore
        self.viewStore = viewStore
        self.realDirectory = realDirectory
        self.latched = latched
        self.readStored = readStored
    }

    /// True while the latch is on and `directory` is the real one. Reading still works; every
    /// write and Forget throws `CaptureSettingsError.viewOnly` before it touches anything.
    var isViewOnly: Bool {
        OffMain.expect()
        return latched && CaptureLatch.isSameDirectory(directory, realDirectory ?? CaptureLatch.realDirectory)
    }

    private func requireWritable() throws {
        OffMain.expect()
        if isViewOnly { throw CaptureSettingsError.viewOnly }
        if CaptureLatch.hasLinkedFile(in: directory) { throw CaptureSettingsError.linkedFile }
    }

    var configURL: URL { directory.appendingPathComponent("config.json") }

    // MARK: Reading

    /// Reads the settings and, if `includeStore`, what the store knows.
    /// Creates nothing: a missing settings file gives an empty snapshot.
    func load(includeStore: Bool = true) -> CaptureSnapshot {
        OffMain.expect()
        var snapshot = CaptureSnapshot()
        do { snapshot.config = try DataDirectory.readConfig(at: directory) }
        catch { snapshot.configProblem = CaptureErrorText.settingsProblem(for: error); return snapshot }
        // A store with no settings file beside it: the file went missing, which is not the same as never having run.
        if snapshot.config == nil, FileManager.default.fileExists(atPath: directory.appendingPathComponent(CaptureLatch.storeFile).path) {
            snapshot.configProblem = CaptureErrorText.settingsMissing
            return snapshot
        }
        // Choices not started means the agent has not stored a thing under them yet.
        guard includeStore, snapshot.perAppChoicesStarted else { return snapshot }
        do {
            let view = try viewStore(directory)
            snapshot.lastCaptured = view.lastCaptured
            snapshot.seenApps = view.seenApps
        } catch {
            snapshot.storeProblem = CaptureErrorText.message(for: error, action: "read store", fallback: CaptureErrorText.storeUnreadable)
        }
        return snapshot
    }

    /// Store only the identity of the injected directory, never an app, site
    /// or time range. An interrupted cleanup must not run on a different store.
    func captureIdentity() throws -> Data {
        OffMain.expect()
        guard !CaptureLatch.isSameDirectory(directory, CaptureLatch.realDirectory) else { throw CaptureSettingsError.viewOnly }
        try requireWritable()
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let volume = attributes[.systemNumber] as? NSNumber, let folder = attributes[.systemFileNumber] as? NSNumber
        else { throw CaptureSettingsError.linkedFile }
        return Data("\(volume)/\(folder)".utf8)
    }

    func markCleanup(at marker: URL) throws {
        OffMain.expect()
        let identity = try captureIdentity()
        if FileManager.default.fileExists(atPath: marker.path) {
            guard try Data(contentsOf: marker) == identity else { throw CaptureSettingsError.linkedFile }
        } else {
            try identity.write(to: marker, options: .atomic)
        }
    }

    /// Nil if the clean-up that is due belongs to this folder. Throws if that cannot be told.
    func detachedCleanup(_ due: Data?) throws -> Data? {
        OffMain.expect()
        guard let original = due else { throw CaptureSettingsError.linkedFile }
        let parts = String(decoding: original, as: UTF8.self).split(separator: "/")
        guard parts.count == 2, parts.allSatisfy({ UInt64($0) != nil }) else { throw CaptureSettingsError.linkedFile }
        do { return try captureIdentity() == original ? nil : original }
        catch CocoaError.fileReadNoSuchFile { return original }
        catch CocoaError.fileNoSuchFile { return original }
    }

    func finishCleanup(at marker: URL, whenRemoved: @escaping @Sendable (Int) -> Void = { _ in }) throws {
        OffMain.expect()
        guard try Data(contentsOf: marker) == captureIdentity() else { throw CaptureSettingsError.linkedFile }
        try withStore { store in try store.tellingWhenRemoved(whenRemoved) { try store.finishForget(waiting: true) } }
    }

    /// The items are gone and only their text is left to clear. Leaves it to the capture agent if that is at it.
    func finishClearing(in identity: Data?) throws {
        OffMain.expect()
        guard try captureIdentity() == identity else { throw CaptureSettingsError.linkedFile }
        try withStore { try $0.finishForget(waiting: false) }
    }

    func clearCleanup(at marker: URL) throws {
        OffMain.expect()
        guard try Data(contentsOf: marker) == captureIdentity() else { throw CaptureSettingsError.linkedFile }
        try FileManager.default.removeItem(at: marker)
    }

    // MARK: Changes through the core's holder

    /// Checks that a choice may be made, the way `setDecision` does, without making it. Refuses locked and
    /// excluded apps, and a folder whose settings have not started per-app choices.
    func checkDecision(bundleID: String, name: String) throws {
        try requireWritable()
        guard let config = try DataDirectory.readConfig(at: directory), config.appDecisions != nil else { throw CaptureSettingsError.notStarted }
        let shown = name.isEmpty ? bundleID : name
        let app = AppIdentity(bundleID: bundleID, name: name)
        if CaptureGate.fixedFloor(app) != nil { throw CaptureSettingsError.locked(shown) }
        if CaptureGate(config: config).checkApp(app) == .app { throw CaptureSettingsError.excluded(shown) }
    }

    /// Checks that a site can be added, without adding it.
    func checkBlockedSite(_ stored: String) throws {
        try requireWritable()
        guard let config = try DataDirectory.readConfig(at: directory) else { throw CaptureSettingsError.notStarted }
        if config.excludedDomains.contains(where: { Self.bareDomain($0) == Self.bareDomain(stored) }) { throw CaptureSettingsError.alreadyBlocked(stored) }
    }

    /// Hands a change to the core's holder, which saves it in the background and keeps trying until the
    /// file holds it. Returns at once, with the writer's number for it.
    @discardableResult
    func submit(_ change: SettingsChange, saved: @escaping @Sendable () -> Void) throws -> Int {
        try requireWritable()
        guard FileManager.default.fileExists(atPath: configURL.path) else { throw CaptureSettingsError.notStarted }
        return writer.submit(change, saved: saved)
    }

    // MARK: App choices

    /// Records a choice with the "settings" source. Refuses locked and excluded apps.
    func setDecision(bundleID: String, name: String, _ consent: AppConsent) throws {
        try update { config in
            guard config.appDecisions != nil else { throw CaptureSettingsError.notStarted }
            let shown = name.isEmpty ? bundleID : name
            let app = AppIdentity(bundleID: bundleID, name: name)
            if CaptureGate.fixedFloor(app) != nil { throw CaptureSettingsError.locked(shown) }
            if CaptureGate(config: config).checkApp(app) == .app { throw CaptureSettingsError.excluded(shown) }
            config.setDecision(bundleID: bundleID, name: name, consent, source: .settings, now: Clock.milliseconds())
        }
    }

    /// Removes a choice so the agent asks again.
    func resetDecision(bundleID: String) throws {
        try update { config in
            guard config.appDecisions != nil else { throw CaptureSettingsError.notStarted }
            config.resetDecision(bundleID: bundleID)
        }
    }

    // MARK: Blocked sites

    private static func bareDomain(_ entry: String) -> String {
        let lower = entry.lowercased()
        return lower.hasPrefix("*.") ? String(lower.dropFirst(2)) : lower
    }

    /// Adds a site and returns the form that was stored.
    @discardableResult
    func addBlockedSite(_ input: String) throws -> String {
        let site = try SiteRules.check(input).stored
        try update { config in
            // The gate treats "example.com" and "*.example.com" alike, so they count as one.
            if config.excludedDomains.contains(where: { Self.bareDomain($0) == Self.bareDomain(site) }) {
                throw CaptureSettingsError.alreadyBlocked(site)
            }
            config.excludedDomains.append(site)
        }
        return site
    }

    /// Puts a removed site back exactly as it was stored, if it is not already there.
    func restoreBlockedSite(_ site: String) throws {
        try update { config in
            if !config.excludedDomains.contains(where: { Self.bareDomain($0) == Self.bareDomain(site) }) {
                config.excludedDomains.append(site)
            }
        }
    }

    func removeBlockedSite(_ site: String) throws {
        try update { config in
            config.excludedDomains.removeAll { $0.caseInsensitiveCompare(site) == .orderedSame }
        }
    }

    // MARK: Forget

    /// How many stored items a request matches right now. nil when the store cannot be read.
    func matchCount(_ request: ForgetRequest) -> Int? {
        OffMain.expect()
        do { return try readStored(directory).count(request) }
        catch StoredActivityError.noStore { return 0 }
        catch { return nil }
    }

    /// The sites with stored activity, newest first. Empty when nothing is stored; throws when the store
    /// cannot be read.
    func storedSites() throws -> [String] {
        OffMain.expect()
        do { return try readStored(directory).sites() }
        catch StoredActivityError.noStore { return [] }
    }

    /// The coordinator may lack a count if removed items are still being cleared.
    struct ForgetResult: Equatable, Sendable {
        let removed: Int?
        var pendingErasure = false
        var problem: String?
    }

    /// Removes stored activity through the store's own forget functions. Imported history is kept,
    /// as with the agent's own Forget. An app is named by bundle identifier.
    /// `whenRemoved` gets the number as soon as the items are gone. Returns when their text is cleared from the disk too.
    @discardableResult
    func forget(_ request: ForgetRequest, whenRemoved: @escaping @Sendable (Int) -> Void = { _ in }) throws -> ForgetResult {
        try requireWritable()
        try request.check()
        let removed = try withStore { store in
            try store.tellingWhenRemoved(whenRemoved) {
                switch request.target {
                case .everything:
                    try store.forgetRange(start: request.start, end: request.end, allSources: false)
                case .app(let value):
                    try store.forgetApp(value, allSources: false, start: request.start, end: request.end)
                case .site(let domain):
                    try store.forgetDomain(domain, allSources: false, start: request.start, end: request.end)
                }
            }
        }
        return ForgetResult(removed: removed)
    }

    // MARK: Writing

    /// Reads the settings, applies `change`, and writes them back. Fails without writing
    /// when the file is missing or unreadable, or when `change` throws.
    /// Applies `change` to the latest settings through the core library, which takes turns with every
    /// other writer, keeps keys it does not know, and adds no key the file lacks. `change` may run more
    /// than once and should set only what it means to. Calls from here are made one after another by the
    /// model's queue, because the core's turns are not in order of arrival.
    @discardableResult
    func update(_ change: (inout MinniConfig) throws -> Void) throws -> MinniConfig {
        try requireWritable()
        do {
            return try updater(directory, change)
        } catch MinniError.invalid(let reason) where reason.contains("no settings") {
            throw CaptureSettingsError.notStarted
        }
    }

    // MARK: Store access

    /// Opens the store only for as long as `work` runs. An open store holds a lease that
    /// blocks a snapshot restore. A capture writing at that moment can make the open fail
    /// with "busy", so a few quick tries are made.
    private func withStore<T>(_ work: (any CaptureStoreAccess) throws -> T) throws -> T {
        var lastError: Error?
        for attempt in 0..<4 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.15) }
            do { return try work(try openStore(directory)) }
            catch let error as MinniError {
                // Only an open that lost a race is worth repeating; a forget that failed is reported.
                lastError = error
                if case .database(let detail) = error, detail.localizedCaseInsensitiveContains("locked") || detail.localizedCaseInsensitiveContains("busy") { continue }
                throw error
            }
        }
        throw lastError ?? CaptureSettingsError.notStarted
    }
}

extension String {
    /// Spelled out by hand: the shell tests' colour check is a plain text match and trips on the system set's name.
    var trimmedOfSpaces: String { trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")) }
}

/// The unsaved changes of a test run, kept in a file in the test run's own folder instead of the app's
/// preferences, so that a test run leaves nothing behind outside its folder. One list per data folder.
struct FileUnsavedStore: UnsavedChangeStore {
    let file: URL

    init(folder: URL) { file = folder.appendingPathComponent("unsaved-settings-changes.json") }

    private func read() -> [String: [SettingsChange]] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: [SettingsChange]].self, from: $0) } ?? [:]
    }

    func load(directory: URL) -> [SettingsChange] { read()[directory.standardizedFileURL.path] ?? [] }

    func save(_ changes: [SettingsChange], directory: URL) {
        var all = read()
        all[directory.standardizedFileURL.path] = changes.isEmpty ? nil : changes
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
    }
}
