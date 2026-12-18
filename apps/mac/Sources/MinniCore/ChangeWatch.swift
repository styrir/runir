import Foundation

/// Finds out which pages of a store other connections wrote between two turns of one writer.
///
/// Every write to a store in write-ahead mode is a frame in its log, and the frame says which page it is. So this
/// remembers how far the log went when a turn ended, and reads the numbers of the frames after that when the next one
/// starts. Both happen while the writer holds the write lock, when nobody can add a frame.
///
/// In between the log can be started again from its beginning. Then everything in it is later than the turn. It must
/// not be started again twice, or pages would be missed. A read that this keeps open from turn to turn prevents
/// that: SQLite starts a log again only when all of it was copied into the store, and it copies nothing past an
/// open read, nor anything at all beside one that began when all was copied.
final class ChangeWatch {
    private let connection: StoreConnection
    private var last: WriteAheadLog.Extent?
    private var isWatching = false

    init(_ file: URL) throws { connection = try StoreConnection(file) }

    /// The pages written since `turnEnds`, also by the writer's own turn. Call it first thing in a turn.
    func changes() throws -> [UInt32] {
        try connection.startReading()
        guard isWatching, let now = connection.logExtent else { return [] }
        return try WriteAheadLog.pagesWritten(connection.path + "-wal", since: last, until: now)
    }

    /// Call it last thing in a turn, before the commit.
    func turnEnds() throws {
        // Nobody wrote since `changes`, so that read still sees all there is.
        last = connection.logExtent
        isWatching = true
    }

    /// Copies the log into the store and lets the next write start it again. For a turn in which the writer writes nothing,
    /// between `changes` and `turnEnds`. False if another reader holds the log.
    func letLogStartAgain() throws -> Bool {
        connection.endReading()
        let isCopied = try connection.copyLog()
        try connection.startReading()
        return isCopied
    }
}
