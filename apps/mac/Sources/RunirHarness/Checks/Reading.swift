import Darwin
import Foundation
import RunirSources

// What a source must get right when its files are read, grown, cut and changed.

extension Check {
    /// Records and counts equal the reviewed file.
    static let golden = Check("golden") { subject, scenario, lab in
        guard FileManager.default.fileExists(atPath: scenario.expectedFile.path) else {
            var outcome = Outcome()
            outcome.fail("expected.json", expected: "a reviewed file", found: "none; write it with: swift run runir-harness accept \(scenario)")
            return outcome
        }
        return try Golden(subject, scenario, lab).compare(with: Golden(reading: scenario.expectedFile))
    }

    /// A first ingest only inserts. An update would mean that two items share one reference.
    static let firstIngest = Check("first-ingest") { subject, scenario, lab in
        var outcome = Outcome()
        try lab.lay(subject, scenario.files(lab.markers))
        let report = try lab.store("first").ingest(from: subject.adapter(lab.workspace.source))
        if report.updated + report.removed + report.forgotten > 0 {
            outcome.fail("counts", expected: "inserts only", found: "\(report.updated) updated, \(report.removed) removed, \(report.forgotten) forgotten")
        }
        if !report.failedInputs.isEmpty { outcome.fail("inputs", expected: "all read", found: "\(report.failedInputs.count) failed") }
        return outcome
    }

    /// Reading again writes nothing: after the cursor, from the start, and by another instance.
    static let twice = Check("twice") { subject, scenario, lab in
        var outcome = Outcome()
        try lab.lay(subject, scenario.files(lab.markers))
        let adapter = try subject.adapter(lab.workspace.source)
        let store = try lab.store("twice")
        try store.ingest(from: adapter)
        let before = try store.records()
        func again(_ how: String, _ store: ActivityStore, _ adapter: any SourceAdapter) throws {
            let report = try store.ingest(from: adapter)
            if report.inserted + report.updated + report.removed > 0 {
                outcome.fail(how, expected: "nothing written", found: "\(report.inserted) inserted, \(report.updated) updated, \(report.removed) removed")
            } else if let difference = try difference(expected: before, found: store.records()) {
                outcome.fail(how, expected: "the same records", found: difference)
            }
        }
        try again("second ingest", store, adapter)
        try store.resetCursors(of: subject.source)
        try again("after a cursor reset", store, adapter)
        try again("another instance", lab.store("twice"), subject.adapter(lab.workspace.source))
        return outcome
    }

    /// The order in which a folder is listed means nothing.
    static let anyOrder = Check("any-order", isMandatory: false) { subject, scenario, lab in
        var outcome = Outcome()
        try lab.lay(subject, scenario.files(lab.markers))
        let expected = try lab.freshStore("forwards", subject).records()
        let store = try lab.store("backwards")
        try store.ingest(from: Interposed(base: subject.adapter(lab.workspace.source), arrange: { $0.reversed() }))
        if let difference = try difference(expected: expected, found: store.records()) {
            outcome.fail("listed in reverse", expected: "the same records", found: difference)
        }
        return outcome
    }

    /// A file read while half written, and again once it is complete, gives what
    /// one reading gives, wherever it was cut.
    ///
    /// Every byte is tried on the adapter alone, with the cursor rules of the
    /// README and no database: that takes a seventh of the time. A few cuts in each file
    /// go through a real store as well.
    static let cutAnywhere = Check("cut-anywhere", isMandatory: false) { subject, scenario, lab in
        var outcome = Outcome()
        for (path, bytes) in scenario.files(lab.markers).sorted(by: { $0.key < $1.key }) {
            let lab = try lab.another()
            try lab.lay(subject, [path: bytes])
            let adapter = try subject.adapter(lab.workspace.source)

            // One file grows by a byte at a time. Each beginning of it has a reader
            // of its own, and each of those goes on once the file is complete.
            var readers: [(reader: StorelessReader, adapter: any SourceAdapter)] = []
            try lab.lay(subject, .rewriteInPlace, [path: Data()])
            for byte in bytes {
                let own = try subject.adapter(lab.workspace.source)
                var reader = StorelessReader()
                reader.read(try own.inputs(), own)
                readers.append((reader, own))
                try lab.lay(subject, .append, [path: Data([byte])])
            }
            let inputs = try adapter.inputs()
            var whole = StorelessReader()
            whole.read(inputs, adapter)
            let wrong = readers.indices.filter { count in
                readers[count].reader.read(inputs, readers[count].adapter)
                return readers[count].reader.records != whole.records
            }
            if let first = wrong.first {
                outcome.fail("\(path) cut", expected: "what one reading gives", found: "something else at \(wrong.count) of \(bytes.count) places, first after byte \(first)")
            }

            let expected = try lab.freshStore("whole", subject).records()
            for part in 1...3 {
                let store = try lab.store("cut \(part)")
                try lab.lay(subject, .rewriteInPlace, [path: bytes.prefix(bytes.count * part / 4)])
                try store.ingest(from: adapter)
                try lab.lay(subject, .append, [path: bytes.dropFirst(bytes.count * part / 4)])
                try store.ingest(from: adapter)
                if let difference = try difference(expected: expected, found: store.records()) {
                    outcome.fail("\(path) cut, in a store", expected: "what one reading gives", found: "after byte \(bytes.count * part / 4): \(difference)")
                }
            }
        }
        return outcome
    }

