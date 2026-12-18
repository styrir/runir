import Darwin
import Foundation

/// How the store stands, for a window that asks every two seconds. Costs next to nothing, whatever is stored.
package struct StoreState: Equatable, Sendable {
    /// SQLite's count of commits. Another number means that something has changed, and not what.
    package let version: Int64
    /// Goes up with everything that deletes, and never down, also not when the text is off the disk.
    package let removals: Int64
    package let coverage: [SourceID: SourceCoverage]
    /// The window's mark is there, or cannot be looked for.
    package let hasMark: Bool
    /// The start of the newest record there is.
    package let newestRecordMs: Int64?
    /// Deleted text may still be in the file. The next pass tries again.
    package let isErasing: Bool
}

extension ActivityStore {
    private var hasMark: Bool {
        var info = stat()
        return lstat(file.deletingLastPathComponent().appendingPathComponent(OwnerMark.name).path, &info) == 0 || errno != ENOENT
    }

    /// How many folders there is activity from that nobody has found a project for yet.
    package func foldersWithoutProject() throws -> Int {
        try reading { Int(try $0.integer("SELECT count(DISTINCT working_folder) FROM records WHERE project_id IS NULL AND working_folder <> ''")) }
    }

    /// Tests put a commit between the count of commits and the rest.
    @TaskLocal static var onCounted: (@Sendable () -> Void)?

    /// All of one moment. Read one by one, a deletion that came in between would be told as a change without one.
    package func state() throws -> StoreState {
        try reading { db in
            try db.execute("BEGIN")
            // Nothing was written, so there is nothing to lose.
            defer { try? db.execute("ROLLBACK") }
            let version = try db.integer("PRAGMA data_version")
            Self.onCounted?()
            return StoreState(version: version,
                              // The highest number an erasure has ever had. See the schema.
                              removals: try db.query("SELECT seq FROM sqlite_sequence WHERE name='erasures'") { $0.integer(0) ?? 0 }.first ?? 0,
                              coverage: try Self.coverage(in: db), hasMark: hasMark,
                              newestRecordMs: try db.query("SELECT max(start_ms) FROM records") { $0.integer(0) }.first ?? nil,
                              isErasing: try db.integer("SELECT EXISTS(SELECT 1 FROM erasures)") != 0)
        }
    }
}
