import Darwin
import Foundation
import os

/// Capture replaces a content-free file before committing a Forget and again after
/// deleting. Its identity stays changed even if the entire Forget ran while we were
/// away. Every activity store acknowledges its own reconciliation independently.
package struct CaptureCleanup {
    package let marker: URL
    private let receipt: URL

    package init(directory: URL) {
        marker = directory.appendingPathComponent("capture-cleanup-due")
        receipt = directory.appendingPathComponent("capture-reconciled")
    }

    private static let pending = SourceRefusal(reason: "Rúnir is finishing a Forget. Capture continues.")

    // Only the companion owns a second, cached view and publishes a receipt.
    // Standalone adapter ingests have no coordinator to acknowledge a revision.
    package func startTracking() throws {
        OffMain.expect()
        if !tracked { try Data().write(to: receipt, options: .withoutOverwriting) }
    }

    private var tracked: Bool {
        var info = stat()
        return lstat(receipt.path, &info) == 0 || errno != ENOENT
    }

    /// A clean-up is due. Says so also while only this process knows.
    package var marked: Bool { seen != nil || hasMarker }

    package var hasMarker: Bool {
        OffMain.expect()
        var info = stat()
        return lstat(marker.path, &info) == 0 || errno != ENOENT
    }

    /// Which capture folder the clean-up that is due belongs to.
    package func due() throws -> Data? { hasMarker ? try Data(contentsOf: marker) : seen }

    /// The capture folder of a Forget that a window of this process has seen and nothing has reconciled yet, by the marker's
    /// path. Only `reconciled` takes it away. The marker says the same to the next process.
    private static let allSeen = OSAllocatedUnfairLock(initialState: [String: Data]())
    private var seen: Data? { Self.allSeen.withLock { [key = marker.path] in $0[key] } }

    /// Never open the source database or follow a link to read a marker.
    package func revision(in capture: URL) throws -> Data? {
        OffMain.expect()
        var info = stat()
        guard lstat(capture.appendingPathComponent("capture-forget").path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.pending
        }
        // Completed (1), checkpoint pending (2) and never committed (4) can reconcile.
        guard info.st_mode & S_IFMT == S_IFREG, [1, 2, 4].contains(info.st_size) else { throw Self.pending }
        let born = info.st_birthtimespec
        return Data("\(info.st_dev)/\(info.st_ino)/\(born.tv_sec)/\(born.tv_nsec)".utf8)
    }

    package func acknowledged(in capture: URL) throws -> Data? {
        OffMain.expect()
        guard let current = try revision(in: capture) else { return nil }
        let file = try? ReadOnlyFile(path: receipt.path, root: receipt.deletingLastPathComponent().path)
        guard try file?.bytes(at: 0, count: current.count + 1) == current else { throw Self.pending }
        return current
    }

    package func reconciled(_ revision: Data?, in capture: URL) throws {
        OffMain.expect()
        try Self.settling.withLock {
            guard try self.revision(in: capture) == revision else { throw Self.pending }
            if let revision, (try? acknowledged(in: capture)) != revision {
                try revision.write(to: receipt, options: .atomic)
            }
            Self.allSeen.withLock { [key = marker.path] in $0[key] = nil }
        }
    }

    /// The window and a turn of its own do these at the same time. Nothing is noted as open that has just been settled.
    private static let settling = NSLock()

    /// Remembers a Forget in `capture` that is not reconciled yet. What says so is in that folder, and is gone with it.
    /// `identity` is the folder's.
    package func look(in capture: URL, of identity: Data) {
        OffMain.expect()
        Self.settling.withLock {
            do { _ = try acknowledged(in: capture) } catch { Self.allSeen.withLock { [key = marker.path] in $0[key] = identity } }
        }
    }

    /// Puts the marker down for what is remembered, also if the folder has gone meanwhile.
    package func writeMarker() throws {
        OffMain.expect()
        try Self.settling.withLock {
            if let seen, !hasMarker { try seen.write(to: marker, options: .atomic) }
        }
    }

    // The notice carries no app, site or range. Until reconciliation confirms
    // the surviving IDs, only non-capture sources are safe to show.
    private func checkedRevision(_ db: SQLiteConnection) throws -> Data? {
        guard !marked else { throw Self.pending }
        guard tracked else { return nil }
        let original = try db.query("""
            SELECT original_path FROM main.records
            WHERE source='capture' AND original_row IS NOT NULL LIMIT 1
            """) { $0.text(0) }.first ?? nil
        return try original.flatMap { try acknowledged(in: URL(fileURLWithPath: $0).deletingLastPathComponent()) }
    }

    /// The read-only connection is locked for this call. Shadow records only on
    /// that connection, so limits, joins, coverage and counts all see the same rows.
    /// Discard an answer if a Forget started during the read.
    func visible<T>(_ db: SQLiteConnection, _ read: (SQLiteConnection) throws -> T) throws -> T {
        do {
            let before = try checkedRevision(db)
            let result = try read(db)
            if try checkedRevision(db) == before { return result }
        } catch let error as SourceRefusal where error == Self.pending {}
        try db.execute("CREATE TEMP VIEW records AS SELECT * FROM main.records WHERE source <> 'capture'")
        db.hidingCapture = true
        defer {
            db.hidingCapture = false
            try? db.execute("DROP VIEW temp.records")
        }
        return try read(db)
    }
}

extension ActivityStore {
    /// Keep minute samples and sessions. Only captured events have a database row pointer.
    package func forgetStoredCaptures() throws -> ForgetResult {
        try remove(where: "source='capture' AND original_row IS NOT NULL", [], remember: true)
    }

    package var captureCleanup: CaptureCleanup { CaptureCleanup(directory: file.deletingLastPathComponent()) }

    package var hidingCapture: Bool {
        get throws { try readingActivity { $0.hidingCapture } }
    }

    func readingActivity<T>(_ read: (SQLiteConnection) throws -> T) throws -> T {
        try reading { try captureCleanup.visible($0, read) }
    }

    func searchingActivity<T>(_ read: (SQLiteConnection) throws -> T) throws -> T {
        try searching { try captureCleanup.visible($0, read) }
    }
}
