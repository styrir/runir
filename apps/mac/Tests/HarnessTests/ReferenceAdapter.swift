import CryptoKit
import Darwin
import Foundation
import RunirHarness
import RunirSources

/// One way to get an adapter wrong, and the checks that have to notice.
enum Defect: String, CaseIterable, Sendable {
    /// Forgets to say on which branch the work was done.
    case dropsTheBranch
    /// The first time it sees a finished file, it gives an agent's turn before
    /// its end is known, and then again with it.
    case givesAnUnfinishedTurnFirst
    /// Remembers what it has read, outside the cursor, and answers differently the second time.
    case remembersWhatItRead
    /// Takes a file that comes after a later one for something started from it.
    case expectsFilesInOrder
    /// Takes a few letters at the end of a file for an empty line, and the line for read.
    case takesShortEndsForBlank
    /// Keeps what the session's header said in memory instead of finding it again.
    case keepsTheHeaderInMemory
    /// Carries on from the end of a file it had read completely, without asking
    /// what happened to the file since.
    case trustsThePosition
    /// Lists a path without saying which file that is, and opens whatever is there.
    case opensAnything
    /// Parses the beginning of a line that was cut off.
    case parsesCutLines
    /// Leaves a file beside the one it reads.
    case leavesALockFile
    /// Keeps a half-written line in the cursor until the rest comes.
    case keepsTheUnfinishedLine
    /// Puts what was said where search does not look.
    case putsTextInTheLabel
    /// An item found in another folder than its session's gets another name.
    case namesItemsAfterTheirFolder
    /// Keeps a hash of all its files in the cursor of an input that has no
    /// records. Forget only takes the cursors of inputs that records came from.
    case hashesTheContent
    /// Gives records in an order that depends on what must stay out.
    case ordersByHiddenText

    var failing: Set<String> {
        switch self {
        case .dropsTheBranch: ["golden"]
        case .givesAnUnfinishedTurnFirst: ["first-ingest"]
        case .remembersWhatItRead: ["twice"]
        case .expectsFilesInOrder: ["any-order"]
        case .takesShortEndsForBlank: ["cut-anywhere"]
        case .keepsTheHeaderInMemory: ["stop-and-resume"]
        case .trustsThePosition: ["rewritten"]
        // Without knowing which file it is, the store has only its path to go by.
        case .opensAnything: ["swapped", "forgotten-everywhere"]
        case .parsesCutLines: ["oversized-line"]
        case .leavesALockFile: ["untouched"]
        case .keepsTheUnfinishedLine: ["excluded-nowhere"]
        // Text that search cannot find is text the reviewed records show missing.
        // No adapter can fail the first without the second.
        case .putsTextInTheLabel: ["included-found", "golden"]
        case .namesItemsAfterTheirFolder: ["forgotten-everywhere"]
        case .hashesTheContent: ["twin-forgotten"]
        case .ordersByHiddenText: ["twin-excluded"]
        }
    }

    var subject: Subject { Subject("reference") { ReferenceAdapter(folder: $0, defect: self) } }
}

let healthy = Subject("reference") { ReferenceAdapter(folder: $0, defect: nil) }

/// A small source that keeps every promise of the README, unless told to break
/// one. Its files are lines of JSON: a header with the folder and branch, then
/// turns and tool calls.
///
/// The cursor says how the file looked when it was read. If that has changed in
/// any way, the file is read from the start: the one way to be right about
/// rewritten files without keeping a trace of what was in them.
final class ReferenceAdapter: SourceAdapter {
    let source: SourceID = "reference"
    private let folder: URL
    private let defect: Defect?
    private let seen = NSLock()
    private nonisolated(unsafe) var finished: Set<String> = []
    private nonisolated(unsafe) var latest = ""
    private nonisolated(unsafe) var headers: [String: Header] = [:]

    init(folder: URL, defect: Defect?) { (self.folder, self.defect) = (folder, defect) }

