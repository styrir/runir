import Darwin
import Foundation

/// What the store lacks of one source's files, as the last pass over them left it. Never a path, anything recorded
/// or the time of a pass.
package struct SourceCoverage: Equatable, Sendable {
    /// Files with something to read that is not in the store yet, without those that could not be read.
    package internal(set) var filesLeft = 0
    /// When the latest of them was changed. Nil although there are some: not known.
    package internal(set) var newestUnreadChangeMs: Int64?
    /// Files that could not be read to their end, and folders that could not be listed.
    package internal(set) var unreadableFiles = 0
    /// When the first of them was made and the last one changed. Nil although there are some: not known, so there is
    /// no bound on that side.
    package internal(set) var firstUnreadableCreationMs: Int64?
    package internal(set) var lastUnreadableChangeMs: Int64?

    /// Everything there was to read has been read.
    package var isComplete: Bool { filesLeft == 0 && unreadableFiles == 0 }

    /// Whether activity from this time can be missing. A file holds nothing from after its last change, and one that
    /// could not be read nothing from before it was made.
    package func mayMiss(_ timeMs: Range<Int64>) -> Bool { mayMissUnread(timeMs) || mayMissUnreadable(timeMs) }
    /// It comes when the reader gets to it.
    package func mayMissUnread(_ timeMs: Range<Int64>) -> Bool {
        filesLeft > 0 && newestUnreadChangeMs ?? .max >= timeMs.lowerBound
    }
    /// It does not come for as long as the files cannot be read.
    package func mayMissUnreadable(_ timeMs: Range<Int64>) -> Bool {
        unreadableFiles > 0 && firstUnreadableCreationMs ?? .min < timeMs.upperBound
            && lastUnreadableChangeMs ?? .max >= timeMs.lowerBound
    }

    mutating func addLeft(_ times: FileTimes) {
        newestUnreadChangeMs = filesLeft == 0 ? times.changedMs : Self.both(newestUnreadChangeMs, times.changedMs, max)
        filesLeft += 1
    }
    mutating func addUnreadable(_ times: FileTimes) {
        let isFirst = unreadableFiles == 0
        firstUnreadableCreationMs = isFirst ? times.createdMs : Self.both(firstUnreadableCreationMs, times.createdMs, min)
        lastUnreadableChangeMs = isFirst ? times.changedMs : Self.both(lastUnreadableChangeMs, times.changedMs, max)
        unreadableFiles += 1
    }

    /// Marks every time that either of them marks. The counts are the larger ones, since both may count the same files.
    func joined(_ other: SourceCoverage) -> SourceCoverage {
        var all = self
        if other.filesLeft > 0 {
            all.addLeft(FileTimes(changedMs: other.newestUnreadChangeMs))
            all.filesLeft = max(filesLeft, other.filesLeft)
        }
        if other.unreadableFiles > 0 {
            all.addUnreadable(FileTimes(createdMs: other.firstUnreadableCreationMs, changedMs: other.lastUnreadableChangeMs))
            all.unreadableFiles = max(unreadableFiles, other.unreadableFiles)
        }
        return all
    }

    private static func both(_ one: Int64?, _ other: Int64?, _ choose: (Int64, Int64) -> Int64) -> Int64? {
        guard let one, let other else { return nil }
        return choose(one, other)
    }
}

/// Nil: not known.
struct FileTimes: Hashable, Sendable {
    var createdMs: Int64?
    var changedMs: Int64?
}

extension FileTimes {
    init(_ info: stat) {
        func ms(_ time: timespec) -> Int64 { Int64(time.tv_sec) * 1000 + Int64(time.tv_nsec) / 1_000_000 }
        let changed = ms(info.st_mtimespec)
        createdMs = min(ms(info.st_birthtimespec), changed)
        // What is in a folder can change without the folder.
        changedMs = info.st_mode & S_IFMT == S_IFDIR ? nil : changed
    }
}

/// What one pass knows of one source's files: which it has not read to their end. It is written in the transaction
/// that saves the cursors it speaks of, so the store never says more has been read than is in it.
struct CoverageLedger: Sendable {
    private enum Open { case left(FileTimes), unreadable(FileTimes) }

    private let source: SourceID
    private var open: [String: Open] = [:]
    /// The source's cursors as this pass left them, see `ActivityStore.saves`.
    private var saves: [Int64]
    /// What was there when others were found to have saved something.
    private var others: SourceCoverage?
    private var isUnknown = false

    init(source: SourceID, saves: [Int64]) { (self.source, self.saves) = (source, saves) }

