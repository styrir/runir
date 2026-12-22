import Foundation
import MinniCore
import RunirSources

/// Where changes that are not saved yet are kept, so they outlive a relaunch of the companion.
protocol UnsavedChangeStore: Sendable {
    func load(directory: URL) -> [SettingsChange]
    func save(_ changes: [SettingsChange], directory: URL)
}

/// Remembered in the app's own preferences, one list per data folder.
struct DefaultsUnsavedStore: UnsavedChangeStore {
    private func key(_ directory: URL) -> String { "unsavedSettingsChanges:" + directory.standardizedFileURL.path }

    func load(directory: URL) -> [SettingsChange] {
        UserDefaults.standard.data(forKey: key(directory)).flatMap { try? JSONDecoder().decode([SettingsChange].self, from: $0) } ?? []
    }

    func save(_ changes: [SettingsChange], directory: URL) {
        if changes.isEmpty { UserDefaults.standard.removeObject(forKey: key(directory)) }
        else if let data = try? JSONEncoder().encode(changes) { UserDefaults.standard.set(data, forKey: key(directory)) }
    }
}

/// Kept in memory; for tests.
final class MemoryUnsavedStore: UnsavedChangeStore, @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [String: [SettingsChange]] = [:]
    func load(directory: URL) -> [SettingsChange] { lock.withLock { changes[directory.path] ?? [] } }
    func save(_ list: [SettingsChange], directory: URL) { lock.withLock { changes[directory.path] = list } }
}

/// The companion's changes to the settings go through the core library's `AgentSettings`, the same
/// holder the capture agent uses for its own choices. It saves in the background and tries again until
/// the file holds the change, applies an Allow only once it is saved and a later Don't allow over an
/// earlier Allow, and hands the list of what is still unsaved to `remember`, so a relaunch carries on.
///
/// One difference from the agent: this holder lives in the companion's process. A "Don't allow" held in
/// memory here does not stop the agent's capture, which reads the file. So until the file holds it,
/// the screen says capture continues.
final class CoreSettingsWriter: @unchecked Sendable {
    let directory: URL
    private let store: UnsavedChangeStore
    private let retryDelay: TimeInterval
    private let lock = NSLock()
    private var holder: AgentSettings?
    private var onUpdate: @Sendable () -> Void = {}
    private var submitted = 0

    init(directory: URL, store: UnsavedChangeStore, retryDelay: TimeInterval) {
        self.directory = directory
        self.store = store
        self.retryDelay = retryDelay
    }

    /// What was not saved when the companion last quit.
    func restored() -> [SettingsChange] {
        OffMain.expect()
        return store.load(directory: directory)
    }

    /// How saving stands, for the screen, which asks for nothing itself: a save holds these locks while it writes.
    struct State: Sendable {
        let hasUnsavedChanges: Bool
        let isFailing: Bool
        /// The changes up to this number had been handed over. Nothing is said about later ones.
        let submitted: Int
    }

    private var state: State {
        // The number first: a change is counted once the holder has it.
        let count = lock.withLock { submitted }
        return State(hasUnsavedChanges: hasUnsavedChanges, isFailing: isFailing, submitted: count)
    }

    /// Called on a background thread after a save, and after the first failure of a run of failures.
    func setOnUpdate(_ handler: @escaping @Sendable (State) -> Void) {
        let update: @Sendable () -> Void = { [weak self] in if let self { handler(self.state) } }
        lock.withLock { onUpdate = update }
        lock.withLock { holder }?.onUpdate = update
    }

    /// True while something is waiting to be saved.
    var hasUnsavedChanges: Bool {
        OffMain.expect()
        return lock.withLock { holder }?.hasUnsavedChanges ?? !restored().isEmpty
    }

    /// True after a failed try and before the next success.
    var isFailing: Bool {
        OffMain.expect()
        return lock.withLock { holder }?.problem != nil
    }

    /// Hands a change over; returns at once, with its number. `saved` runs on a background thread when it is in the file.
    @discardableResult func submit(_ change: SettingsChange, saved: @escaping @Sendable () -> Void) -> Int {
        OffMain.expect()
        holderCreatingIfNeeded().change(change, saved: saved)
        return lock.withLock { submitted += 1; return submitted }
    }

    /// Starts saving what was left unsaved last time, if the settings file is there to save it into.
    func resume() {
        guard !restored().isEmpty, FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path) else { return }
        _ = holderCreatingIfNeeded()
    }

    private func holderCreatingIfNeeded() -> AgentSettings {
        lock.withLock {
            if let holder { return holder }
            // The file must be there: saving would otherwise create a default one in a folder that has none.
            let unsaved = FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path) ? store.load(directory: directory) : []
            let directory = directory, store = store
            let created = AgentSettings(directory: directory, unsaved: unsaved, retryDelay: retryDelay) { changes in
                store.save(changes, directory: directory)
            }
            created.onUpdate = onUpdate
            holder = created
            return created
        }
    }
}
