import CryptoKit
import Darwin
import Foundation

/// The way a file-based adapter reads its inputs. The descriptor is opened
/// read-only and there is no call that writes. Do not point it at a live SQLite
/// database: closing it would drop SQLite's locks on that file.
///
/// Content and modification time of the file stay as they are. The system may
/// still note the time it was last read.
public final class ReadOnlyFile: Sendable {
    public struct Line: Equatable, Sendable {
        /// Where the line starts in the file.
        public let offset: Int64
        /// The line without its newline. If `isTruncated`, one byte that is not
        /// valid text, so a reader that forgets to ask cannot mistake the
        /// start of a line for a whole one.
        public let bytes: Data
        /// The line was longer than the limit and was skipped. Count it as failed.
        public let isTruncated: Bool
    }

    /// Lines longer than this are not read into memory.
    public static let defaultLineLimit = 64 << 20
    private static let truncated = Data([0xFF])

    public struct Lines: Sendable {
        public let lines: [Line]
        /// Where the next read starts: just past the last complete line.
        public let next: Int64
        /// False once the end of the file is reached.
        public let hasMore: Bool
    }

    private let descriptor: Int32
    /// Device and inode: differs when another file takes over the path.
    public let identity: String
    let modified: Date
    let times: FileTimes
    /// Lines are read up to here only: the size when the input was listed. What
    /// is written after that waits for the next ingest, so a file that keeps
    /// growing cannot hold up the others.
    private let end: Int64?

