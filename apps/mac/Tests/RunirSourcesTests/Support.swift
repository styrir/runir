import Darwin
import Foundation
import TestSupport
import CSQLite
@testable import RunirSources

// All fixtures here are invented.

/// Five times the product's limits for looking at a checkout, set once for this process.
let patientProbes: Void = { ProbeDeadline.patience = 5 }()

/// A private folder that is removed when the test ends.
final class Sandbox {
    let root: URL
    init() throws {
        patientProbes
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("runir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // The real path, so it can be compared with paths the kernel reports.
        let resolved = realpath(made.path, nil)!
        root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    var storeFolder: URL { root.appendingPathComponent("store", isDirectory: true) }
    func store() throws -> ActivityStore { try ActivityStore(directory: storeFolder) }
    func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    func append(_ text: String, to name: String) throws {
        if !FileManager.default.fileExists(atPath: path(name)) { FileManager.default.createFile(atPath: path(name), contents: nil) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path(name)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Whether the words are anywhere in the store's files, ignoring case.
    func storeFilesContain(_ word: String) throws -> Bool {
        try FileManager.default.contentsOfDirectory(at: storeFolder, includingPropertiesForKeys: nil).contains {
            String(decoding: try Data(contentsOf: $0), as: Unicode.ASCII.self).lowercased().contains(word)
        }
    }
}

/// A source with one input that holds one record, `x`, whose text depends on how
/// far it has been read.
struct VersionAdapter: SourceAdapter {
    let source: SourceID = "versions"
    let position: Int64
    let text: String
    /// Whether the listing says how far there is to read.
    var isSized = false
    /// Runs after the input was listed.
    var afterListing: @Sendable () throws -> Void = {}
    /// Runs after the batch was read and before the store gets it.
    var beforeReturning: @Sendable () throws -> Void = {}

    func inputs() throws -> [SourceInput] {
        let listed = [SourceInput(id: "only", size: isSized ? position : nil)]
        try afterListing()
        return listed
    }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        if let cursor, cursor.position >= position { return SourceBatch(records: [], next: cursor) }
        let batch = SourceBatch(records: [try record("x", source: source, text: text)], next: SourceCursor(position: position))
        try beforeReturning()
        return batch
    }
}

/// A source with nothing to read that says some of its items are gone.
struct DeletionAdapter: SourceAdapter {
    let source: SourceID
    let answer: @Sendable ([String]) throws -> Set<String>
    func inputs() -> [SourceInput] { [] }
    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch { throw CocoaError(.fileReadUnknown) }
    func deletedReferences(among references: [String]) throws -> Set<String> { try answer(references) }
}

/// Two spellings of one word, equal in Swift and different as bytes.
let composed = "caf\u{E9}", decomposed = "cafe\u{301}"

/// Runs its work the first time only.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ work: () throws -> Void) rethrows {
        let first = lock.withLock { defer { done = true }; return !done }
        if first { try work() }
    }
}

/// Plain SQLite, standing in for other programs.
final class RawDatabase {
    private var handle: OpaquePointer?
    init(_ path: String) throws {
        guard sqlite3_open(path, &handle) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
    }
    deinit { sqlite3_close(handle) }
    func run(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Files under `folder` this process holds open for writing.
func filesOpenForWriting(under folder: URL) -> Set<String> {
    Set(openFiles().filter { file in
        let flags = fcntl(file.descriptor, F_GETFL)
        return flags >= 0 && flags & O_ACCMODE != O_RDONLY && file.path.hasPrefix(folder.path + "/")
    }.map(\.path))
}

func record(
    _ reference: String, source: SourceID = "alpha", kind: ActivityKind = .agentTurn, at start: Int64 = 1000, until end: Int64? = nil,
    folder: String? = "/work/one", title: String? = nil, address: String? = nil, session: String = "session", text: String = "text"
) throws -> ActivityRecord {
    try ActivityRecord(
        source: source, sourceReference: reference, sessionID: session, kind: kind, startMs: start, endMs: end,
        workingFolder: folder, windowTitle: title, address: address, text: text)
}

/// Reads invented lines of the form `<reference> <milliseconds> <text>`, after
/// a first line `folder <path>` that later lines depend on. `#` lines are not activity.
struct LineAdapter: SourceAdapter {
    let source: SourceID = "lines"
    let paths: [String]
    var deleted: Set<String>? = []
    var whileReading: @Sendable () -> Void = {}
    var afterListing: @Sendable () -> Void = {}
    var byteLimit = 32

    func inputs() throws -> [SourceInput] {
        defer { afterListing() }
        return paths.map { (try? SourceInput.file(path: $0)) ?? SourceInput(id: $0) }
    }

    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let file = try ReadOnlyFile(input)
        let chunk = try file.lines(from: cursor?.position ?? 0, byteLimit: byteLimit)
        whileReading()
        var folder = cursor?.state
        var batch = SourceBatch(records: [], next: SourceCursor(position: 0), hasMore: chunk.hasMore)
        for line in chunk.lines {
            let parts = String(decoding: line.bytes, as: UTF8.self).split(separator: " ", maxSplits: 2).map(String.init)
            if line.isTruncated {
                batch.failed += 1
            } else if parts.first == "folder", parts.count == 2 {
                folder = parts[1]
            } else if parts.first == "#" {
                batch.skipped += 1
            } else if parts.count == 3, let ms = Int64(parts[1]) {
                batch.records.append(try ActivityRecord(
                    source: source, sourceReference: parts[0], kind: .ownerTurn, startMs: ms, workingFolder: folder,
                    original: .file(path: input.id, offset: line.offset), text: parts[2]))
            } else {
                batch.failed += 1
            }
        }
        batch.next = SourceCursor(position: chunk.next, state: folder)
        return batch
    }

    func deletedReferences(among references: [String]) throws -> Set<String> {
        guard let deleted else { throw CocoaError(.fileReadUnknown) }
        return deleted.intersection(references)
    }
}

// An exit test is a fresh process. One pipe in each direction, one integer per event.
struct Peer {
    let input, output: FileHandle
    init(_ folder: URL, child: Bool = false) throws {
        func pipe(_ name: String) throws -> FileHandle {
            let path = folder.deletingLastPathComponent().appendingPathComponent(name).path
            if !child, mkfifo(path, 0o600) != 0 { throw CocoaError(.fileWriteUnknown) }
            let fd = open(path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        input = try pipe(child ? "go" : "answer")
        output = try pipe(child ? "answer" : "go")
    }

    func send(_ value: Int32 = 1) throws {
        try withUnsafeBytes(of: value) { try output.write(contentsOf: Data($0)) }
    }

    func ready(_ ms: Int32 = 0) -> Bool {
        var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
        return poll(&fd, 1, ms) == 1
    }

    @discardableResult func receive() throws -> Int32 {
        guard ready(120_000), let data = try input.read(upToCount: 4), data.count == 4 else {
            throw CocoaError(.fileReadUnknown)
        }
        return data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    }
}
