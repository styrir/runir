import Darwin
import CSQLite
import Foundation
import os

/// A timed-out filesystem call can finish later. It owns its input snapshot
/// and can never publish changes to the store. Bound outstanding workers too.
private final class ProbeResult<T: Sendable>: @unchecked Sendable {
    var value: T?
    let ready = DispatchSemaphore(value: 0)
    let until: DispatchTime

    init(until: DispatchTime) { self.until = until }

    func wait() -> T? {
        guard ready.wait(timeout: until) == .success else { return nil }
        return value
    }
}

enum ProbeDeadline {
    // A retry must not start another thread for a path still stuck in the
    // kernel. Allow concurrent readers until a probe actually times out.
    // ponytail: multiple stalled volumes can still exhaust 64 threads.
    // Isolate probes in a helper process if they must be forcibly stopped.
    private typealias Probe = (path: String?, until: DispatchTime, volume: String)
    private static let running = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Probe]())

    // Read the kernel's mount table without asking an unresponsive drive
    // for its status. Match the deepest mount on a component boundary.
    private static func mountPoints() -> [String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var entries = Array(repeating: statfs(), count: Int(count))
        let size = Int32(entries.count * MemoryLayout<statfs>.stride)
        let read = getfsstat(&entries, size, MNT_NOWAIT)
        guard read > 0 else { return [] }
        return entries.prefix(Int(read)).map { entry in
            withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }.sorted { $0.count > $1.count }
    }
    /// How long a look at a checkout may take is measured on the clock, so a Mac that is busy enough makes
    /// a healthy one look stalled. The tests give every limit more time, once, before the first look.
    nonisolated(unsafe) static var patience: Double = 1
    static func after(_ seconds: Double) -> DispatchTime { .now() + seconds * patience }
    static func run<T: Sendable>(path: String? = nil, until: DispatchTime, _ work: @escaping @Sendable () -> T) -> T? {
        start(path: path, mounts: mountPoints(), until: until, work)?.wait()
    }

    private static func start<T: Sendable>(path: String?, mounts: [String], until: DispatchTime, _ work: @escaping @Sendable () -> T) -> ProbeResult<T>? {
        let now = DispatchTime.now()
        guard now < until else { return nil }
        let result = ProbeResult<T>(until: until)
        let id = ObjectIdentifier(result)
        let volume = path.flatMap { p in mounts.first { p == $0 || p.hasPrefix($0 + "/") } } ?? "/"
        let admitted = running.withLock { active in
            guard active.count < 64 else { return false }
            if let path {
                let stalled = active.values.filter { $0.until <= now }
                if stalled.contains(where: { $0.path == path }) { return false }
                if stalled.filter({ $0.volume == volume }).count >= 32 { return false }
            }
            active[id] = (path, until, volume)
            return true
        }
        guard admitted else { return nil }
        Thread.detachNewThread {
            result.value = work()
            running.withLock { $0[id] = nil }
            result.ready.signal()
        }
        return result
    }

    static func check<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], path: KeyPath<Input, String>, until: DispatchTime, perFolder: () -> DispatchTime,
        considered: (Input) -> Void = { _ in },
        _ work: @escaping @Sendable (Input) -> Output
    ) throws -> [(Input, Output?)] {
        var results: [(Input, Output?)] = []
        let mounts = mountPoints()
        var stalled: [String] = []
        var deferred: [String] = []
        for offset in stride(from: 0, to: inputs.count, by: 8) {
            try Task.checkCancellation()
            let batch = inputs[offset..<min(offset + 8, inputs.count)].map { input -> (Input, ProbeResult<Output>?) in
                let folder = input[keyPath: path]
                let deadline = min(until, perFolder())
                guard DispatchTime.now() < deadline else { return (input, nil) }
                considered(input)
                if deferred.contains(where: { folder.hasPrefix($0) }) { return (input, nil) }
                let probe = start(path: folder, mounts: mounts, until: deadline) { work(input) }
                return (input, probe)
            }
            for (input, probe) in batch {
                let value = probe?.wait()
                results.append((input, value))
                guard value == nil else { stalled.removeAll(); continue }
                let folder = input[keyPath: path]
                guard !deferred.contains(where: { folder.hasPrefix($0) }) else { continue }
                stalled.append(folder)
                // Two batches failed in a row. Defer only their common
                // subtree for this pass, including on the startup volume.
                if stalled.count == 16 {
                    var parent = parentOf(folder)
                    while parent != "/", !stalled.allSatisfy({ $0.hasPrefix(parent + "/") }) { parent = parentOf(parent) }
                    if parent != "/", !mounts.contains(where: { $0.hasPrefix(parent + "/") }) {
                        deferred.append(parent + "/")
                    }
                    stalled.removeAll()
                }
            }
        }
        return results
    }
}

/// Resolve a batch off the UI thread. Inspect every checkout before making
/// inferences, and never use an inference as evidence for another decision.
public final class ProjectResolver {
    public enum Rule: String, Codable, Sendable {
        case git, listedWorktree, sameRemote, uniqueBranch, insideRepository, worktreeParent, sibling
        case previousCheckout, other, unattributed, predatesCheckout, owner, shallow

        public var confidence: Double {
            switch self {
            case .git, .listedWorktree, .owner: 1
            case .predatesCheckout: 0.6
            case .sameRemote, .uniqueBranch, .shallow: 0.9
            case .insideRepository: 0.85
            case .previousCheckout: 0.8
            case .worktreeParent: 0.7
            case .sibling: 0.5
            case .other, .unattributed: 0
            }
        }
    }