    /// Stopped after each batch and carried on by a new instance of everything,
    /// reading ends where one pass ends.
    static let stopAndResume = Check("stop-and-resume") { subject, scenario, lab in
        var outcome = Outcome()
        guard let padded = try Padding.files(subject, scenario, lab) else {
            outcome.fail("batches", expected: "a line this source skips, to fill batches with", found: "none in the scenario")
            return outcome
        }
        // Files that fit in one batch tell what the records are. One pass over the
        // padded ones tells where.
        let unpadded = try lab.another()
        try unpadded.lay(subject, scenario.files(lab.markers))
        let expected = try unpadded.freshStore("unpadded", subject).records()
        try lab.lay(subject, padded)
        let onePass = try lab.freshStore("one pass", subject).records()

        struct Stopped: Error {}
        var stops = 0, isStopped = true
        while isStopped, stops < 1000 {
            let hasMoved = Shared(false), wasStopped = Shared(false)
            let adapter = Interposed(
                base: try subject.adapter(lab.workspace.source),
                beforeReading: {
                    guard hasMoved.with({ $0 }) else { return }
                    wasStopped.with { $0 = true }
                    throw Stopped()
                },
                // Looking at a finished file is not progress.
                afterReading: { batch, cursor in if batch.next.position != cursor?.position { hasMoved.with { $0 = true } } })
            try lab.store("stopped").ingest(from: adapter)
            isStopped = wasStopped.with { $0 }
            if isStopped { stops += 1 }
        }
        if isStopped { outcome.fail("end", expected: "an end", found: "still reading after \(stops) batches") }
        if stops < 3 { outcome.fail("batches", expected: "at least 3 stops", found: "\(stops)") }
        let found = try lab.store("stopped").records()
        if let difference = difference(expected: expected, found: found, by: { $0.isSameApartFromPlace(as: $1) })
            ?? difference(expected: onePass, found: found) {
            outcome.fail("records", expected: "what one pass gives", found: difference)
        }
        outcome.trace.append("stopped \(stops) times")
        return outcome
    }

    /// Whatever was done to the files in between, each record a fresh reading
    /// gives is in the store, and equal.
    static let rewritten = Check("rewritten") { subject, scenario, lab in
        var outcome = Outcome()
        for change in try Change.all(subject, scenario, lab) {
            let lab = try lab.another()
            try lab.lay(subject, scenario.files(lab.markers))
            let store = try lab.freshStore("kept", subject)
            try change.make(lab)
            try store.ingest(from: subject.adapter(lab.workspace.source))
            if let difference = try difference(
                expected: lab.freshStore("fresh", subject).records(), found: store.records(), allowingMore: true,
                by: { change.leavesACopy ? $0.isSameApartFromPlace(as: $1) : $0 == $1 }) {
                outcome.fail(change.name, expected: "every record a fresh reading gives", found: difference)
            }
        }
        return outcome
    }