    private init(descriptor: Int32, end: Int64? = nil, expecting: String? = nil) throws {
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw CocoaError(.fileReadUnknown)
        }
        identity = "\(info.st_dev):\(info.st_ino)"
        let time = info.st_mtimespec
        modified = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        times = FileTimes(info)
        self.descriptor = descriptor
        self.end = end
        // The descriptor is closed by deinit from here on.
        guard expecting == nil || expecting == identity else { throw CocoaError(.fileReadUnknown) }
    }

    /// Opening never waits, not even for a named pipe; only a regular file is accepted.
    private static let mode = O_RDONLY | O_CLOEXEC | O_NONBLOCK

    public convenience init(path: String) throws {
        try self.init(descriptor: open(path, Self.mode))
    }

    /// A file below `root`, reached without following any link below it.
    convenience init(path: String, root: String, home: String? = nil) throws {
        try self.init(descriptor: Self.descriptor(path: path, root: root, home: home, flags: 0))
    }

    /// Opens the input that was listed, and throws if its path now leads to
    /// another file. The next ingest lists it again and starts it over.
    public convenience init(_ input: SourceInput) throws {
        guard let root = input.root else {
            try self.init(descriptor: open(input.id, Self.mode), end: input.size, expecting: input.identity)
            return
        }
        guard let identity = input.identity else { throw CocoaError(.fileReadUnknown) }
        try self.init(descriptor: Self.descriptor(path: input.id, root: root, home: input.home, flags: 0), end: input.size, expecting: identity)
    }

    deinit { close(descriptor) }

    /// -1 if there is nothing at the path, or it can only be reached through a
    /// link. `root` itself is trusted and may be a link, unless there is a `home`: see `PathBelow`. `errno` says why.
    static func descriptor(path: String, root: String, home: String? = nil, flags: Int32) -> Int32 {
        let parts = path.hasPrefix(root + "/") ? path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false) : []
        guard path == root || (!parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            errno = EINVAL
            return -1
        }
        let folder = home.map { PathBelow.open(root, below: $0, flags: mode | O_DIRECTORY) } ?? open(root, mode | O_DIRECTORY)
        guard folder >= 0, path != root else { return folder }
        let found = openat(folder, parts.joined(separator: "/"), mode | flags | O_NOFOLLOW_ANY)
        let reason = errno
        close(folder)
        errno = reason
        return found
    }

    private func information() throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return info
    }

    func stamp(format: Int) throws -> Stamp { Stamp(format: format, identity: identity, try information()) }

    public func size() throws -> Int64 { try information().st_size }

    /// Up to `count` bytes from `offset`; fewer only at the end of the file.
    public func bytes(at offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            let read = data.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress! + filled, count - filled, offset + Int64(filled))
            }
            if read < 0 && errno == EINTR { continue }
            guard read >= 0 else { throw CocoaError(.fileReadUnknown) }
            if read == 0 { break }
            filled += read
        }
        return data.prefix(filled)
    }

    /// Complete lines from `offset`, about `byteLimit` bytes at a time. A last
    /// line with no newline yet is still being written, so it is left for the
    /// next read. A line longer than `lineLimit` comes back marked and
    /// without its content, and reading goes on after it; memory stays within about
    /// `byteLimit` plus `lineLimit`.
    public func lines(from offset: Int64, byteLimit: Int = 4 << 20, lineLimit: Int = defaultLineLimit) throws -> Lines {
        var digest = PrefixDigest()
        return try lines(from: offset, byteLimit: byteLimit, lineLimit: lineLimit, first: nil, into: &digest)
    }

    /// `first` is the first block if it was read already. Adds everything
    /// before `next`, and nothing after it, to `digest`.
    private func lines(
        from offset: Int64, byteLimit: Int, lineLimit: Int, first: Data?, into digest: inout PrefixDigest
    ) throws -> Lines {
        let blockSize = max(byteLimit, 1)
        var lines: [Line] = []
        var lineStart = offset
        // The line being read, as far as it has been seen.
        var partial = Data()
        var isTruncated = false
        func extend(_ bytes: Data) {
            if !isTruncated && partial.count + bytes.count <= lineLimit {
                partial.append(bytes)
            } else if !isTruncated {
                isTruncated = true
                partial = Self.truncated
            }
        }

        // Includes the line that has no end yet.
        var ahead = digest
        var position = offset
        var block = first
        while true {
            let wanted = end.map { Int(max(0, min(Int64(blockSize), $0 - position))) } ?? blockSize
            let bytes = try block ?? self.bytes(at: position, count: wanted)
            block = nil
            var rest = bytes.startIndex
            while let newline = Self.newline(in: bytes, from: rest) {
                extend(bytes[rest..<newline])
                lines.append(Line(offset: lineStart, bytes: partial, isTruncated: isTruncated))
                partial = Data()
                isTruncated = false
                rest = newline + 1
                lineStart = position + Int64(rest - bytes.startIndex)
            }
            if rest > bytes.startIndex {
                ahead.append(bytes[..<rest])
                digest = ahead
            }
            extend(bytes[rest...])
            ahead.append(bytes[rest...])
            position += Int64(bytes.count)
            if bytes.count < blockSize { return Lines(lines: lines, next: lineStart, hasMore: false) }
            if !lines.isEmpty { return Lines(lines: lines, next: lineStart, hasMore: true) }
        }
    }

    private static func newline(in data: Data, from index: Data.Index) -> Data.Index? {
        data.withUnsafeBytes { bytes in
            let start = index - data.startIndex
            guard start < bytes.count, let base = bytes.baseAddress,
                  let found = memchr(base + start, 0x0A, bytes.count - start) else { return nil }
            return data.startIndex + (UnsafeRawPointer(found) - base)
        }
    }

    // MARK: Resuming

    /// Lines read from where a cursor stopped, or from the start.
    public struct Scan: Sendable {
        /// 0 if the cursor did not fit the file.
        public let start: Int64
        public let lines: [Line]
        public let hasMore: Bool
        let next: Int64
        let stamp: String
        let digest: String?

        /// The cursor to carry on from after these lines.
        public func cursor(state: String? = nil) -> SourceCursor {
            SourceCursor(position: next, state: state, stamp: stamp, digest: digest)
        }
    }

    /// The one place that decides whether a saved position still means
    /// anything. It does if this is the same file, not shorter, and either
    /// untouched since (same size, modification and change time) or still with
    /// the same bytes before the position: all of them, not a sample. Otherwise
    /// reading starts over, which stable references make safe. The new hash is
    /// made from the bytes these lines came from, so a change in between is
    /// found the next time.
    ///
    /// `format` is the adapter's own number. Raise it when the adapter learns to
    /// read more, and every file is read again.
    public func scan(
        after cursor: SourceCursor?, format: Int = 1, byteLimit: Int = 4 << 20, lineLimit: Int = defaultLineLimit
    ) throws -> Scan {
        let stamp = try stamp(format: format)
        let size = min(stamp.size, end ?? .max)
        if let cursor, cursor.position > 0, cursor.position <= size, let saved = Stamp(cursor.stamp),
           saved.format == format, saved.identity == identity,
           let found = try resume(cursor, isUntouched: saved == stamp, byteLimit: max(byteLimit, 1), size: size) {
            var digest = found.digest ?? PrefixDigest()
            let read = try lines(from: cursor.position, byteLimit: byteLimit, lineLimit: lineLimit, first: found.block, into: &digest)
            return Scan(start: cursor.position, lines: read.lines, hasMore: read.hasMore, next: read.next,
                        stamp: stamp.description, digest: found.digest == nil ? nil : digest.description)
        }
        var digest = PrefixDigest()
        let read = try lines(from: 0, byteLimit: byteLimit, lineLimit: lineLimit, first: nil, into: &digest)
        return Scan(start: 0, lines: read.lines, hasMore: read.hasMore, next: read.next,
                    stamp: stamp.description, digest: digest.description)
    }

    /// Whether a cursor was at the very end of this file and nobody has written
    /// to it since. Forget leaves a cursor good for nothing else.
    func isFinished(_ cursor: SourceCursor, format: Int) throws -> Bool {
        let stamp = try stamp(format: format)
        return cursor.position == stamp.size && Stamp(cursor.stamp) == stamp
    }

    /// The first block after the cursor, and the hash of what is before it.
    /// Nil if that has changed, or if there is no hash to tell by.
    private func resume(
        _ cursor: SourceCursor, isUntouched: Bool, byteLimit: Int, size: Int64
    ) throws -> (block: Data, digest: PrefixDigest?)? {
        let following = Int(min(Int64(byteLimit), size - cursor.position))
        guard var digest = cursor.digest.flatMap({ PrefixDigest($0, length: cursor.position) }) else {
            return isUntouched ? (try bytes(at: cursor.position, count: following), nil) : nil
        }
        if !isUntouched { guard try digest.matches(bytes: { try self.bytes(at: $0, count: $1) }) else { return nil } }
        // The last stretch before the position is read together with what follows it.
        let overlap = Int(cursor.position - digest.boundary)
        let block = try bytes(at: digest.boundary, count: overlap + following)
        return digest.resume(with: block.prefix(overlap)) ? (block.dropFirst(overlap), digest) : nil
    }
}

