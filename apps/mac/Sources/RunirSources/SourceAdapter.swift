import Foundation

/// Turns one source's own format into activity records. README.md lists what
/// an adapter must guarantee. `ActivityStore.ingest(from:)` drives it.
public protocol SourceAdapter: Sendable {
    /// Stable for the life of the source: it is part of every record's id.
    var source: SourceID { get }

    /// What there is to read now. Return nothing if the source is not installed.
    /// List what cannot be opened too, a folder included: reading it fails, and
    /// that is how the owner learns of it.
    /// Called again during an ingest if an input turns out to have changed.
    func inputs() throws -> [SourceInput]

    /// Reads the next batch after `cursor` (nil means from the beginning).
    /// Count a malformed item in `failed` and carry on. Throw only when the
    /// input cannot be read at all; the other inputs are still ingested.
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch

    /// Of these references the store already holds, the ones the source has
    /// since deleted. The store asks page by page, and if every page is
    /// answered it removes and erases them. Leave it out if
    /// deletions do not carry over, so that a deleted session file does not
    /// delete its history. (The version you then inherit throws, which tells the
    /// store not to ask again. It is not meant to be called by anyone else.)
    /// Throw if the source cannot be read: "cannot tell" must never look like
    /// "deleted", and nothing is removed if any call throws. References come as
    /// `read` last spelled them.
    func deletedReferences(among references: [String]) throws -> Set<String>

    /// Starts one pass over everything the store holds from this source. Write
    /// it instead of `deletedReferences` if the source can be replaced between
    /// two pages, or can reuse the reference of an item it deleted. By default
    /// each page goes to `deletedReferences` on its own.
    func reconciliation() throws -> Reconciliation

    /// Whether that pass comes before reading, so that what was deleted at the
    /// source does not stay searchable while a long read runs. By default it
    /// comes after, when references are as `read` last spelled them.
    var reconcilesFirst: Bool { get }
}

/// A record the store holds, as its source knew it.
public struct HeldItem: Sendable {
    public let reference: String
    /// `ActivityRecord.sourceRevision` as it was when the record was stored.
    public let revision: String?
}

/// One pass of finding out which records the source no longer stands behind.
/// The store asks page by page, then calls `confirm`, then removes what was
/// named. It removes nothing if any of that throws. It lets go of this value
/// only after removing, so what the closures hold is held until then.
public struct Reconciliation {
    let obsolete: (_ held: [HeldItem]) throws -> Set<String>
    let confirm: () throws -> Void
    let currentInputs: (() throws -> Set<String>)?
    /// - Parameters:
    ///   - obsolete: references of those items that are deleted, or whose
    ///     reference now belongs to another item.
    ///   - currentInputs: ids of all inputs there can be, if the cursors of any
    ///     others should go. For a source whose input ids say something about
    ///     what was forgotten. Throw if they cannot all be told.
    ///   - confirm: throw if the pages may not all have seen the same source.
    public init(
        obsolete: @escaping ([HeldItem]) throws -> Set<String>, currentInputs: (() throws -> Set<String>)? = nil,
        confirm: @escaping () throws -> Void = {}
    ) {
        self.obsolete = obsolete
        self.currentInputs = currentInputs
        self.confirm = confirm
    }
}

/// An error an adapter can throw to say more than "could not be read".
public struct SourceRefusal: Error, Equatable, CustomStringConvertible {
    public enum Reach: Equatable, Sendable {
        case input
        /// All inputs whose id starts with this. They are not tried one by one.
        case inputs(prefix: String)
        /// The ingest as a whole: it throws this error.
        case source
    }
    /// Shown to the owner and kept in reports. Never record text, ids or paths.
    public let reason: String
    public let reach: Reach
    /// It is worth listing the input again and trying once more, shortly.
    public let mayPassSoon: Bool
    public init(reason: String, reach: Reach = .input, mayPassSoon: Bool = false) {
        self.reason = reason
        self.reach = reach
        self.mayPassSoon = mayPassSoon
    }
    public var description: String { reason }
}