    public struct Resolution: Equatable, Sendable {
        public let project: Project
        public let rule: Rule
        public var confidence: Double { rule.confidence }
        public var attribution: ProjectAttribution {
            ProjectAttribution(projectID: project.id, confidence: confidence, rule: rule)
        }
    }

    private struct Sighting: Codable, Equatable {
        let id: String
        let rule: Rule
        var pointer: String?
        var root: String?
        var tree: String?
    }

    private struct Binding: Codable, Equatable {
        let key: String
        let root: String?
        let tree: String?
        let parent: String?
        var project: String?
    }

    private struct History: Codable, Equatable {
        var repos: [String: GitRepository] = [:]
        var seen: [String: Sighting] = [:]
        var parents: [String: Set<String>] = [:]
        var cursor: String?
        var folderCursor: String?
        var displacedDirectories: [String: String] = [:]
        var bindings: [String: Binding] = [:]
        var suppressed: Set<String> = []
        var hints: [String: Set<String>] = [:]
        var latest: [String: Int64] = [:]
        var generation: String?
    }

    private let store: ActivityStore?
    private var history = History()
    private struct Identity {
        let directory: String
        let clone: String?
        let project: String
    }
    private var identities: [String: Identity] = [:]
    private var observed: [String: Identity] = [:]
    private var corrections: [String: String] = [:]
    private static let unattributed = Resolution(project: Project(id: "unattributed", name: "Unattributed"), rule: .unattributed)
    private static let other = Resolution(project: Project(id: "other", name: "Other"), rule: .other)

    public init(store: ActivityStore? = nil) throws {
        self.store = store
    }

    /// Captured while resolving, so aliases and removed descendants do not
    /// require filesystem access in the Forget transaction.
    static func forget(_ db: SQLiteConnection, removed: [String?]) throws {
        guard !removed.isEmpty else { return }
        var cache = decode(try stored(db))
        let surviving = try db.query("SELECT DISTINCT working_folder FROM records") { $0.text(0) }
        let forgotten = Set(removed.compactMap { $0 }).subtracting(surviving.compactMap { $0 })
        let retired = forgotten.compactMap { cache.bindings.removeValue(forKey: projectDigest($0)) }
        for path in forgotten {
            let key = projectDigest(path)
            try db.run("DELETE FROM project_assignments WHERE folder_key=?", [.text(key)])
            cache.latest[key] = nil
        }
        let referenced = """
            EXISTS (SELECT 1 FROM records WHERE project_id=projects.id)
            OR EXISTS (SELECT 1 FROM project_assignments WHERE project_id=projects.id)
            """
        try db.run("DELETE FROM projects WHERE automatic=1 AND NOT (\(referenced))")
        let projects = try db.query("SELECT id, root_folder FROM projects WHERE \(referenced)") {
            ($0.text(0)!, $0.text(1))
        }

        // A retargeted link has only its newest binding. Sweep from the
        // surviving bindings so the original target cannot escape erasure.
        let remaining = cache.bindings.values
        let keys = Set(remaining.map(\.key))
        let roots = Set(remaining.compactMap(\.root)).union(projects.compactMap { $0.1.map(projectDigest) })
        var trees = Set(retired.compactMap(\.tree))
        for (key, sighting) in cache.seen where !keys.contains(key) {
            if let tree = sighting.tree { trees.insert(tree) }
        }
        trees.subtract(remaining.compactMap(\.tree))
        var parents = Set(retired.compactMap(\.parent))
        cache.cursor = nil
        cache.folderCursor = nil
        cache.seen = cache.seen.filter { keys.contains($0.key) }
        cache.hints = cache.hints.filter { keys.contains($0.key) }
        try db.run("DELETE FROM repository_identities WHERE root_key NOT IN (SELECT value FROM json_each(?))",
                   [ActivityStore.json(Array(roots))])
        for (root, var repo) in cache.repos {
            for (key, entry) in repo.registrations where trees.contains(key) {
                cache.suppressed.insert(entry.id)
                parents.insert(entry.parent)
                repo.registrations[key] = nil
            }
            repo.branches = []
            repo.defaults = []
            repo.branchStamp = nil
            cache.repos[root] = roots.contains(projectDigest(root)) ? repo : nil
        }
        let retained = Set(projects.map(\.0)).union(cache.repos.values.map(\.id))
        let directories = Set(cache.repos.values.map(\.directoryID))
        for (root, repo) in cache.repos {
            if let source = repo.shallowSource, !directories.contains(source) { cache.repos[root]?.shallowSource = nil }
        }
        cache.displacedDirectories = cache.displacedDirectories.filter { retained.contains($0.value) }
        parents.subtract(remaining.compactMap(\.parent))
        for (parent, ids) in cache.parents {
            let keep = ids.intersection(retained)
            cache.parents[parent] = keep.isEmpty || parents.contains(parent) ? nil : keep
        }
        // Even an initially empty store must reject probes begun before Forget.
        cache.generation = UUID().uuidString
        try db.run("INSERT OR REPLACE INTO project_evidence VALUES(1,?)", [.text(try encode(cache))])
    }

    static func correct(_ project: Project?, folder: String, in store: ActivityStore) throws {
        guard !folder.isEmpty, !folder.contains("\0") else { throw ActivityStoreError.invalidAttribution("missing folder") }
        try store.locked {
            try store.database.transaction {
                var cache = decode(try stored(store.database))
                let key = projectDigest(folder)
                if let project {
                    try store.save(project)
                    try store.database.run("INSERT OR REPLACE INTO project_assignments VALUES(?,?)", [.text(key), .text(project.id)])
                } else {
                    try store.database.run("DELETE FROM project_assignments WHERE folder_key=?", [.text(key)])
                }
                // Reject any in-flight automatic decisions made before this edit.
                cache.generation = UUID().uuidString
                let assignment = project.map { Resolution(project: $0, rule: .owner).attribution }
                try store.attribute(assignment, toWorkingFolder: folder)
                try store.database.run("INSERT OR REPLACE INTO project_evidence VALUES(1,?)", [.text(try encode(cache))])
            }
        }
    }

