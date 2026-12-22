import Foundation
import RunirReaderLink

/// How the reader stands, for the top bar.
struct ReaderWords: Equatable {
    let state: String
    /// What stays true beside it, however the reader stands.
    let rest: [String]
    var all: String { ([state] + rest).joined(separator: " · ") }

    /// `foldersWithoutProject` is nil unless the reader may not look for projects. With `hidesTimes` nothing is said that
    /// comes from what was recorded.
    init(_ health: ReaderHealth, unreadableFiles: Int, foldersWithoutProject: Int?, hidesTimes: Bool) {
        state = switch health {
        case .upToDate, .upToDateExcept: "Up to date"
        case .reading(filesLeft: 0): "Reading…"
        case .reading(let left): "Reading · " + Self.count(left, "file left", "files left")
        case .checking: "Checking…"
        case .notUpdating(let reason, let newest):
            "Not updating · " + Self.words(reason)
                + (hidesTimes ? "" : newest.map { " · newest item " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
        }
        rest = [
            unreadableFiles > 0 ? Self.count(unreadableFiles, "session file", "session files") + " couldn’t be read" : nil,
            foldersWithoutProject.flatMap { $0 > 0 ? Self.count($0, "folder", "folders") + " without a project" : nil }
        ].compactMap(\.self)
    }

    private static func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number.formatted()) \(number == 1 ? one : many)" }

    private static func words(_ reason: ReaderHealth.Reason) -> String {
        switch reason {
        case .stopped: return "the reader stopped"
        case .noAnswer: return "the reader doesn’t answer"
        case .unfinishedChange: return "waiting for an unfinished change · Rúnir keeps trying"
        case .flags(let flags):
            // First what the owner can do something about.
            let known: [(ReaderFlags, String)] = [
                (.diskFull, "the disk is full"), (.olderWindow, "close the other Rúnir window"), (.newerStore, "this Rúnir is older than its store"),
                (.cannotWrite, "the store can’t be written"), (.sourceStalled, "a session folder can’t be read"),
                (.programReplaced, "the reader was replaced and starts again")
            ]
            return known.first { flags.contains($0.0) }?.1 ?? "the reader has a problem"
        }
    }
}