    /// A listed file counts as left until it has been looked at, unless its cursor is at its very end and nothing was
    /// written to it since. A cursor short of the end does not tell a last line without an end from lines that were
    /// written after the last pass had listed the file.
    mutating func list(_ input: SourceInput, after cursor: SourceCursor?, formats: [Int]) {
        if input.isUnopened { return open[input.id] = .unreadable(input.times) }
        if let cursor, formats.contains(where: { input.isUntouched(since: cursor, format: $0) }),
           cursor.position >= input.size ?? .max { return }
        open[input.id] = .left(input.times)
    }

    /// Its last batch is in the store, or held nothing new.
    mutating func reached(_ input: SourceInput, hasMore: Bool) { open[input.id] = hasMore ? .left(input.times) : nil }
    /// The same, and it moved the cursor.
    mutating func saved(_ input: SourceInput, hasMore: Bool) {
        saves[1] += 1
        reached(input, hasMore: hasMore)
    }

    /// It has to be looked at again.
    mutating func leave(_ input: SourceInput) { if open[input.id] == nil { open[input.id] = .left(input.times) } }

    /// This pass has given it up. If it is no longer listed, the file is gone and there is nothing left to read, or a
    /// folder above it cannot be looked through, and it counts with the times it had.
    mutating func fail(_ input: SourceInput, listed: SourceInput?) {
        let id = input.id
        if listed == nil, PathBelow.status(of: id, below: input.home) == nil, errno == ENOENT || errno == ENOTDIR { return open[id] = nil }
        var times = listed?.times
        if times == nil, case .left(let known) = open[id] { times = known }
        open[id] = .unreadable(times ?? FileTimes())
    }

    private var coverage: SourceCoverage {
        var found = SourceCoverage()
        for file in open.values {
            switch file {
            case .left(let times): found.addLeft(times)
            case .unreadable(let times): found.addUnreadable(times)
            }
        }
        return found
    }

    /// Inside the transaction that saved the cursors. Leaves a row alone that says the same already.
    mutating func write(in database: SQLiteConnection) throws {
        let stored = try ActivityStore.coverage(in: database, of: source)[source]
        let now = try ActivityStore.saves(of: source, in: database)
        if now != saves {
            // Another ingest, a reset or a Forget was at the same cursors. This pass may have listed the files before the
            // other did, so from here on it claims no more than was claimed then. The next pass settles it.
            saves = now
            if let stored { others = others?.joined(stored) ?? stored } else { isUnknown = true }
        }
        guard !isUnknown else { return try ActivityStore.dropCoverage(of: source, in: database) }
        let coverage = others.map(coverage.joined) ?? coverage
        guard coverage != stored else { return }
        try database.run("""
            INSERT OR REPLACE INTO coverage(source, newest_unread_change_ms, files_left, unreadable_files,
                first_unreadable_creation_ms, last_unreadable_change_ms) VALUES(?,?,?,?,?,?)
            """, [.text(source.rawValue), .integer(coverage.newestUnreadChangeMs), .integer(Int64(coverage.filesLeft)),
                  .integer(Int64(coverage.unreadableFiles)), .integer(coverage.firstUnreadableCreationMs),
                  .integer(coverage.lastUnreadableChangeMs)])
    }
}

extension ActivityStore {
    /// By source. One that is not there has not been looked through yet, which is not the same as having been read.
    /// `ingestSessions` keeps it. Anything else that moves a source's cursors forward or drops them takes it away,
    /// except a Forget, after which there is nothing to read that was not read before.
    package func coverage() throws -> [SourceID: SourceCoverage] { try reading { try Self.coverage(in: $0) } }

    static func coverage(in connection: SQLiteConnection, of source: SourceID? = nil) throws -> [SourceID: SourceCoverage] {
        let rows = try connection.query("""
            SELECT source, files_left, newest_unread_change_ms, unreadable_files, first_unreadable_creation_ms, last_unreadable_change_ms
            FROM coverage WHERE source=ifnull(?, source)
            """, [.text(source?.rawValue)]) {
            (SourceID(rawValue: $0.text(0) ?? ""), SourceCoverage(
                filesLeft: Int($0.integer(1) ?? 0), newestUnreadChangeMs: $0.integer(2), unreadableFiles: Int($0.integer(3) ?? 0),
                firstUnreadableCreationMs: $0.integer(4), lastUnreadableChangeMs: $0.integer(5)))
        }
        return Dictionary(rows, uniquingKeysWith: { _, last in last })
    }

    /// Back to "not known".
    static func dropCoverage(of source: SourceID, in database: SQLiteConnection) throws {
        try database.run("DELETE FROM coverage WHERE source=?", [.text(source.rawValue)])
    }
}