    /// Something else is at the path when the file is opened. None of it is
    /// stored, nobody waits for it, and the next ingest is right. Only a file that
    /// was listed again since is the source's own, and may be read.
    static let swapped = Check("swapped") { subject, scenario, lab in
        var outcome = Outcome()
        for substitute in Substitute.allCases {
            let lab = try lab.another()
            try lab.lay(subject, scenario.files(lab.markers))
            let expected = try lab.freshStore("expected", subject).records()
            let adapter = try subject.adapter(lab.workspace.source)
            guard let path = try adapter.inputs().first?.id else { throw CorpusError("\(scenario): nothing is listed") }
            let name = String(path.dropFirst(lab.workspace.source.path.count + 1))
            let others = Markers(seed: "substitute")
            guard let other = scenario.inputs[name]?.filled(others) else { throw CorpusError("\(scenario): \(subject) lists something that is not a file") }

            let aside = lab.workspace.outside.appendingPathComponent("original").path
            let isSwapped = Shared(false), isListedAgain = Shared(false)
            let store = try lab.store("swapped")
            let interposed = Interposed(
                base: adapter,
                arrange: { inputs in
                    if isSwapped.with({ $0 }) { isListedAgain.with { $0 = true } }
                    return inputs
                },
                beforeReading: {
                    guard isSwapped.with({ isDone in defer { isDone = true }; return !isDone }) else { return }
                    guard rename(path, aside) == 0 else { throw CocoaError(.fileWriteUnknown) }
                    try substitute.put(at: path, other, outside: lab.workspace.outside)
                    // Then nobody but the store can be the one who waits.
                    if substitute == .refusedPipe { throw CocoaError(.fileReadUnknown) }
                })
            var waiting = ""
            let isAnswered = try Waiting.run({ _ = try store.ingest(from: interposed) }, release: {
                // This end opens only if somebody is waiting at the other, and lets them go.
                let isInAdapter = interposed.isReading.with { $0 }
                let descriptor = [.pipe, .refusedPipe].contains(substitute) ? open(path, O_WRONLY | O_NONBLOCK) : -1
                guard descriptor >= 0 else { return nil }
                waiting = isInAdapter ? "pipe, in the adapter" : "pipe, in the store"
                return { close(descriptor) }
            })
            if !isAnswered, !outcome.problems.contains(where: { $0.at == waiting }) {
                outcome.fail(waiting, expected: "nobody waits for the other end", found: "somebody does, for ever")
            }
            if substitute != .file || !isListedAgain.with({ $0 }) {
                let scan = try MarkerScan(store, for: scenario.markers(.included), others)
                if let (_, places) = scan.places.min(by: { $0.key < $1.key }) {
                    outcome.fail(substitute.rawValue, expected: "nothing of the substitute stored", found: "\(scan.places.count) of its markers, such as in \(places.joined(separator: ", "))")
                }
            }

            try? FileManager.default.removeItem(atPath: path)
            guard rename(aside, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            try store.ingest(from: subject.adapter(lab.workspace.source))
            if let difference = try difference(expected: expected, found: store.records(), allowingMore: true) {
                outcome.fail(substitute.rawValue, expected: "the next ingest to be right", found: difference)
            }
        }
        return outcome
    }

    /// A line over the limit whose beginning looks complete counts as failed,
    /// once, and its neighbours are read. How much memory that takes is not measured.
    static let oversizedLine = Check("oversized-line", isMandatory: false) { subject, scenario, lab in
        // Each one reads a whole limit into memory.
        try oneAtATime.withLock { () throws -> Outcome in
            var outcome = Outcome()
            let path = scenario.mainFile
            let lines = Lines(scenario.files(lab.markers)[path]!)
            let gives = try lines.whatEachGives(subject, at: path, lab.another())
            let candidates = lines.all.indices.filter { gives[$0].records > 0 && $0 > 0 && lines.all[$0].count < 1000 }
            guard let chosen = candidates.dropFirst(candidates.count / 2).first else {
                throw CorpusError("\(scenario) has no line under 1000 bytes that gives a record, after the first")
            }

            let (before, line, after) = (lines.joined(..<chosen), lines.all[chosen].dropLast(), lines.joined((chosen + 1)...))
            let without = try lab.another()
            try without.lay(subject, [path: before + after])
            let expected = try without.store("without")
            let usual = try expected.ingest(from: subject.adapter(without.workspace.source))

            // Spaces until well past the part the reader keeps, then a hole: the
            // file system makes up its zeros without anything being written.
            let hidden = MarkerName("out:hidden-part")!
            try lab.lay(subject, [path: before + line + Data(repeating: 0x20, count: 64 << 10)])
            let file = try FileHandle(forWritingTo: lab.workspace.source.appendingPathComponent(path))
            try file.seek(toOffset: UInt64(before.count + ReadOnlyFile.defaultLineLimit + 1))
            try file.write(contentsOf: Data((lab.markers.value(hidden) + "\n").utf8) + after)
            try file.close()
            let store = try lab.store("oversized")
            let report = try store.ingest(from: subject.adapter(lab.workspace.source))

            if report.failed != usual.failed + 1 || !report.failedInputs.isEmpty {
                outcome.fail("count", expected: "one failed line", found: "\(report.failed - usual.failed) failed lines and \(report.failedInputs.count) failed files")
            }
            // The lines after it are somewhere else now.
            if let difference = try difference(expected: expected.records(), found: store.records(), by: { $0.isSameApartFromPlace(as: $1) }) {
                outcome.fail("records", expected: "those of the other lines", found: difference)
            }
            if let places = try MarkerScan(store, for: [hidden], lab.markers).places[hidden] {
                outcome.fail("hidden part", expected: "nowhere", found: places.joined(separator: ", "))
            }
            return outcome
        }
    }

    private static let oneAtATime = NSLock()
}

// MARK: Parts

/// The cursor rules of `ActivityStore`, as the README states them, over a dictionary.
private struct StorelessReader {
    private(set) var records: [String: ActivityRecord] = [:]
    private var cursors: [String: (cursor: SourceCursor, identity: String?)] = [:]

