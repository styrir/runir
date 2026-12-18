import Foundation

/// Reads one batch of a session file, whatever tool wrote it. An adapter only
/// says what one line means.
struct SessionReader<Context: Codable> {
    let source: SourceID
    /// Raise it when the adapter learns to read more: all files are read again.
    let format: Int
    let batchBytes: Int
    /// What later lines need to know from earlier ones. Never anything that was said.
    let start: Context

    /// What came of one line.
    struct Output {
        fileprivate(set) var records: [(record: ActivityRecord, copyRank: Int)] = []
        private(set) var failed = 0
        private(set) var unsupported = 0

        mutating func add(_ record: ActivityRecord, copyRank: Int = 0) { records.append((record, copyRank)) }
        /// The line, or a part of it, is broken. The rest of it still counts.
        mutating func fail() { failed += 1 }
        mutating func doNotKnow() { unsupported += 1 }

        /// The value, or nil after counting a broken one.
        mutating func optional<Value>(_ field: Field<Value>) -> Value? {
            if field.isMalformed { fail() }
            return field.value
        }
    }

    /// `line` gets the parsed line and where it starts. A line that leaves
    /// nothing in the output is one that is skipped on purpose.
    func read(
        _ input: SourceInput, after cursor: SourceCursor?,
        line read: (JSONObject, Int64, inout Context, inout Output) throws -> Void
    ) throws -> SourceBatch {
        let file = try ReadOnlyFile(input)
        if let cursor, cursor.state == nil, try file.isFinished(cursor, format: format) {
            return SourceBatch(records: [], next: cursor, start: cursor.position)
        }
        let saved = cursor?.state.flatMap { try? JSONDecoder().decode(Context.self, from: Data($0.utf8)) }
        let scan = try file.scan(after: saved == nil ? nil : cursor, format: format, byteLimit: batchBytes)
        var context = scan.start == 0 ? start : saved ?? start
        var batch = SourceBatch(records: [], next: scan.cursor(), hasMore: scan.hasMore, start: scan.start)
        for line in scan.lines {
            if line.bytes.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) {
                batch.skipped += 1
                continue
            }
            guard !line.isTruncated, let object = JSONObject(line.bytes) else {
                batch.failed += 1
                continue
            }
            var output = Output()
            do { try read(object, line.offset, &context, &output) } catch { output.fail() }
            batch.failed += output.failed
            batch.unsupported += output.unsupported
            if output.records.isEmpty && output.failed == 0 && output.unsupported == 0 { batch.skipped += 1 }
            for (record, copyRank) in output.records {
                batch.records.append(record)
                if copyRank > 0 { batch.copyRanks[record.sourceReference] = copyRank }
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        batch.next = scan.cursor(state: String(decoding: try encoder.encode(context), as: UTF8.self))
        return batch
    }
}