/// What can be known about a file without reading it. Any write changes it.
struct Stamp: Hashable, CustomStringConvertible {
    /// The adapter's number, see `ReadOnlyFile.scan`.
    var format: Int
    let identity: String
    let size: Int64
    let times: String

    init(format: Int, identity: String, _ info: stat) {
        self.format = format
        self.identity = identity
        size = info.st_size
        times = [info.st_mtimespec, info.st_ctimespec].map { "\($0.tv_sec).\($0.tv_nsec)" }.joined(separator: ",")
    }
    init?(_ text: String?) {
        let parts = (text ?? "").split(separator: "|").map(String.init)
        guard parts.count == 4, let format = Int(parts[0]), let size = Int64(parts[2]) else { return nil }
        (self.format, identity, self.size, times) = (format, parts[1], size, parts[3])
    }
    var description: String { "\(format)|\(identity)|\(size)|\(times)" }
}

/// A hash of everything before a position that can be taken up again where it
/// stopped: a chain of SHA-256 over blocks of 64 KiB, and one over the rest.
private struct PrefixDigest: CustomStringConvertible {
    private static let block = 1 << 16
    private var chain = Data(count: 32)
    /// Where the last whole block ends.
    private(set) var boundary: Int64 = 0
    /// What came after it.
    private var rest = Data()
    /// A saved hash of the rest, until `resume` has seen the bytes themselves.
    private var restHash: Data?

    init() {}

    init?(_ text: String, length: Int64) {
        let parts = text.split(separator: "-").compactMap { Data(hex: $0) }
        guard parts.count == 2, parts.allSatisfy({ $0.count == 32 }) else { return nil }
        (chain, restHash) = (parts[0], parts[1])
        boundary = length / Int64(Self.block) * Int64(Self.block)
    }

    mutating func append(_ bytes: Data) {
        var bytes = bytes
        if !rest.isEmpty {
            let missing = bytes.prefix(Self.block - rest.count)
            rest.append(missing)
            bytes = bytes.dropFirst(missing.count)
            guard rest.count == Self.block else { return }
            add(rest)
            rest = Data()
        }
        while bytes.count >= Self.block {
            add(bytes.prefix(Self.block))
            bytes = bytes.dropFirst(Self.block)
        }
        rest.append(bytes)
    }

    private mutating func add(_ block: Data) {
        var hash = SHA256()
        hash.update(data: chain)
        hash.update(data: block)
        chain = Data(hash.finalize())
        boundary += Int64(Self.block)
    }

    /// Whether the whole blocks of a saved digest are still in the file.
    func matches(bytes read: (Int64, Int) throws -> Data) throws -> Bool {
        var found = PrefixDigest()
        while found.boundary < boundary {
            let bytes = try autoreleasepool { try read(found.boundary, Int(min(boundary - found.boundary, 4 << 20))) }
            guard !bytes.isEmpty, bytes.count % Self.block == 0 else { return false }
            found.append(bytes)
        }
        return found.chain == chain
    }

    /// Whether `bytes` are the rest this digest was saved with. Ready to append to if so.
    mutating func resume(with bytes: Data) -> Bool {
        guard restHash == Data(SHA256.hash(data: bytes)) else { return false }
        (rest, restHash) = (Data(bytes), nil)
        return true
    }

    var description: String { chain.hex + "-" + (restHash ?? Data(SHA256.hash(data: rest))).hex }
}

extension Data {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
    fileprivate init?(hex: Substring) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        self.init()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            append(byte)
        }
    }
}