/// Thrown by the default `deletedReferences`, so the store knows there is
/// nothing to ask instead of listing every record it has.
struct DeletionsNotReported: Error {}

extension SourceAdapter {
    public var reconcilesFirst: Bool { false }
    public func deletedReferences(among references: [String]) throws -> Set<String> { throw DeletionsNotReported() }
    public func reconciliation() throws -> Reconciliation {
        Reconciliation(obsolete: { try deletedReferences(among: $0.map(\.reference)) })
    }
}

/// One file, database or equivalent that an adapter reads.
public struct SourceInput: Hashable, Sendable {
    /// Stable between runs; a path for files.
    public let id: String
    /// Changes when the input is replaced by a different one at the same id.
    public let identity: String?
    /// Current size in the cursor's units, when the input has one.
    public let size: Int64?
    /// The folder a file has to be in. No link below it is followed.
    public let root: String?
    /// If there is one, no link below this folder is followed, not even at or above `root`. See `PathBelow`.
    package private(set) var home: String?
    /// Whether `id` is the path of a file that `identity` was taken from.
    let isFile: Bool
    package private(set) var modified: Date?
    private(set) var times = FileTimes()
    /// What the file looked like when it was listed, but for the adapter's format.
    private var stamp: Stamp?
    /// There is something at the path that could not be opened.
    private(set) var isUnopened = false

    public init(id: String, identity: String? = nil, size: Int64? = nil, root: String? = nil) {
        self.init(id: id, identity: identity, size: size, root: root, isFile: false)
    }

    private init(id: String, identity: String?, size: Int64?, root: String?, isFile: Bool) {
        self.id = id
        self.identity = identity
        self.size = size
        self.root = root
        self.isFile = isFile
    }

    /// A file whose cursor position is a byte offset. Open it in `read` with
    /// `ReadOnlyFile(input)`, which refuses a file that was put in its place
    /// meanwhile. The store checks as well, after the read.
    public static func file(path: String, root: String? = nil) throws -> SourceInput { try file(path: path, root: root, home: nil) }

    static func file(path: String, root: String?, home: String?) throws -> SourceInput {
        let file = try open(path, root, home)
        var input = SourceInput(id: path, identity: file.identity, size: try file.size(), root: root, isFile: true)
        input.home = home
        input.modified = file.modified
        input.times = file.times
        input.stamp = try file.stamp(format: 0)
        return input
    }

    /// For what `file` could not open, or a folder that could not be listed. Reading it fails.
    static func unopened(path: String, root: String, home: String? = nil) -> SourceInput {
        var input = SourceInput(id: path, root: root)
        input.home = home
        input.times = PathBelow.status(of: path, below: home).map(FileTimes.init) ?? FileTimes()
        input.isUnopened = true
        return input
    }

    /// Whether nobody has written to the file since the cursor was made, by an adapter that read the same from it.
    func isUntouched(since cursor: SourceCursor, format: Int) -> Bool {
        guard var stamp else { return false }
        stamp.format = format
        return stamp == Stamp(cursor.stamp)
    }

    /// False if the path leads to another file than when it was listed, so that
    /// what was read may not belong to this input.
    var isStillInPlace: Bool { !isFile || (try? Self.open(id, root, home))?.identity == identity }

    /// What the store calls a file once something from it was forgotten: its
    /// device and inode, as its path can spell a folder and a session.
    var bareID: String? { isFile ? identity.map { "~" + $0 } : nil }

    private static func open(_ path: String, _ root: String?, _ home: String?) throws -> ReadOnlyFile {
        try root.map { try ReadOnlyFile(path: path, root: $0, home: home) } ?? ReadOnlyFile(path: path)
    }
}