    mutating func read(_ inputs: [SourceInput], _ adapter: any SourceAdapter) {
        for input in inputs {
            var cursor = cursors[input.id].flatMap { $0.identity == input.identity ? $0.cursor : nil }
            if let size = input.size, let position = cursor?.position, size < position { cursor = nil }
            while true {
                // An unreadable input is for another time, as in the store.
                guard let batch = try? adapter.read(input, after: cursor) else { break }
                for record in batch.records { records[record.sourceReference] = record }
                let isStuck = batch.next == cursor
                cursor = batch.next
                cursors[input.id] = (batch.next, input.identity)
                if !batch.hasMore || isStuck { break }
            }
        }
    }
}

/// The lines of a file, each with its newline.
struct Lines {
    let all: [Data]
    init(_ data: Data) {
        var lines: [Data] = [], start = data.startIndex
        while let newline = data[start...].firstIndex(of: 0x0A) {
            lines.append(Data(data[start...newline]))
            start = newline + 1
        }
        if start < data.endIndex { lines.append(Data(data[start...])) }
        all = lines
    }
    func joined(_ range: some RangeExpression<Int>) -> Data { all[range.relative(to: all)].reduce(into: Data()) { $0 += $1 } }

    struct Yield { var records = 0, skipped = 0, failed = 0 }

    /// What each line adds to what those before it give.
    func whatEachGives(_ subject: Subject, at path: String, _ lab: Lab) throws -> [Yield] {
        try lab.lay(subject, [path: Data()])
        let adapter = try subject.adapter(lab.workspace.source)
        var before = Yield()
        return try all.indices.map { index in
            try lab.lay(subject, .append, [path: all[index]])
            guard let input = try adapter.inputs().first else { throw CorpusError("\(subject) does not list \(path) on its own") }
            let batch = try adapter.read(input, after: nil)
            let now = Yield(records: batch.records.count, skipped: batch.skipped, failed: batch.failed)
            defer { before = now }
            return Yield(records: now.records - before.records, skipped: now.skipped - before.skipped, failed: now.failed - before.failed)
        }
    }

    /// A line the source passes over, and so may be repeated. Not the first one
    /// if there is a choice, as that is where a header would be.
    func skipped(_ subject: Subject, at path: String, _ lab: Lab) throws -> Data? {
        let gives = try whatEachGives(subject, at: path, lab)
        let skipped = all.indices.filter { gives[$0].skipped > 0 && gives[$0].records == 0 && gives[$0].failed == 0 }
        return (skipped.first { $0 > 0 } ?? skipped.first).map { all[$0] }
    }
}

/// Makes files so large that no adapter reads one in a single batch.
private enum Padding {
    static func files(_ subject: Subject, _ scenario: Scenario, _ lab: Lab) throws -> [String: Data]? {
        let files = scenario.files(lab.markers), path = scenario.mainFile
        let lines = Lines(files[path]!)
        guard let skipped = try lines.skipped(subject, at: path, lab.another()) else { return nil }
        var length = 64 << 10
        while true {
            // Space after a line is part of it, and means nothing.
            let filler = skipped.dropLast() + Data(repeating: 0x20, count: length) + [0x0A]
            let padded = lines.all.reduce(into: Data()) { $0 += $1.last == 0x0A ? $1 + filler : $1 }
            let trial = try lab.another()
            try trial.lay(subject, [path: padded])
            if try batches(subject, trial) > 3 { return files.merging([path: padded]) { $1 } }
            length *= 4
            guard length < ReadOnlyFile.defaultLineLimit else { throw CorpusError("\(subject) reads any amount in one batch") }
        }
    }