    private struct Row {
        let id: String
        let folder: String
        let branch: String?
        let start: Int64
        let oldID: String?
        let rule: String?
    }

    private var created: [String: Int64] = [:]

    private static func decode(_ text: String?) -> History {
        guard let text, let value = try? JSONDecoder().decode(History.self, from: Data(text.utf8)) else { return History() }
        return value
    }

    private static func encode(_ value: History) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private static func stored(_ db: SQLiteConnection) throws -> String? {
        try db.query("SELECT evidence FROM project_evidence WHERE id=1") { $0.text(0) }.first ?? nil
    }

    private func loadDecisions(_ db: SQLiteConnection) throws {
        corrections = Dictionary(uniqueKeysWithValues: try db.query("SELECT folder_key, project_id FROM project_assignments") {
            ($0.text(0)!, $0.text(1)!)
        })
        identities = Dictionary(uniqueKeysWithValues: try db.query("""
            SELECT root_key, directory_id, clone_key, project_id FROM repository_identities
            """) {
            ($0.text(0)!, Identity(directory: $0.text(1)!, clone: $0.text(2), project: $0.text(3)!))
        })
    }

    private enum Conflict: Error { case staleRecord }

    // A binding describes the records it moved. Commit the observations,
    // identities and guarded updates together, or roll all of them back.
    private func publish(_ text: String?, replacing old: String?, in store: ActivityStore,
                         writes: [(Row, Resolution)] = []) throws -> Bool {
        guard text != old || !writes.isEmpty else { return true }
        return try store.locked {
            let db = store.database
            return try db.transaction {
                guard try Self.stored(db) == old else { return false }
                var projects = Set<String>()
                for (row, next) in writes {
                    try Task.checkCancellation()
                    let attribution = next.attribution
                    if projects.insert(next.project.id).inserted {
                        try store.save(next.project, automatic: true)
                    }
                    let count = try db.run("""
                        UPDATE records SET project_id=?,project_confidence=?,project_rule=?
                        WHERE id=? AND working_folder=? AND start_ms=? AND branch IS ?
                          AND project_id IS ? AND project_rule IS ?
                        """, [.text(attribution.projectID), .real(attribution.confidence),
                              .text(attribution.rule?.rawValue), .text(row.id), .text(row.folder),
                              .integer(row.start), .text(row.branch), .text(row.oldID), .text(row.rule)])
                    guard count == 1 else { throw Conflict.staleRecord }
                }
                for key in observed.keys.sorted() {
                    guard let identity = observed[key] else { continue }
                    try db.run("INSERT OR REPLACE INTO repository_identities VALUES(?,?,?,?)", [
                        .text(key), .text(identity.directory), .text(identity.clone), .text(identity.project)
                    ])
                }
                if text != old { try db.run("INSERT OR REPLACE INTO project_evidence VALUES(1,?)", [.text(text)]) }
                try Task.checkCancellation()
                return true
            }
        }
    }

    private static let pendingScope = "(project_id IS NULL OR project_confidence < 1) AND (project_id IS NULL OR project_rule IS NOT NULL)"

    private static func rows(_ db: SQLiteConnection, folders: Set<String>, pendingThrough: Int64? = nil) throws -> [Row] {
        guard !folders.isEmpty else { return [] }
        var scope = "project_rule IN ('git','listedWorktree')"
        var values = [ActivityStore.json(Array(folders))]
        if let pendingThrough {
            scope = pendingScope + " AND row <= ?"
            values.append(.integer(pendingThrough))
        }
        return try db.query("""
            SELECT id, working_folder, branch, start_ms, project_id, project_rule
            FROM records WHERE working_folder IN (SELECT value FROM json_each(?)) AND \(scope) ORDER BY start_ms, id
            """, values) {
                Row(id: $0.text(0)!, folder: $0.text(1)!, branch: $0.text(2), start: $0.integer(3)!,
                    oldID: $0.text(4), rule: $0.text(5))
            }
    }

    /// Only the resolver's own evidence invalidates a probe. Capture can
    /// continue writing unrelated records throughout discovery and attribution.
    @discardableResult
    public static func attribute(in store: ActivityStore) throws -> [String: Resolution] {
        try attribute(in: store, recordsRead: { _ in })
    }

