import Foundation
import MinniCore
import RunirSources

/// Reads the capture agent's store, settings and minute log, and writes to none
/// of them. README.md says what each record means.
///
/// Must not run in a process that keeps the capture store open for writing, such
/// as the capture agent. The ingest then throws a `SourceRefusal`, after waiting
/// three seconds for it to close.
public struct CaptureSourceAdapter: SourceAdapter {
    public let source: SourceID = "capture"
    /// What the owner forgot should not wait for a long read.
    public let reconcilesFirst = true
    private let directory: URL

    public init(directory: URL = DataDirectory.url()) { self.directory = directory }

    /// One input for each app's events, and the two halves of the log. An app's
    /// events are read from the beginning again if the database was replaced or
    /// the rules about that app changed, because they may now be allowed.
    public func inputs() throws -> [SourceInput] {
        guard let folder = try explained({ try CaptureFolder(directory) }) else { return [] }
        var inputs: [SourceInput]
        do {
            inputs = try eventInputs(folder)
        } catch CaptureReadError.storeMissing {
            inputs = []
        } catch CaptureReadError.openForWriting {
            throw Self.refusal(CaptureReadError.openForWriting, reach: .source)
        } catch {
            // `read` finds the same and says why; the log is still read.
            inputs = [SourceInput(id: folder.database)]
        }
        for log in folder.logs where FileManager.default.fileExists(atPath: log) {
            // `read` reports one that cannot be opened; the events are still read.
            inputs.append((try? .file(path: log)) ?? SourceInput(id: log))
        }
        return inputs
    }