    private static func batches(_ subject: Subject, _ lab: Lab) throws -> Int {
        let adapter = try subject.adapter(lab.workspace.source)
        guard let input = try adapter.inputs().first else { return 0 }
        var count = 0, cursor: SourceCursor?
        while true {
            let batch = try adapter.read(input, after: cursor)
            count += 1
            cursor = batch.next
            if !batch.hasMore { return count }
        }
    }
}

/// Something done to files that have been read.
struct Change {
    let name: String
    /// The same items are in two files now, and a record may point at either.
    var leavesACopy = false
    let make: (Lab) throws -> Void

    static func all(_ subject: Subject, _ scenario: Scenario, _ lab: Lab) throws -> [Change] {
        let path = scenario.mainFile, template = scenario.inputs[path]!, names = template.names
        let original = template.filled(lab.markers)
        guard let skipped = try Lines(original).skipped(subject, at: path, lab.another()) else {
            throw CorpusError("\(scenario) has no line that \(subject) skips")
        }
        let included = names.indices.filter { names[$0].kind == .included }
        guard included.count > 2 else { throw CorpusError("\(scenario): \(path) needs three included markers") }
        func with(_ changing: some Sequence<Int>) -> Data { template.filled(lab.markers, changing: Set(changing)) }
        func rewrite(_ data: Data) -> (Lab) throws -> Void { { try $0.lay(subject, .rewriteInPlace, [path: data]) } }
        /// The same files under another name for their first folder.
        func under(_ suffix: String) -> [String: Data] {
            Dictionary(uniqueKeysWithValues: scenario.files(lab.markers).map { path, bytes in
                let parts = path.split(separator: "/", maxSplits: 1)
                return (parts[0] + suffix + "/" + (parts.count > 1 ? parts[1] : ""), bytes)
            })
        }

        var changes = [
            Change(name: "another file", make: { try $0.lay(subject, .replace, [path: with(names.indices)]) }),
            Change(name: "shorter", make: rewrite(Lines(original).joined(..<max(1, Lines(original).all.count / 2)))),
            Change(name: "early change", make: rewrite(with(included.prefix(1)))),
            Change(name: "middle change", make: rewrite(with([included[included.count / 2]]))),
            // The end of what was read before is the same, at the same place.
            Change(name: "cut and regrown", make: rewrite(with(included.prefix(1)) + skipped)),
            Change(name: "other content, and longer", make: rewrite(with(names.indices) + skipped)),
            Change(name: "moved to another folder", make: {
                try $0.lay(subject, .delete, scenario.files(lab.markers))
                try $0.lay(subject, under(" moved"))
            }),
            Change(name: "copied to a second folder", leavesACopy: true, make: { try $0.lay(subject, under(" copy")) })
        ]
        if let header = names.firstIndex(where: { $0.kind == .metadata }) {
            changes.append(Change(name: "header change", make: rewrite(with([header]))))
        }
        return changes
    }
}

/// What may be at a path instead of the file that was listed.
private enum Substitute: String, CaseIterable {
    case nothing = "gone"
    case file = "another file"
    case link = "link to outside"
    case pipe
    /// The adapter notices and does not open it.
    case refusedPipe = "refused pipe"
    case folder

    func put(at path: String, _ content: Data, outside: URL) throws {
        switch self {
        case .nothing: return
        case .file: try content.write(to: URL(fileURLWithPath: path))
        case .link:
            let target = outside.appendingPathComponent("other.jsonl")
            try content.write(to: target)
            guard symlink(target.path, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        case .pipe, .refusedPipe: guard mkfifo(path, 0o600) == 0 else { throw CocoaError(.fileWriteUnknown) }
        case .folder: try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
    }
}

private enum Waiting {
    /// Whether the work ended by itself. Twice a second `release` is asked to
    /// end it, and gives nil if it is only slow; otherwise what it gives is called
    /// once the work has ended. So one that is stuck costs half a second, and
    /// never holds up the suite.
    static func run(_ work: @escaping @Sendable () throws -> Void, release: () -> (() -> Void)?) throws -> Bool {
        let error = Shared<(any Error)?>(nil), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            do { try work() } catch let thrown { error.with { $0 = thrown } }
            done.signal()
        }
        var finish: (() -> Void)?
        for _ in 0..<400 {
            if done.wait(timeout: .now() + 0.5) == .success {
                finish?()
                if let error = error.with({ $0 }) { throw error }
                return finish == nil
            }
            finish = finish ?? release()
        }
        throw CorpusError("an ingest did not end in 200 seconds")
    }
}
