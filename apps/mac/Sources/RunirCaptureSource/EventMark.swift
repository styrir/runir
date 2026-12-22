import Foundation
import RunirSources

/// The same state always gives the same text: the store writes a cursor only if
/// it differs.
func encodeCursorState(_ state: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return String(decoding: try encoder.encode(state), as: UTF8.self)
}

/// An event the reader has passed, used to find the place to carry on from.
///
/// Row numbers alone would not do. SQLite gives a new row the highest number
/// plus one, so after "Forget last 15 minutes" new events reuse the numbers of
/// the forgotten ones and "rows after N" would miss them. But while an event
/// still has its number, every row below it is older. The cursor therefore
/// keeps a few marks, and reading resumes from the newest one still in place.
///
/// Marks are kept for refused events too, and stay after a Forget, so they hold
/// nothing of the event but a hash.
struct EventMark: Codable, Equatable {
    let row: Int64
    let version: String

    init(_ event: CapturedEvent) {
        row = event.row
        version = event.version
    }

    static func surviving(in cursor: SourceCursor?, _ database: CaptureDatabase) throws -> [EventMark] {
        guard let state = cursor?.state else { return [] }
        var marks = (try? JSONDecoder().decode([EventMark].self, from: Data(state.utf8))) ?? []
        while let mark = marks.last {
            var isInPlace = false
            try database.query("SELECT \(CapturedEvent.columns) FROM events e WHERE e.rowid=?", [.integer(mark.row)]) {
                isInPlace = EventMark(CapturedEvent($0)) == mark
                return false
            }
            if isInPlace { break }
            marks.removeLast()
        }
        return marks
    }

    /// Keeps one mark for each of the last ten thousand-row blocks.
    static func add(_ mark: EventMark, to marks: inout [EventMark]) {
        marks.removeAll { $0.row / 1000 == mark.row / 1000 }
        marks = (marks + [mark]).suffix(10)
    }

    static func encode(_ marks: [EventMark]) throws -> String? {
        marks.isEmpty ? nil : try encodeCursorState(marks)
    }
}