    /// Number of individual records read for each attempt, excluding folder summaries.
    @discardableResult
    package static func attribute(in store: ActivityStore, recordsRead: (Int) -> Void) throws -> [String: Resolution] {
        for _ in 0..<3 {
            var changed: [String: Resolution] = [:]
            let saved = try store.reading(stored)
            let old = decode(saved)
            // The stored decisions are the previous pass's answers. Check
            // them as a group before loading any individual activity.
            let inputs = try store.reading { db in
                try db.query("""
                    SELECT working_folder, branch, project_id, project_rule, max(start_ms), max(row)
                    FROM records WHERE working_folder <> '' AND \(pendingScope)
                    GROUP BY working_folder, branch, project_id, project_rule
                    """) {
                    (folder: $0.text(0)!, branch: $0.text(1), project: $0.text(2), rule: $0.text(3),
                     last: $0.integer(4)!, through: $0.integer(5)!)
                }
            }
            // Records added during discovery belong to the next pass.
            guard let through = inputs.map(\.through).max() else { return changed }
            let known = Dictionary(uniqueKeysWithValues: try store.projects().map { ($0.id, $0) })
            var hints: [String: Set<String>] = [:]
            var extra = Set<String>()
            var latest = old.latest
            var hashes: [String: String] = [:]
            var previousJoins: [String: Set<String>] = [:]
            for row in inputs {
                if hashes[row.folder] == nil { hashes[row.folder] = projectDigest(row.folder) }
                if let branch = row.branch { hints[row.folder, default: []].insert(branch) }
                else if hints[row.folder] == nil { hints[row.folder] = [] }
                // Older observations did not store the joined directory.
                // Recover it only from an unambiguous, still-bound assignment.
                if row.rule == Rule.sameRemote.rawValue, let project = row.project,
                   let binding = old.bindings[hashes[row.folder]!], binding.project == nil || binding.project == project,
                   let sighting = old.seen[binding.key], let root = sighting.root,
                   let copy = old.repos[root], copy.shallow, copy.id == sighting.id, copy.shallowSource == nil,
                   let target = known[project]?.rootFolder, let full = old.repos[target], full.id == project {
                    previousJoins[root, default: []].insert(full.directoryID)
                }
            }
            let worker = try ProjectResolver()
            worker.history = old
            for (root, sources) in previousJoins where sources.count == 1 {
                worker.history.repos[root]?.shallowSource = sources.first
            }
            try store.reading(worker.loadDecisions)
            let decisions = try worker.batch(Array(hints.keys), branches: hints, attributing: true)
            var revisit = Set<String>()
            for input in inputs {
                let folder = input.folder
                guard let next = decisions[folder], input.project == next.project.id,
                      known[next.project.id] == next.project, worker.corrections[hashes[folder]!] == nil else {
                    revisit.insert(folder)
                    continue
                }
                if input.rule == next.rule.rawValue { continue }
                if input.rule == Rule.predatesCheckout.rawValue, next.rule == .git,
                   let born = worker.created[folder], input.last < born { continue }
                revisit.insert(folder)
            }
            var pending = try store.reading { try rows($0, folders: revisit, pendingThrough: through) }
            for row in pending where row.start < (old.latest[hashes[row.folder]!] ?? Int64.min) {
                extra.insert(row.folder)
            }
            let representatives = worker.representatives
            // A better representative can change a formerly primary
            // checkout. Only revisit folders actually pointing at it.
            let redirected = Set(representatives.compactMap { root, target in
                root != target && known[old.repos[root]?.id ?? ""]?.rootFolder == root ? projectDigest(root) : nil
            })
            if !redirected.isEmpty {
                for (root, repo) in old.repos where redirected.contains(projectDigest(root)) {
                    extra.insert(root)
                    if let prior = known[repo.id]?.rootFolder { extra.insert(prior) }
                }
            }
            if !extra.isEmpty {
                pending += try store.reading { try rows($0, folders: extra) }
                pending.sort { ($0.start, $0.id) < ($1.start, $1.id) }
            }
            recordsRead(pending.count)
            var previous: [String: Resolution] = [:]
            var writes: [(Row, Resolution)] = []
            for row in pending {
                let hash = hashes[row.folder] ?? projectDigest(row.folder)
                var next = decisions[row.folder]
                if let id = row.oldID, let label = row.rule, let rule = Rule(rawValue: label),
                   let project = known[id] {
                    let prior = Resolution(project: project, rule: rule)
                    if rule == .git || rule == .listedWorktree {
                        previous[row.folder] = prior
                        if let root = project.rootFolder, worker.history.repos[root]?.id == id,
                           let target = representatives[root], target != root,
                           let repo = worker.history.repos[target] {
                            next = Resolution(project: repo.project, rule: .sameRemote)
                            // Redirected direct records can be outside the probed folders.
                            worker.history.bindings[hash]?.project = repo.id
                        } else { next = prior }
                    } else if rule == .previousCheckout {
                        next = prior
                    } else if rule == .shallow {
                        // The record itself identifies the original checkout.
                        // The previous pass may already have seen a replacement.
                        let occupant = worker.history.bindings[hash].flatMap { worker.history.seen[$0.key]?.id }
                        if occupant != id { next = prior }
                    } else if rule == .sameRemote, next?.project.id != project.id {
                        // Reconsider a grouped copy only while it is the same occupant.
                        let before = old.bindings[hash].flatMap { old.seen[$0.key]?.id }
                        let after = worker.history.bindings[hash].flatMap { worker.history.seen[$0.key]?.id }
                        let previousProject = old.bindings[hash]?.project ?? id
                        if before == nil || before != after || previousProject != id { next = prior }
                    }
                } else if let bound = old.latest[hash], row.start < bound, let prior = previous[row.folder] {
                    next = prior
                }
                if let id = worker.corrections[hash], let project = known[id] { next = Resolution(project: project, rule: .owner) }
                guard var result = next, result.rule != .unattributed else { continue }
                if row.rule != "git" && row.rule != "listedWorktree", result.rule == .git,
                   result.project.id == decisions[row.folder]?.project.id, let born = worker.created[row.folder], row.start < born {
                    result = Resolution(project: result.project, rule: .predatesCheckout)
                }
                if result.rule == .git || result.rule == .listedWorktree {
                    latest[hash] = max(latest[hash] ?? Int64.min, row.start)
                }
                if row.oldID != result.project.id || row.rule != result.rule.rawValue || known[result.project.id] != result.project {
                    writes.append((row, result))
                    changed[row.folder] = result
                }
            }
            worker.history.latest = latest
            let cache = worker.history == old ? saved : try encode(worker.history)
            do {
                if try worker.publish(cache, replacing: saved, in: store, writes: writes) { return changed }
            } catch Conflict.staleRecord { continue }
        }
        throw ActivityStoreError.database(code: SQLITE_BUSY)
    }

