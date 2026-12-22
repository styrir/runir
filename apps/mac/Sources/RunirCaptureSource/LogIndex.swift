import Darwin
import Foundation
import MinniCore
import RunirSources

/// `ReadOnlyStore` checks the store's write-ahead log against SQLite's index of
/// it, the `-shm` file. If there is no index, or a power cut left one that does
/// not add up, it goes by the log alone. That cannot show that whole saves are
/// missing from the log's end: forgotten events would be back and newer ones
/// gone. Good enough for showing something, but not for removing events here. So
/// this refuses a store whose log has no usable index, until the agent has
/// opened the store and made a new one.
enum LogIndex {
    static func checkIsUsable(beside database: String) throws {
        // A running agent may be writing it just now.
        for attempt in 0..<5 {
            if attempt > 0 { usleep(2000) }
            if try isUsable(beside: database) { return }
        }
        throw CaptureSourceError.needsCaptureAgent
    }

    private static func isUsable(beside database: String) throws -> Bool {
        let path = database + "-shm"
        guard let identity = try CaptureFolder.identity(path) else {
            // As after restoring a snapshot: the database is complete in itself.
            var log = stat()
            return lstat(database + "-wal", &log) != 0 || log.st_size == 0
        }
        guard let header = files.read(path, identity: identity), header.count == 96 else { return false }
        // Two copies of the same 48 bytes, which end with a checksum of the rest.
        // They differ while one is written. See "WAL-mode File Format".
        let numbers = header.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        var first: UInt32 = 0, second: UInt32 = 0
        for pair in stride(from: 0, to: 10, by: 2) {
            first &+= numbers[pair] &+ second
            second &+= numbers[pair + 1] &+ first
        }
        return numbers[0..<12] == numbers[12..<24] && header[header.startIndex + 12] == 1 && numbers[10] == first && numbers[11] == second
    }

    /// One file for each store, kept open: closing it could drop the locks that
    /// this process's connections hold on it. It is closed once another file has
    /// taken its place, when those locks protect nothing more.
    private static let files = Files()
    private final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var open: [String: ReadOnlyFile] = [:]

        /// Nil if it cannot be read or was replaced just now.
        func read(_ path: String, identity: String) -> Data? {
            lock.withLock {
                if open[path]?.identity != identity { open[path] = try? ReadOnlyFile(path: path) }
                guard let file = open[path], file.identity == identity else { return nil }
                return try? file.bytes(at: 0, count: 96)
            }
        }
    }
}