    func inputs() throws -> [SourceInput] {
        seen.withLock { latest = "" }
        return try FileManager.default.subpathsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".jsonl") }.sorted().compactMap {
            let path = folder.path + "/" + $0
            // No links, and above all no pipes: opening one would wait.
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return defect == .opensAnything ? SourceInput(id: path) : (try? SourceInput.file(path: path)) ?? SourceInput(id: path)
        } + (defect == .hashesTheContent ? [SourceInput(id: Self.hashes)] : [])
    }
    private static let hashes = "hashes"

    private struct Header: Decodable { var session: String?, folder: String?, branch: String? }
    private struct Line: Decodable { let type: String, id: String?, at: Int64?, end: Int64?, text: String?, name: String?, hidden: String? }

    func read(_ input: SourceInput, after cursor: SourceCursor?) throws -> SourceBatch {
        let isOutOfOrder = seen.withLock {
            defer { latest = max(latest, input.id) }
            return latest > input.id
        }
        if input.id == Self.hashes {
            var hash = SHA256()
            for file in try inputs() where file.id != Self.hashes { hash.update(data: try Data(contentsOf: URL(fileURLWithPath: file.id))) }
            let state = hash.finalize().map { String(format: "%02x", $0) }.joined()
            return SourceBatch(records: [], next: SourceCursor(position: 0, state: state))
        }
        // `ReadOnlyFile` would not wait for a pipe.
        if defect == .opensAnything { close(open(input.id, O_RDONLY)) }
        var info = stat()
        guard lstat(input.id, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        if defect != .opensAnything {
            guard info.st_mode & S_IFMT == S_IFREG, "\(info.st_dev):\(info.st_ino)" == input.identity else { throw CocoaError(.fileReadUnknown) }
        }
        let file = try ReadOnlyFile(path: input.id), size = try file.size()
        let look = "\(size).\(info.st_ctimespec.tv_sec).\(String(format: "%09d", info.st_ctimespec.tv_nsec))"
        // How the file looked, then what only a defect adds.
        let saved = cursor?.state?.split(separator: " ", maxSplits: 1).map(String.init) ?? []
        var isResumed = cursor != nil && saved.first == look
        if defect == .trustsThePosition, let cursor, cursor.position <= size, saved.first?.hasPrefix("\(cursor.position).") == true { isResumed = true }
        let position = isResumed ? cursor!.position : 0

        let chunk = try file.lines(from: position, byteLimit: 64 << 10)
        var header = Header()
        if defect == .keepsTheHeaderInMemory {
            header = seen.withLock { headers[input.id] } ?? header
        } else if position > 0, let first = try file.lines(from: 0, byteLimit: 1024).lines.first {
            header = try JSONDecoder().decode(Header.self, from: first.bytes)
        }
        var batch = SourceBatch(records: [], next: SourceCursor(position: 0), hasMore: chunk.hasMore)
        var hidden: [String: String] = [:]
        for line in chunk.lines {
            if saved.count > 1, defect == .takesShortEndsForBlank, saved[1] == "\(line.offset)" { continue }
            var bytes = line.bytes
            if line.isTruncated, defect == .parsesCutLines { bytes = try file.bytes(at: line.offset, count: 1024) }
            guard !line.isTruncated || defect == .parsesCutLines, let entry = try? JSONDecoder().decode(Line.self, from: bytes) else {
                batch.failed += 1
                continue
            }
            if entry.type == "header" { header = try JSONDecoder().decode(Header.self, from: line.bytes) }
            guard ["owner", "agent", "tool"].contains(entry.type) else {
                batch.skipped += 1
                continue
            }
            guard let id = entry.id, let at = entry.at, let session = header.session else {
                batch.failed += 1
                continue
            }
            let record = try record(
                entry, id: id, at: at, session: session, header: header, path: input.id, offset: line.offset,
                startedFrom: defect == .expectsFilesInOrder && isOutOfOrder ? "a later file" : nil)
            hidden[record.id] = entry.hidden ?? ""
            batch.records.append(record)
        }

        var extra = ""
        let rest = try file.bytes(at: chunk.next, count: Int(size - chunk.next))
        if defect == .takesShortEndsForBlank, !chunk.hasMore, (1..<16).contains(rest.count) { extra = " \(chunk.next)" }
        if defect == .keepsTheUnfinishedLine, !chunk.hasMore, !rest.isEmpty { extra = " " + String(decoding: rest, as: UTF8.self) }
        if defect == .ordersByHiddenText { batch.records.sort { hidden[$0.id]! < hidden[$1.id]! } }
        if defect == .givesAnUnfinishedTurnFirst, cursor == nil, rest.isEmpty, seen.withLock({ !finished.contains(input.id) }) {
            batch.records = try batch.records.filter { $0.kind == .agentTurn }.map { try $0.ending(at: $0.startMs) } + batch.records
        }
        if defect == .remembersWhatItRead, cursor == nil, seen.withLock({ finished.contains(input.id) }) {
            batch.records = try batch.records.map { try $0.ending(at: $0.endMs + 1) }
        }
        if defect == .leavesALockFile { try Data().write(to: URL(fileURLWithPath: input.id + ".lock")) }
        seen.withLock {
            headers[input.id] = header
            if !chunk.hasMore { finished.insert(input.id) }
        }
        batch.next = SourceCursor(position: chunk.next, state: look + extra)
        return batch
    }

    private func record(
        _ entry: Line, id: String, at: Int64, session: String, header: Header, path: String, offset: Int64, startedFrom: String?
    ) throws -> ActivityRecord {
        let folderName = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        let isElsewhere = header.folder.map { URL(fileURLWithPath: $0).lastPathComponent != folderName } ?? false
        let text = entry.text ?? ""
        var detail = entry.name
        if defect == .putsTextInTheLabel { detail = text }
        return try ActivityRecord(
            source: source,
            sourceReference: (defect == .namesItemsAfterTheirFolder && isElsewhere ? folderName + "/" : "") + "\(session)/\(id)", sessionID: session,
            kind: entry.type == "owner" ? .ownerTurn : entry.type == "agent" ? .agentTurn : .toolCall, detail: detail,
            startMs: at, endMs: entry.end, workingFolder: header.folder, branch: defect == .dropsTheBranch ? nil : header.branch,
            startedFrom: startedFrom,
            original: .file(path: path, offset: offset), text: defect == .putsTextInTheLabel ? "" : text)
    }
}

extension ActivityRecord {
    fileprivate func ending(at ms: Int64) throws -> ActivityRecord {
        try ActivityRecord(
            source: source, sourceReference: sourceReference, sessionID: sessionID, kind: kind, detail: detail, startMs: startMs, endMs: ms,
            workingFolder: workingFolder, branch: branch, startedFrom: startedFrom, original: original, text: text)
    }
}