    public func resolve(_ folder: String?, branch: String? = nil) throws -> Resolution {
        guard let folder else { return Self.unattributed }
        let hints: [String: Set<String>] = branch.map { [folder: [$0]] } ?? [:]
        return try resolve([folder], branches: hints)[folder] ?? Self.other
    }

    public func resolve(_ folders: [String], branches: [String: Set<String>] = [:]) throws -> [String: Resolution] {
        guard let store else { return try batch(folders, branches: branches) }
        for _ in 0..<3 {
            let saved = try store.reading(Self.stored)
            history = Self.decode(saved)
            try store.reading(loadDecisions)
            let old = history
            var results = try batch(folders, branches: branches)
            if !corrections.isEmpty {
                let projects = Dictionary(uniqueKeysWithValues: try store.projects().map { ($0.id, $0) })
                for folder in folders {
                    if let id = corrections[projectDigest(folder)], let project = projects[id] {
                        results[folder] = Resolution(project: project, rule: .owner)
                    }
                }
            }
            if history == old { return results }
            if try publish(Self.encode(history), replacing: saved, in: store) { return results }
        }
        throw ActivityStoreError.database(code: SQLITE_BUSY)
    }

    private enum Check {
        case current, changed, gone, unavailable
    }

    var passDeadline = { ProbeDeadline.after(30) }
    var folderDeadline = { ProbeDeadline.after(2) }
    var locate: @Sendable (String) -> Location = Location.init
    private var representatives: [String: String] = [:]

