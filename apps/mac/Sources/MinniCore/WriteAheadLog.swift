import Darwin
import Foundation
import CSQLite

/// Checks that a read got every commit that the log holds.
///
/// SQLite ends the log at the first frame whose checksum is wrong and says
/// nothing about it. After damage to a commit it therefore answers as if that
/// commit had never been made, and rows that it removed are back. Nor does it
/// check frames that a running agent's index already lists.
///
/// The layouts used here are SQLite's documented, fixed file formats
/// (sqlite.org/fileformat2.html#walformat and sqlite.org/walformat.html).
struct WriteAheadLog {
    /// The log's state as an index describes it: how many frames are committed, the
    /// running checksum at the last of them, and the salts that mark this
    /// generation of the log. Same layout as the first 48 bytes of `-shm`.
    struct Extent: Equatable {
        let pageSize: Int
        let frames: Int
        fileprivate let checksum: [UInt32]
        fileprivate let salts: [UInt8]

        fileprivate init(_ bytes: UnsafeRawBufferPointer) {
            func word(_ offset: Int) -> UInt32 { bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            let size = Int(bytes.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
            pageSize = size == 1 ? 65_536 : size
            frames = Int(word(16))
            checksum = [word(24), word(28)]
            salts = Array(bytes[32..<40])
        }
    }

    /// What `-shm` said before SQLite was asked to read.
    struct Index {
        let extent: Extent
        /// Frames that a checkpoint has already copied to the database.
        let copied: Int
    }

    /// The extent that `connection` reads, which must have a read transaction open.
    /// nil when the log has never held a frame.
    static func extent(of connection: OpaquePointer) -> Extent? {
        var snapshot: UnsafeMutablePointer<sqlite3_snapshot>?
        guard sqlite3_snapshot_get(connection, "main", &snapshot) == SQLITE_OK, let snapshot else { return nil }
        defer { sqlite3_snapshot_free(snapshot) }
        return Extent(UnsafeRawBufferPointer(start: snapshot, count: 48))
    }

    /// The pages that the log says were written after `since`, up to `until`, with repeats. Reads the numbers in the frames'
    /// headers only. If the log was started again in between, all of it is later than `since`. The caller makes sure
    /// that it was not started again twice; `ChangeWatch` says how.
    static func pagesWritten(_ path: String, since: Extent?, until: Extent) throws -> [UInt32] {
        let first = since?.salts == until.salts ? since!.frames : 0
        guard first < until.frames else { return [] }
        let changed = SQLiteFailure(code: SQLITE_CORRUPT, description: "The store's log changed while it was read")
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw changed }
        defer { Darwin.close(descriptor) }
        return try (first..<until.frames).map { number in
            guard let header = bytes(descriptor, 16, at: off_t(32 + number * (24 + until.pageSize))), Array(header[8..<16]) == until.salts else { throw changed }
            return big(header, 0)
        }
    }

    /// Throws `.uncertain` if the log does not bear out what `connection` read.
    /// With `index`, the read must reach at least as far as it said. Without one, no
    /// commit of this generation of the log may follow the part that was read. Frames
    /// without one may: they are an unfinished transaction. SQLite writes over frames
    /// within a transaction and corrects their checksums only when it commits, so a
    /// wrong checksum there says nothing.
    static func verify(_ path: String, read: Extent?, index: Index?) throws {
        let damaged = CaptureReadError.uncertain("its log is damaged or incomplete")
        // SQLite takes no locks on `-wal`, so it is safe to open and close here.
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw damaged }
        defer { Darwin.close(descriptor) }
        let frames = read?.frames ?? 0
        if let index, index.extent.frames > frames {
            // Fine only when nothing at all came from the log and the database already has it all.
            guard frames == 0, index.copied >= index.extent.frames else { throw damaged }
        }
        guard let header = bytes(descriptor, 32, at: 0) else {
            if frames == 0, lseek(descriptor, 0, SEEK_END) == 0 { return }
            throw damaged
        }
        if frames == 0, index != nil { return }
        // An index that has started the log again says nothing about the old frames still in it. If
        // SQLite went by those, they have to bear out the read by themselves.
        let index = index.flatMap { $0.extent.salts == read?.salts ? $0 : nil }

        let magic = big(header, 0), pageSize = Int(big(header, 8)), salts = Array(header[16..<24])
        guard magic == 0x377f_0682 || magic == 0x377f_0683, pageSize >= 512, pageSize <= 65_536 else { throw damaged }
        let bigEndian = magic & 1 == 1
        var sum: (UInt32, UInt32) = (0, 0)
        add(header[0..<24], to: &sum, bigEndian)
        guard sum == (big(header, 24), big(header, 28)) else { throw damaged }
        if let read, frames > 0 { guard read.salts == salts, read.pageSize == pageSize else { throw damaged } }