/// Where reading of one input stopped. Saved in the same transaction as the
/// records read up to it, so the two cannot disagree.
public struct SourceCursor: Equatable, Sendable {
    /// A byte offset, row id or equivalent.
    public let position: Int64
    /// What the adapter must remember to carry on from here, such as the
    /// session's working folder. Never record text: Forget does not touch it.
    public let state: String?
    /// What the file looked like when it was read, and a hash of everything
    /// before `position`. `ReadOnlyFile.scan` makes and checks both. For a file
    /// with forgotten records in it the store keeps neither the hash nor `state`.
    public let stamp: String?
    public let digest: String?
    public init(position: Int64, state: String? = nil, stamp: String? = nil, digest: String? = nil) {
        self.position = position
        self.state = state
        self.stamp = stamp
        self.digest = digest
    }
}

public struct SourceBatch: Sendable {
    public var records: [ActivityRecord]
    /// Where the next read starts.
    public var next: SourceCursor
    /// True when the input has more to read now.
    public var hasMore: Bool
    /// Well-formed items known not to be activity.
    public var skipped: Int
    /// Items of a known kind that are broken.
    public var failed: Int
    /// Well-formed items of a kind or version the adapter does not know. If
    /// there are many, the source has changed its format.
    public var unsupported: Int
    /// The position this batch was read from, if it can be 0 although the cursor
    /// was not: the adapter found the input changed and started over.
    public var start: Int64?
    /// By `sourceReference`, for records made from a copy: how far it is from
    /// the original, which has 0. When several inputs hold the same item, the
    /// lowest is kept, and of equals the one whose path sorts first. So the
    /// order in which files are read does not matter.
    public var copyRanks: [String: Int] = [:]
    /// For a source that can say later whose session a file is. See `SessionStanding`.
    var session: SessionStanding?
    public init(
        records: [ActivityRecord], next: SourceCursor, hasMore: Bool = false,
        skipped: Int = 0, failed: Int = 0, unsupported: Int = 0, start: Int64? = nil
    ) {
        self.records = records
        self.next = next
        self.hasMore = hasMore
        self.skipped = skipped
        self.failed = failed
        self.unsupported = unsupported
        self.start = start
    }
}

/// What is true of a whole session, kept beside its lines, so that it can change when no line does. The store holds
/// every record of the session to it, also those whose lines are gone, whenever it reads the file from the start and
/// whenever a Forget has left it no state to tell by. And with it:
///
/// - What an item was once kept from stays so, whichever record of it is replaced by which: `settle` adds what the
///   other one's `sourceRevision` says and takes nothing away.
/// - A copy never takes the place of a record with a lower rank, even if the file of that one is gone.
struct SessionStanding: Sendable {
    let id: String
    /// The references of all the session's items are in here.
    let references: Range<String>
    let folder: String?
    /// What its items are kept from, as `ActivityRecord.sourceRevision` has it.
    let revision: String?
    /// The record in this folder, and also kept from what this revision says.
    let settle: @Sendable (_ record: ActivityRecord, _ folder: String?, _ revision: String?) throws -> ActivityRecord
}

public struct IngestReport: Equatable, Sendable {
    public var inserted = 0
    public var updated = 0
    /// Already stored, with the same content or from a file closer to the original.
    public var unchanged = 0
    /// Not stored because the owner forgot them earlier.
    public var forgotten = 0
    /// Removed because the source deleted them.
    public var removed = 0
    /// Counts of items, as in `SourceBatch`.
    public var skipped = 0
    public var failed = 0
    public var unsupported = 0
    /// Ids of inputs that could not be read to the end this time, including
    /// those that kept changing, and of folders that could not be listed. The
    /// next ingest carries on with them.
    public var failedInputs: [String] = []
    /// The source could not say what it has deleted.
    public var deletionCheckFailed = false
    /// Why inputs or the deletion check failed, as far as the adapter said so.
    /// Safe to show: no record text, ids or paths.
    public var refusals: [String] = []
    /// Whether the text of every record deleted so far, now or earlier, is gone
    /// from the store's file. Each ingest retries what was held up.
    public var erasure = Erasure.complete
    public init() {}
}