    private func batch(_ folders: [String], branches: [String: Set<String>], attributing: Bool = false) throws -> [String: Resolution] {
        observed.removeAll()
        let git = GitProbe(deadline: passDeadline())
        var results: [String: Resolution] = [:]
        var locations: [String: Location] = [:]
        var aliases: [String: [String]] = [:]
        var probes = Set<String>()
        let priorSightings = history.seen
        var bindings = history.bindings
        var remembered = history.hints
        var valid = Set(folders).sorted().filter { folder in
            guard folder.hasPrefix("/"), !folder.contains("\0"), folder.utf8.count < PATH_MAX else {
                results[folder] = folder.isEmpty ? Self.unattributed : Self.other
                return false
            }
            return true
        }
        if let cursor = history.folderCursor, let last = valid.firstIndex(where: { projectDigest($0) == cursor }) {
            valid = Array(valid.dropFirst(last + 1) + valid.prefix(last + 1))
        }
        var lastFolder: String?
        let places = try ProbeDeadline.check(valid, path: \.self, until: git.deadline, perFolder: folderDeadline,
                                             considered: { lastFolder = $0 }, locate)
        history.folderCursor = lastFolder == valid.last ? nil : lastFolder.map(projectDigest)
        for (folder, place) in places {
            guard let place else {
                results[folder] = Self.unattributed
                continue
            }
            if place.invalid { results[folder] = Self.other; continue }
            locations[place.key] = place
            aliases[place.key, default: []].append(folder)
            if let top = place.checkout, !place.missing || history.seen[place.key] == nil { probes.insert(top) }
        }

        var unavailable = Set<String>()
        var absent = Set<String>()
        var live: [String: String] = [:]
        let prior = history.repos
        let orderedRepos = prior.values.sorted { $0.root < $1.root }
        let checks = try ProbeDeadline.check(orderedRepos, path: \.checkout, until: git.deadline, perFolder: folderDeadline) { repo in
            if repo.unchanged { return Check.current }
            if FileManager.default.fileExists(atPath: repo.checkout + "/.git") { return .changed }
            if Self.definitelyGone(repo.checkout) { return .gone }
            return .unavailable
        }
        for (repo, state) in checks {
            switch state ?? .unavailable {
            case .current: live[repo.checkout] = repo.root; probes.remove(repo.checkout)
            case .changed: probes.insert(repo.checkout)
            case .gone: absent.insert(repo.root)
            case .unavailable: unavailable.insert(repo.root)
            }
        }
        for place in locations.values.sorted(by: { $0.key < $1.key }) where !place.missing {
            guard let top = place.checkout, let known = history.seen[place.key],
                  known.pointer == place.pointer,
                  let repo = history.repos[known.root ?? top], repo.id == known.id,
                  live[repo.checkout] == repo.root else { continue }
            if attributing, !history.suppressed.isEmpty, top != repo.root, repo.registrations[place.hash(top)] == nil { continue }
            live[top] = repo.root
            probes.remove(top)
        }
        let ordered = probes.sorted()
        let pivot = ordered.firstIndex { projectDigest($0) == history.cursor }.map { $0 + 1 } ?? 0
        var dead = Set<String>()
        var found: [String: GitRepository] = [:]
        let inspections = try ProbeDeadline.check(
            Array(ordered.dropFirst(pivot) + ordered.prefix(pivot)), path: \.self, until: git.deadline,
            perFolder: { ProbeDeadline.after(7) }, considered: { history.cursor = projectDigest($0) }
        ) { path in
            let repo = GitRepository.inspect(path, git: git)
            return (repo, repo == nil && GitRepository.definitelyNotRepository(path))
        }
        for (path, inspected) in inspections.sorted(by: { $0.0 < $1.0 }) {
            guard let repo = inspected?.0 else {
                if inspected?.1 == true { dead.insert(path) } else { unavailable.insert(path) }
                continue
            }
            live[path] = repo.root
            if path == repo.root || found[repo.root] == nil { found[repo.root] = repo }
        }

        // A refresh of the main checkout or a missing descendant is not
        // evidence of fresh activity in a forgotten worktree.
        if attributing, !history.suppressed.isEmpty {
            for place in locations.values where !place.missing && !place.failed {
                guard let top = place.checkout, let root = live[top],
                      let entry = found[root]?.registrations[place.hash(top)] else { continue }
                history.suppressed.remove(entry.id)
            }
        }

        // Match the actual directory before considering clone relationships.
        // A changed timestamp or a common ancestor alone never means a move.
        var displaced = history.displacedDirectories
        let priorDirectories = Dictionary(grouping: orderedRepos, by: \.directoryID)
        for old in orderedRepos {
            let root = old.root
            let directory = old.directoryID
            guard priorDirectories[directory]?.count == 1 else { displaced[directory] = nil; continue }
            if absent.contains(root) || (found[root] != nil && found[root]?.directoryID != directory) {
                displaced[directory] = old.id
            }
        }
        let directories = Set(found.values.map(\.directoryID))
        for root in found.keys.sorted() {
            guard var repo = found[root] else { continue }
            let key = projectDigest(root)
            let directory = repo.directoryID
            let clone = repo.origin.flatMap { origin in repo.initialCommit.map { projectDigest(origin + "\0" + $0) } }
            if let old = identities[key] {
                if old.directory == directory {
                    repo.id = old.project
                } else if clone != nil, clone == old.clone, !directories.contains(old.directory) {
                    // Same path, same origin and roots, and no observed move.
                    repo.id = old.project
                    displaced[old.directory] = nil
                }
            }
            if let previous = displaced.removeValue(forKey: directory),
               found.values.filter({ $0.directoryID == directory }).count == 1 {
                repo.id = previous
                for path in absent where prior[path]?.directoryID == directory {
                    history.repos[path] = nil
                    identities[projectDigest(path)] = nil
                }
            }
            let identity = Identity(directory: directory, clone: clone, project: repo.id)
            identities[key] = identity
            observed[key] = identity
            if repo.shallow, let old = prior[root], old.directoryID == directory, old.origin == repo.origin {
                repo.shallowSource = old.shallowSource
            }
            repo.registrations = repo.registrations.filter { !history.suppressed.contains($0.value.id) }
            history.repos[root] = repo
        }
        if displaced.count > 128 { displaced.removeAll() }
        history.displacedDirectories = displaced
        let active = history.repos.filter { !absent.contains($0.key) && !unavailable.contains($0.key) }
        let reps = representatives(git: git)
        representatives = reps
        var treeOwners: [String: Set<String>] = [:]
        let roots = Set(history.repos.keys.flatMap { [projectDigest($0), projectDigest($0.lowercased())] })
        for repo in active.values {
            for (tree, entry) in repo.registrations where !roots.contains(tree) {
                treeOwners[tree, default: []].insert(repo.root)
                history.parents[entry.parent, default: []].insert(repo.id)
            }
        }
        var branchCandidates: [String: Set<String>] = [:]
        var decisions: [String: Resolution] = [:]
        for key in locations.keys.sorted() {
            guard let place = locations[key] else { continue }
            let path = place.path
            let listed = treeOwners[key]
            if place.failed || place.checkout.map(unavailable.contains) == true {
                decisions[key] = Self.unattributed
                continue
            }
            var owner: String?
            var tree: String?
            if !place.missing, let top = place.checkout, let root = live[top], let repo = history.repos[root] {
                owner = root
                if top != root { tree = place.hash(top) }
                history.seen[key] = Sighting(id: repo.id, rule: .git, pointer: place.pointer, root: root, tree: tree)
                decisions[key] = decision(root, .git, reps)
                let birth = max(Int64(repo.created * 1000), top == root ? 0 : place.created)
                for folder in aliases[key] ?? [] { created[folder] = birth }
            } else if let sighting = history.seen[key],
                      let repo = history.repos[sighting.root ?? ""] ?? uniqueRepository(sighting.id),
                      repo.id == sighting.id {
                owner = repo.root
                decisions[key] = decision(repo.root, place.missing ? sighting.rule : .previousCheckout, reps)
                for folder in aliases[key] ?? [] { created[folder] = Int64(repo.created * 1000) }
            } else if place.missing, let owners = listed, owners.count == 1,
                      let root = owners.first, let repo = history.repos[root] {
                tree = key
                owner = root
                history.seen[key] = Sighting(id: repo.id, rule: .listedWorktree, root: root, tree: tree)
                decisions[key] = decision(root, .listedWorktree, reps)
            } else {
                let inferred = infer(place, trees: treeOwners, orphan: place.checkout.map(dead.contains) == true)
                let root = inferred.project.rootFolder ?? ""
                owner = inferred.project.rootFolder
                let representative = reps[root] ?? root
                decisions[key] = Resolution(project: history.repos[representative]?.project ?? inferred.project, rule: inferred.rule)
                let parent = history.parents[place.hash(parentOf(path))] ?? []
                let dedicated = parent == [inferred.project.id] && !Location.shared(parentOf(path))
                if inferred.rule == .worktreeParent || (inferred.rule == .insideRepository && dedicated) {
                    let supplied = (aliases[key] ?? []).compactMap { branches[$0] }
                    if !supplied.isEmpty { remembered[key] = Set(supplied.flatMap { $0 }) }
                    let hints = remembered[key] ?? []
                    if unavailable.isEmpty && !hints.isEmpty && hints.allSatisfy(Self.validHint) { branchCandidates[key] = hints }
                }
            }
            for folder in aliases[key] ?? [] {
                let raw = projectDigest(folder)
                let priorBinding = bindings[raw]
                let checkout = tree ?? (place.missing ? priorBinding?.tree : nil)
                let parent = checkout.flatMap { id in owner.flatMap { history.repos[$0]?.registrations[id]?.parent } }
                // A lookup may discover a new group, but only attribution
                // applies that answer to records of the same occupant.
                let before = priorBinding.flatMap { priorSightings[$0.key]?.id }
                let lookup = !attributing && before != nil && before == history.seen[key]?.id
                bindings[raw] = Binding(key: key, root: owner.map(projectDigest), tree: checkout,
                                        parent: parent ?? priorBinding?.parent,
                                        project: lookup ? priorBinding?.project : decisions[key]?.project.id)
            }
        }
        let wanted = Set(branchCandidates.values.flatMap { $0 })
        if !wanted.isEmpty, let owners = branchOwners(wanted, active: Set(active.keys), reps: reps, git: git) {
            for (key, hints) in branchCandidates {
                guard let location = decisions[key], let root = location.project.rootFolder,
                      hints.allSatisfy({ owners[$0] == [root] }) else { continue }
                decisions[key] = Resolution(project: location.project, rule: .uniqueBranch)
            }
        }
        for (key, spellings) in aliases {
            for folder in spellings { results[folder] = decisions[key] }
        }
        history.bindings = bindings
        history.hints = remembered
        for key in history.seen.keys.sorted().prefix(max(0, history.seen.count - 8192)) { history.seen[key] = nil }
        for key in history.parents.keys.sorted().prefix(max(0, history.parents.count - 2048)) { history.parents[key] = nil }
        for key in history.repos.keys.sorted().prefix(max(0, history.repos.count - 512)) { history.repos[key] = nil }
        return results
    }