        var number = 0
        var broken = false
        while let frame = bytes(descriptor, 24 + pageSize, at: off_t(32 + number * (24 + pageSize))) {
            number += 1
            if number > frames && index != nil { break }
            let sameFirst = frame[8..<12].elementsEqual(salts[0..<4]), sameSecond = frame[12..<16].elementsEqual(salts[4..<8])
            if !sameFirst && !sameSecond {
                // Left over from before the log was started again.
                guard number > frames else { throw damaged }
                broken = true
                continue
            }
            guard sameFirst, sameSecond else { throw damaged }
            if !broken {
                add(frame[0..<8], to: &sum, bigEndian)
                add(frame[24...], to: &sum, bigEndian)
                broken = sum != (big(frame, 16), big(frame, 20))
            }
            let commits = big(frame, 4) != 0
            guard number > frames ? !commits : !broken else { throw damaged }
            if number == frames, let read { guard [sum.0, sum.1] == read.checksum else { throw damaged } }
        }
        guard number >= frames else { throw damaged }
    }

    private static func bytes(_ descriptor: Int32, _ count: Int, at offset: off_t) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        return pread(descriptor, &buffer, count, offset) == count ? buffer : nil
    }
    private static func big(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
    /// SQLite's running checksum over pairs of words.
    fileprivate static func add(_ bytes: ArraySlice<UInt8>, to sum: inout (UInt32, UInt32), _ bigEndian: Bool) {
        var (first, second) = sum
        bytes.withUnsafeBytes { raw in
            for offset in stride(from: 0, to: raw.count, by: 8) {
                let a = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self), b = raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
                first &+= (bigEndian ? UInt32(bigEndian: a) : UInt32(littleEndian: a)) &+ second
                second &+= (bigEndian ? UInt32(bigEndian: b) : UInt32(littleEndian: b)) &+ first
            }
        }
        sum = (first, second)
    }
}

/// Reads `-shm` directly.
///
/// One descriptor per store is kept open, and closed only when another file has taken
/// its place. Where SQLite uses POSIX locks, closing any descriptor drops the locks of
/// every connection of the process on that file. On macOS 27 it did not when tried, so
/// no test covers this.
final class LogIndexReader: @unchecked Sendable {
    static let shared = LogIndexReader()
    private let lock = NSLock()
    private var open: [String: (identity: String, descriptor: Int32)] = [:]

    /// nil when there is no index, or it was not finished when the agent ended. SQLite
    /// then builds its own from the log.
    func read(_ path: String) -> WriteAheadLog.Index? {
        lock.lock(); defer { lock.unlock() }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let identity = "\(info.st_dev):\(info.st_ino)"
        if let known = open[path], known.identity != identity {
            Darwin.close(known.descriptor)
            open[path] = nil
        }
        if open[path] == nil {
            let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            var opened = stat()
            guard fstat(descriptor, &opened) == 0 else { return nil }
            open[path] = ("\(opened.st_dev):\(opened.st_ino)", descriptor)
        }
        // Replaced in between: the next read finds that out.
        guard let current = open[path], current.identity == identity else { return nil }
        let descriptor = current.descriptor
        // Two copies of the header, then how much has been checkpointed. A writer changes the
        // copies one after the other, so they agree only when neither is being written.
        for _ in 0..<5 {
            var bytes = [UInt8](repeating: 0, count: 100)
            guard pread(descriptor, &bytes, 100, 0) == 100 else { return nil }
            guard bytes[0..<48] == bytes[48..<96] else { usleep(1_000); continue }
            var sum: (UInt32, UInt32) = (0, 0)
            WriteAheadLog.add(bytes[0..<40], to: &sum, UInt32(1).bigEndian == 1)
            let stored = bytes.withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: 40, as: UInt32.self), $0.loadUnaligned(fromByteOffset: 44, as: UInt32.self)) }
            guard sum == stored, bytes[12] == 1 else { return nil }
            return bytes.withUnsafeBytes {
                WriteAheadLog.Index(extent: WriteAheadLog.Extent(UnsafeRawBufferPointer(rebasing: $0[0..<48])),
                                    copied: Int($0.loadUnaligned(fromByteOffset: 96, as: UInt32.self)))
            }
        }
        return nil
    }
}