    public func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        guard let folder = try explained({ try CaptureFolder(directory) }) else {
            throw Self.refusal(CaptureReadError.storeMissing, reach: .input)
        }
        if folder.logs.contains(input.id) { return try MinuteLog.read(input, source: source, after: cursor) }
        do {
            if input.id == folder.database { _ = try eventInputs(folder) }
            return try readEvents(input, folder, after: cursor)
        } catch CaptureSourceError.changed {
            throw Self.refusal(CaptureSourceError.changed, reach: .input)
        } catch {
            // It holds for the whole store, so the other apps are not tried.
            throw Self.refusal(error, reach: .inputs(prefix: folder.database))
        }
    }

    /// Finds events that are gone from the capture store, whether by Forget or
    /// because they expired, and events whose id belongs to a later import. A
    /// rule that was tightened removes nothing: what is stored stays until the
    /// owner forgets it, as in the capture agent. Minutes are never reported:
    /// the log only drops old lines to save space, and Forget does not touch it.
    ///
    /// No snapshot can be restored until the pass is over, and if the database
    /// was replaced in another way the pass fails.
    public func reconciliation() throws -> Reconciliation {
        try explained(reach: .source) {
            guard let folder = try CaptureFolder(directory) else { throw CaptureReadError.storeMissing }
            let restoreGuard = try RestoreGuard(folder)
            let generation = try folder.generation()
            return Reconciliation(
                obsolete: { held in
                    try explained(reach: .source) { try Self.obsolete(among: held, folder, generation) }
                },
                currentInputs: {
                    // An input is named by a hash of its app's bundle id, which is
                    // easy to guess. It goes when the app's last event is gone.
                    try explained(reach: .source) {
                        let apps = try CaptureDatabase.reading(folder, generation: generation, Self.apps)
                        return Set(apps.map { Self.inputID(folder, app: $0) } + folder.logs)
                    }
                },
                confirm: {
                    try withExtendedLifetime(restoreGuard) {
                        try explained {
                            guard try folder.generation() == generation else { throw CaptureSourceError.changed }
                        }
                    }
                })
        }
    }

    private static func obsolete(among held: [HeldItem], _ folder: CaptureFolder, _ generation: String) throws -> Set<String> {
        var ids: [String] = []
        var revisions: [String: String?] = [:]
        for item in held {
            guard let id = CapturedEvent.id(reference: item.reference) else { continue }
            ids.append(id)
            revisions[item.reference] = item.revision
        }
        guard !ids.isEmpty else { return [] }
        let list = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        let current = try CaptureDatabase.reading(folder, generation: generation) { database in
            var current: [String: String] = [:]
            try database.query(
                "SELECT e.id, e.created_ms, e.text_hash FROM json_each(?) wanted CROSS JOIN events e ON e.id=wanted.value", [.text(list)]
            ) {
                let id = $0.text(0) ?? ""
                if let reference = CapturedEvent.reference(id: id) {
                    current[reference] = CapturedEvent.version(id: id, createdMs: $0.integer(1), textHash: $0.text(2) ?? "")
                }
                return true
            }
            return current
        }
        return Set(revisions.compactMap { reference, revision in
            guard let version = current[reference] else { return reference }
            return revision == nil || revision == version ? nil : reference
        })
    }

    // MARK: Refusals

    /// Runs `work` and turns what it throws into something the store can report.
    /// `reach` is how far it goes if this process has the store open for writing.
    private func explained<T>(reach: SourceRefusal.Reach = .input, _ work: () throws -> T) throws -> T {
        do { return try work() } catch { throw Self.refusal(error, reach: reach) }
    }

    /// The descriptions used here never contain text, titles, ids or paths.
    private static func refusal(_ error: any Error, reach: SourceRefusal.Reach) -> any Error {
        switch error {
        case let error as SourceRefusal: error
        case let error as CaptureReadError:
            SourceRefusal(
                reason: error.description, reach: reach == .source && error != .openForWriting ? .input : reach,
                mayPassSoon: error == .changedWhileReading)
        case let error as CaptureSourceError:
            SourceRefusal(reason: error.description, reach: reach == .source ? .input : reach, mayPassSoon: error == .changed)
        default: error
        }
    }

    // MARK: Events

    private static let rowLimit = 1000
    private static let byteLimit = 4 << 20

    private func eventInputs(_ folder: CaptureFolder) throws -> [SourceInput] {
        let generation = try folder.generation()
        let apps = try CaptureDatabase.reading(folder, generation: generation, Self.apps)
        let settings = try CaptureSettings(folder)
        return try apps.map {
            SourceInput(id: Self.inputID(folder, app: $0), identity: try Self.identity(generation, settings, app: $0))
        }
    }

    /// Hashed, because the activity store keeps it even if the app is refused.
    private static func inputID(_ folder: CaptureFolder, app: String) -> String {
        folder.database + "#" + hexDigest(Data(app.utf8))
    }
    private static func identity(_ generation: String, _ settings: CaptureSettings, app: String) throws -> String {
        generation + ":" + (try settings.fingerprint(bundleID: app))
    }

    /// Every bundle id in the store, found by jumping through the index.
    private static func apps(_ database: CaptureDatabase) throws -> [String] {
        var apps: [String] = []
        try database.query("""
            WITH RECURSIVE app(id) AS (
                SELECT min(bundle_id) FROM events
                UNION ALL SELECT (SELECT min(bundle_id) FROM events WHERE bundle_id>app.id) FROM app WHERE app.id IS NOT NULL
            ) SELECT id FROM app WHERE id IS NOT NULL
            """) {
            apps.append($0.text(0) ?? "")
            return true
        }
        return apps
    }

    private func readEvents(_ input: SourceInput, _ folder: CaptureFolder, after cursor: SourceCursor?) throws -> SourceBatch {
        let generation = try folder.generation()
        let settings = try CaptureSettings(folder)
        var gate = EventGate(settings)
        var (app, batch, allowed) = try CaptureDatabase.reading(folder, generation: generation) { database in
            guard let app = try Self.apps(database).first(where: { Self.inputID(folder, app: $0) == input.id }),
                  try Self.identity(generation, settings, app: app) == input.identity else { throw CaptureSourceError.changed }

            var marks = try EventMark.surviving(in: cursor, database)
            let start = marks.last?.row ?? 0
            // `+` keeps SQLite on the app's index instead of walking the table.
            var rows: [Int64] = []
            try database.query(
                "SELECT rowid FROM events WHERE bundle_id=? AND +rowid>? ORDER BY +rowid LIMIT \(Self.rowLimit)",
                [.text(app), .integer(start)]
            ) {
                rows.append($0.integer(0))
                return true
            }
            var batch = SourceBatch(records: [], next: SourceCursor(position: start), hasMore: rows.count == Self.rowLimit)
            var bytes = 0
            var allowed: [(event: CapturedEvent, text: String)] = []
            var last: CapturedEvent?
            try database.query(
                "SELECT \(CapturedEvent.columns), e.text FROM json_each(?) wanted CROSS JOIN events e ON e.rowid=wanted.value",
                [.text(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self))]
            ) { row in
                let event = CapturedEvent(row)
                last = event
                if gate.allows(event) {
                    let text = row.text(12) ?? ""
                    bytes += text.utf8.count
                    allowed.append((event, text))
                } else if event.origin == nil {
                    batch.failed += 1
                } else {
                    batch.skipped += 1
                }
                return bytes < Self.byteLimit
            }
            if let last {
                EventMark.add(EventMark(last), to: &marks)
                if last.row != rows.last { batch.hasMore = true }
            }
            batch.next = SourceCursor(position: marks.last?.row ?? 0, state: try EventMark.encode(marks))
            return (app, batch, allowed)
        }
        guard try Self.identity(folder.generation(), CaptureSettings(folder), app: app) == input.identity else {
            throw CaptureSourceError.changed
        }
        // Masking is slow, so it waits until the agent's store is let go of.
        var mask = CredentialMask()
        for (event, text) in allowed {
            if let record = event.record(source: source, database: folder.database, text: text, mask: &mask) {
                batch.records.append(record)
            } else {
                batch.failed += 1
            }
        }
        return batch
    }
}