    private static func definitelyGone(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT && access(parentOf(path), R_OK | X_OK) == 0
    }
    private func uniqueRepository(_ id: String) -> GitRepository? {
        let matches = history.repos.values.filter { $0.id == id }
        return matches.count == 1 ? matches.first : nil
    }

    private func decision(_ root: String, _ rule: Rule, _ representatives: [String: String]) -> Resolution {
        let chosen = representatives[root] ?? root
        guard let repo = history.repos[chosen] else { return Self.other }
        if rule == .previousCheckout { return Resolution(project: repo.project, rule: rule) }
        if chosen != root { return Resolution(project: repo.project, rule: .sameRemote) }
        return Resolution(project: repo.project, rule: repo.shallow ? .shallow : rule)
    }

    private func representatives(git: GitProbe) -> [String: String] {
        let repos = history.repos.values.sorted { $0.root < $1.root }
        let full = repos.filter { !$0.shallow }
        var roots: [String: String] = [:]
        for repo in repos { roots[repo.root] = projectDigest(repo.root) }
        var result: [String: String] = [:]

        // Each complete checkout has at most one outgoing choice. A local
        // source can itself be a copy, so resolve chains before matching
        // shallow copies instead of overwriting a source in another group.
        for origin in Set(full.compactMap(\.origin)).sorted() {
            let candidates = full.filter { $0.initialCommit != nil && ($0.origin == origin || roots[$0.root] == origin) }
            for copies in Dictionary(grouping: candidates, by: \.initialCommit).values {
                let best = copies.min { a, b in
                    let localA = roots[a.root] == origin, localB = roots[b.root] == origin
                    if localA != localB { return localA }
                    if a.isTemporary != b.isTemporary { return !a.isTemporary }
                    if a.namedForOrigin != b.namedForOrigin { return a.namedForOrigin }
                    if a.created != b.created { return a.created < b.created }
                    return a.root < b.root
                }
                for repo in copies where repo.origin == origin { result[repo.root] = best?.root }
            }
        }
        for repo in full {
            var target = repo.root
            var chain: [String] = []
            while let next = result[target], next != target {
                if let cycle = chain.firstIndex(of: target) {
                    target = chain[cycle...].min()!
                    break
                }
                chain.append(target)
                target = next
            }
            for path in chain { result[path] = target }
        }

        for copy in repos where copy.shallow {
            let candidates = full.filter { candidate in
                (copy.origin != nil && (candidate.origin == copy.origin || roots[candidate.root] == copy.origin))
                    || candidate.origin == roots[copy.root]
            }
            // A branch switch alone cannot disprove a previous join.
            if let source = copy.shallowSource {
                let previous = candidates.filter { $0.directoryID == source }
                if previous.count == 1, let known = previous.first {
                    result[copy.root] = result[known.root] ?? known.root
                    continue
                }
                history.repos[copy.root]?.shallowSource = nil
            }

            var strongest = GitRepository.Overlap.none
            var matches: [String: GitRepository] = [:]
            for candidate in candidates {
                let until = min(git.deadline, ProbeDeadline.after(2))
                guard let strength = ProbeDeadline.run(path: candidate.checkout, until: until, {
                    candidate.overlap(with: copy, git: GitProbe(deadline: until))
                }), DispatchTime.now() < until else { matches.removeAll(); break }
                guard strength != .none, strength >= strongest else { continue }
                if strength > strongest { strongest = strength; matches.removeAll() }
                let target = result[candidate.root] ?? candidate.root
                if matches[target] == nil || candidate.root == target { matches[target] = candidate }
            }
            // Matching other refs in two different histories is not proof
            // of either project, even if one directory sorts first.
            if matches.count == 1, let (target, match) = matches.first {
                result[copy.root] = target
                history.repos[copy.root]?.shallowSource = match.directoryID
            }
        }
        return result
    }

