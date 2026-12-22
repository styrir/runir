import Foundation
import RunirSources

/// What the store lacks of the agents' session files, as its reader left it.
struct SessionCoverage: Equatable, Sendable {
    static let sources: [SourceID] = ["claude-code", "codex", "pi", "grok-build"]
    let bySource: [SourceID: SourceCoverage]

    /// A source that says nothing has not been looked through yet, which is not the same as having been read.
    var isKnown: Bool { Self.sources.allSatisfy { bySource[$0] != nil } }
    /// Nil if nobody knows.
    var filesLeft: Int? { isKnown ? bySource.values.reduce(0) { $0 + $1.filesLeft } : nil }
    var unreadableFiles: Int { bySource.values.reduce(0) { $0 + $1.unreadableFiles } }

    func isUnread(_ time: Range<Date>) -> Bool {
        !isKnown || bySource.values.contains { $0.mayMissUnread(time.milliseconds) }
    }

    /// A file that cannot be read can hold something from this time. A copied one can also hold something older than it
    /// says, so where this is false it is still not certain that everything is there.
    func mayBeIncomplete(_ time: Range<Date>) -> Bool {
        bySource.values.contains { $0.mayMissUnreadable(time.milliseconds) }
    }

    /// Always said as long as there are any.
    var unreadableNote: String? {
        switch unreadableFiles {
        case 0: nil
        case 1: "1 session file couldn’t be read."
        case let count: "\(count.formatted()) session files couldn’t be read."
        }
    }

    /// Beside search results, so that they are not taken for all there is.
    var note: String? {
        guard isKnown else { return "Your sessions have not been read yet. Results are incomplete." }
        guard filesLeft ?? 0 > 0 else { return unreadableNote.map { $0 + " Results may be incomplete." } }
        let newest = bySource.values.filter { $0.filesLeft > 0 }.map { $0.newestUnreadChangeMs ?? .max }.max() ?? .max
        let reading = if newest >= Calendar.current.startOfDay(for: .now).milliseconds {
            "Reading today. Results are incomplete."
        } else {
            "Still reading sessions from \(Date(timeIntervalSince1970: Double(newest) / 1000).formatted(date: .abbreviated, time: .omitted)) and earlier."
        }
        return [reading, unreadableNote].compactMap(\.self).joined(separator: " ")
    }
}

private extension Range<Date> {
    var milliseconds: Range<Int64> { lowerBound.milliseconds..<upperBound.milliseconds }
}