    private static func validHint(_ name: String) -> Bool {
        !["", "HEAD", "main", "master", "dev", "develop", "trunk", "staging", "release", "test", "fix", "wip"].contains(name)
            && !name.contains(where: { "*?[]\\".contains($0) }) && !name.contains("..") && !name.contains("\0") && !name.hasPrefix("/") && name.utf8.count < 1024
    }

    var branchCheckTime = { Date().timeIntervalSince1970 }

    private func branchOwners(_ wanted: Set<String>, active: Set<String>, reps: [String: String], git: GitProbe) -> [String: Set<String>]? {
        var owners: [String: Set<String>] = [:]
        var excluded = Set<String>()
        let now = branchCheckTime()
        var checked = history.repos
        for root in history.repos.keys.sorted() {
            guard let cached = history.repos[root] else { continue }
            if active.contains(root) {
                guard let current = ProbeDeadline.run(path: cached.checkout, until: min(git.deadline, ProbeDeadline.after(4)), { () -> GitRepository? in
                    var repo = cached
                    guard repo.branchNames(wanted, git: git) != nil else { return nil }
                    return repo
                }) ?? nil else { return nil }
                checked[root] = current
                // Avoid invalidating every cached timeline day on each idle pass.
                let elapsed = now - (cached.lastBranchCheck ?? -.infinity)
                if current.branchStamp != cached.branchStamp || elapsed < 0 || elapsed >= 3600 {
                    checked[root]?.lastBranchCheck = now
                }
                excluded.formUnion(current.defaults)
            } else if now - (cached.lastBranchCheck ?? 0) > 7 * 86400 { continue }
            for name in checked[root]?.branches ?? [] { owners[name, default: []].insert(reps[root] ?? root) }
        }
        history.repos = checked
        return owners.filter { !excluded.contains($0.key) }
    }

    private func infer(_ place: Location, trees: [String: Set<String>], orphan: Bool) -> Resolution {
        let path = place.path
        var parent = parentOf(path)
        while parent != "/" && !parent.isEmpty {
            if let repo = history.repos[parent] {
                return Resolution(project: repo.project, rule: .insideRepository)
            }
            if let owners = trees[place.hash(parent)], owners.count == 1, let root = owners.first, let repo = history.repos[root] {
                return Resolution(project: repo.project, rule: .insideRepository)
            }
            parent = parentOf(parent)
        }
        let siblings = history.repos.keys.filter { root in
            guard path.hasPrefix(root), let separator = path.dropFirst(root.count).first else { return false }
            return "-_.".contains(separator)
        }
        if let root = siblings.max(by: { $0.count < $1.count }), let repo = history.repos[root] {
            return Resolution(project: repo.project, rule: .sibling)
        }
        let base = parentOf(path)
        guard place.missing || orphan, !Location.shared(base) else { return Self.other }
        guard let owners = history.parents[place.hash(base)], owners.count == 1,
              let id = owners.first, let repo = uniqueRepository(id),
              !repo.root.hasPrefix(base + "/") else { return Self.other }
        return Resolution(project: repo.project, rule: .worktreeParent)
    }
}

struct Location: Sendable {
    let path: String
    let key: String
    let missing: Bool
    var checkout: String?
    var failed = false
    var invalid = false
    let foldCase: Bool
    var pointer: String?
    var created: Int64 = 0

    func hash(_ path: String) -> String { projectDigest(foldCase ? path.lowercased() : path) }

    static let home = physicalPath(FileManager.default.homeDirectoryForCurrentUser.path)
    static let temporary = physicalPath(FileManager.default.temporaryDirectory.path)

    static func shared(_ folder: String) -> Bool {
        ["/", "/private/tmp", "/private/var/tmp", home, temporary].contains(folder)
            || parentOf(folder) == "/Volumes"
    }

    init(_ folder: String) {
        var parent = (folder as NSString).standardizingPath
        var tail: [String] = []
        var info = stat()
        while parent != "/", stat(parent, &info) != 0 {
            if errno == ENOTDIR || errno == ENAMETOOLONG { invalid = true; break }
            if errno != ENOENT { failed = true; break }
            tail.append(leafOf(parent))
            parent = parentOf(parent)
        }
        missing = !tail.isEmpty
        parent = physicalPath(parent)
        path = NSString.path(withComponents: [parent] + tail.reversed())
        let sensitive = try? URL(fileURLWithPath: parent).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        foldCase = sensitive?.volumeSupportsCaseSensitiveNames == false
        key = projectDigest(foldCase ? path.lowercased() : path)
        while !Self.shared(parent) {
            if lstat(parent + "/.git", &info) == 0 {
                checkout = parent
                pointer = GitRepository.version(parent + "/.git")
                created = Int64(info.st_birthtimespec.tv_sec) * 1000 + Int64(info.st_birthtimespec.tv_nsec) / 1_000_000
                break
            }
            if errno != ENOENT { failed = true; break }
            parent = parentOf(parent)
        }
    }
}

extension ActivityStore {
    package var hasUnresolvedFolders: Bool {
        get throws {
            try reading { try $0.integer("SELECT EXISTS(SELECT 1 FROM records WHERE project_id IS NULL AND working_folder <> '')") != 0 }
        }
    }

    /// An explicit owner choice applies to existing and future activity at
    /// this recorded folder. Passing nil clears the choice for re-attribution.
    public func assignProject(_ project: Project?, toWorkingFolder folder: String) throws {
        try ProjectResolver.correct(project, folder: folder, in: self)
    }
}
